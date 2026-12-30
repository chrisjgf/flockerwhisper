from __future__ import annotations

from dataclasses import dataclass
import logging
import threading
import time
from typing import Callable

from .control_client import ControlPaneTransport, UnixSocketControlTransport
from .models import (
    ControlCancelPhraseDetector,
    ControlPaneAutoPairer,
    ControlPaneStatus,
    ControlPaneTarget,
    ControlPhase,
    ControlPhaseKind,
    ControlPromptFormatter,
)
from .vad import VADConfiguration, VADEvent, VADEventKind, VoiceActivityDetector
from .voice_commands import (
    ControlPaneMatcher,
    FlockVoiceCommand,
    FlockVoiceCommandKind,
    FlockVoiceCommandParser,
)

logger = logging.getLogger(__name__)


@dataclass
class _PendingUtterance:
    samples: list[float]
    duration_seconds: float


class ControlSessionCoordinator:
    """Thread-safe hands-free continuous voice control coordinator.

    Matches macOS Flockerwhisper Control Mode behavior:
    - Auto-pairs with last paired / focused / active agent pane.
    - Runs continuous local VAD on 16 kHz PCM chunks.
    - Strict FIFO utterance queue so overlapping speech never drops prior commands.
    - Relays non-cancel utterances directly to the paired pane (with one-time context priming).
    - Executes native Flock voice commands (`split screen`, `go to <pane>`, `next tab`, etc.).
    - Interrupts only on explicit cancel/stop phrases or manual interrupt button.
    """

    def __init__(
        self,
        transport: ControlPaneTransport | None = None,
        vad_config: VADConfiguration | None = None,
        get_last_paired_id: Callable[[], str | None] | None = None,
        set_last_paired_id: Callable[[str], None] | None = None,
        on_state_changed: Callable[[], None] | None = None,
        poll_interval_sec: float = 0.20,
        quick_settle_timeout_sec: float = 2.0,
        output_quiescence_sec: float = 1.4,
    ) -> None:
        self._transport: ControlPaneTransport = transport or UnixSocketControlTransport()
        self._vad = VoiceActivityDetector(config=vad_config)
        self._get_last_paired_id = get_last_paired_id
        self._set_last_paired_id = set_last_paired_id
        self._on_state_changed = on_state_changed
        self._poll_interval_sec = poll_interval_sec
        self._quick_settle_timeout_sec = quick_settle_timeout_sec
        self._output_quiescence_sec = output_quiescence_sec

        self._lock = threading.RLock()
        self.is_active: bool = False
        self.phase: ControlPhase = ControlPhase.pairing()
        self.available_panes: list[ControlPaneTarget] = []
        self.paired_pane: ControlPaneTarget | None = None
        self.last_transcript: str | None = None
        self.flock_bridge_connected: bool = False
        self.local_herdr_connected: bool = False
        self.is_user_speaking: bool = False
        self.queued_count: int = 0

        self._is_muted: bool = False
        self._is_awaiting_pane_selection: bool = False
        self._primed_pane_ids: set[str] = set()
        self._transcribe_handler: Callable[[list[float]], str] | None = None
        self._on_transcript_recorded: Callable[[str, float], None] | None = None

        self._utterance_queue: list[_PendingUtterance] = []
        self._is_processing_queue: bool = False
        self._active_pane_prompt: str | None = None
        self._active_pane_status: ControlPaneStatus = ControlPaneStatus.IDLE
        self._waiting_for_pane: bool = False

        self._session_generation: int = 0
        self._wait_generation: int = 0
        self._banner_generation: int = 0
        self._pane_selection_generation: int = 0

    def set_on_state_changed(self, callback: Callable[[], None] | None) -> None:
        self._on_state_changed = callback

    def _notify(self) -> None:
        cb = self._on_state_changed
        if cb is not None:
            cb()

    @property
    def last_paired_pane_id(self) -> str | None:
        return self._get_last_paired_id() if self._get_last_paired_id else None

    def start(
        self,
        transcribe: Callable[[list[float]], str],
        on_transcript_recorded: Callable[[str, float], None] | None = None,
    ) -> None:
        self.stop()
        with self._lock:
            self.is_active = True
            self._is_muted = False
            self.is_user_speaking = False
            self.queued_count = 0
            self._vad.reset(recalibrate=True)
            self._transcribe_handler = transcribe
            self._on_transcript_recorded = on_transcript_recorded
            self.phase = ControlPhase.pairing()
            gen = self._session_generation
        self._notify()

        self.refresh_panes_and_auto_pair()
        threading.Thread(
            target=self._background_refresh_loop,
            args=(gen,),
            name="flockerwhisper-ctrl-refresh",
            daemon=True,
        ).start()

    def stop(self) -> None:
        with self._lock:
            self.is_active = False
            self._is_muted = False
            self._is_awaiting_pane_selection = False
            self.is_user_speaking = False
            self.queued_count = 0
            self._utterance_queue.clear()
            self._is_processing_queue = False
            self._active_pane_prompt = None
            self._active_pane_status = ControlPaneStatus.IDLE
            self._waiting_for_pane = False
            self._primed_pane_ids.clear()
            self._session_generation += 1
            self._wait_generation += 1
            self._banner_generation += 1
            self._pane_selection_generation += 1
            self._vad.reset()
            self._transcribe_handler = None
            self._on_transcript_recorded = None
        self._notify()

    def refresh_panes_and_auto_pair(self) -> None:
        discovery = self._transport.list_panes()
        with self._lock:
            if not self.is_active:
                return
            self.flock_bridge_connected = discovery.flock_connected
            self.local_herdr_connected = discovery.herdr_connected
            self.available_panes = list(discovery.panes)

            if self.paired_pane is not None:
                refreshed = next(
                    (p for p in discovery.panes if p.id == self.paired_pane.id),
                    None,
                )
                if refreshed is not None:
                    self.paired_pane = refreshed
                    if self.phase.kind in (
                        ControlPhaseKind.PAIRING,
                        ControlPhaseKind.NO_PANE_AVAILABLE,
                    ):
                        self._update_visible_phase_locked()
                    self._notify()
                    return

            chosen = ControlPaneAutoPairer.select_pane(
                panes=discovery.panes,
                last_paired_id=self.last_paired_pane_id,
                focused_id=discovery.focused_pane_id,
            )
            if chosen is not None:
                self.paired_pane = chosen
                if self._set_last_paired_id:
                    self._set_last_paired_id(chosen.id)
                if not self._is_processing_queue and not self._waiting_for_pane:
                    self._update_visible_phase_locked()
            else:
                self.paired_pane = None
                self._wait_generation += 1
                self._waiting_for_pane = False
                self._active_pane_prompt = None
                self._active_pane_status = ControlPaneStatus.IDLE
                hint = (
                    "Open Flock or start Herdr"
                    if (not discovery.flock_connected and not discovery.herdr_connected)
                    else "No active panes found"
                )
                self.phase = ControlPhase.no_pane_available(hint)
        self._notify()

    def select_pane(self, pane: ControlPaneTarget) -> None:
        with self._lock:
            self.paired_pane = pane
            if self._set_last_paired_id:
                self._set_last_paired_id(pane.id)
            self._is_awaiting_pane_selection = False
            self._pane_selection_generation += 1
            self._session_generation += 1
            self._wait_generation += 1
            self._banner_generation += 1
            self._utterance_queue.clear()
            self.queued_count = 0
            self._is_processing_queue = False
            self._waiting_for_pane = False
            self._active_pane_prompt = None
            self._active_pane_status = pane.status
            self.is_user_speaking = False
            self._vad.reset()
            if self.is_active:
                self._update_visible_phase_locked()
        self._notify()

    def toggle_mute(self) -> None:
        with self._lock:
            if not self.is_active:
                return
            self._is_muted = not self._is_muted
            self.is_user_speaking = False
            self._vad.reset()
            if not self._is_processing_queue and not self._waiting_for_pane:
                self._update_visible_phase_locked()
        self._notify()

    def manual_interrupt(self, hard: bool = False) -> None:
        with self._lock:
            if not self.is_active:
                return
            if self._is_awaiting_pane_selection:
                self._is_awaiting_pane_selection = False
                self._pane_selection_generation += 1
                self._flash_cancelled_locked()
                self._notify()
                return
            pane = self.paired_pane
            if pane is None:
                return
            self._session_generation += 1
            self._wait_generation += 1
            self._utterance_queue.clear()
            self.queued_count = 0
            self._is_processing_queue = False
            self._waiting_for_pane = False
            self._active_pane_prompt = None
            self._active_pane_status = ControlPaneStatus.IDLE
            self.is_user_speaking = False
            self._vad.reset()

        def _do_interrupt() -> None:
            try:
                self._transport.interrupt(pane, hard=hard)
            except Exception:
                pass
            with self._lock:
                if not self.is_active:
                    return
                self._flash_cancelled_locked()
            self._notify()

        threading.Thread(target=_do_interrupt, name="flockerwhisper-ctrl-int", daemon=True).start()

    def focus_paired_pane(self) -> None:
        with self._lock:
            pane = self.paired_pane
        if pane is None:
            return
        threading.Thread(
            target=lambda: self._safe_focus(pane),
            name="flockerwhisper-ctrl-focus",
            daemon=True,
        ).start()

    def _safe_focus(self, pane: ControlPaneTarget) -> None:
        try:
            self._transport.focus(pane)
        except Exception:
            pass

    def reset_context_priming_for_paired_pane(self) -> None:
        with self._lock:
            if self.paired_pane is not None:
                self._primed_pane_ids.discard(self.paired_pane.id)

    def flush_current_speech(self) -> None:
        with self._lock:
            if not self.is_active or self._is_muted:
                return
            event = self._vad.flush()
        if event is not None:
            self._handle_vad_event(event)

    def ingest_audio_samples(self, samples: list[float]) -> None:
        with self._lock:
            if not self.is_active or self._is_muted or self.paired_pane is None or not samples:
                return
            events = self._vad.process(samples)
        for event in events:
            self._handle_vad_event(event)

    # MARK: - VAD & Queue

    def _handle_vad_event(self, event: VADEvent) -> None:
        if event.kind is VADEventKind.SPEECH_STARTED:
            with self._lock:
                self._banner_generation += 1
                if self._is_awaiting_pane_selection:
                    self._pane_selection_generation += 1
                self.is_user_speaking = True
                if not self._is_processing_queue:
                    self._update_visible_phase_locked()
            self._notify()
        elif event.kind is VADEventKind.UTTERANCE_COMPLETED and event.samples is not None:
            should_start_worker = False
            gen = 0
            with self._lock:
                self.is_user_speaking = False
                if not self.is_active or self.paired_pane is None or self._transcribe_handler is None:
                    return
                self._utterance_queue.append(
                    _PendingUtterance(samples=event.samples, duration_seconds=event.duration_seconds)
                )
                self.queued_count = len(self._utterance_queue)
                if not self._is_processing_queue:
                    self._is_processing_queue = True
                    gen = self._session_generation
                    should_start_worker = True
                else:
                    self._refresh_processing_queue_count_locked()
            self._notify()
            if should_start_worker:
                threading.Thread(
                    target=self._drain_utterance_queue,
                    args=(gen,),
                    name="flockerwhisper-ctrl-queue",
                    daemon=True,
                ).start()
        elif event.kind is VADEventKind.SPEECH_DISCARDED:
            with self._lock:
                self.is_user_speaking = False
                if not self._is_processing_queue:
                    self._update_visible_phase_locked()
            self._notify()

    def _drain_utterance_queue(self, generation: int) -> None:
        try:
            while True:
                with self._lock:
                    if (
                        not self.is_active
                        or self._session_generation != generation
                        or not self._utterance_queue
                    ):
                        return
                    transcribe = self._transcribe_handler
                    initial_pane = self.paired_pane
                    if transcribe is None or initial_pane is None:
                        return
                    next_utt = self._utterance_queue.pop(0)
                    self.queued_count = len(self._utterance_queue)
                    self.phase = ControlPhase.transcribing(queued_count=self.queued_count)
                self._notify()

                try:
                    raw_text = transcribe(next_utt.samples)
                except Exception as exc:
                    with self._lock:
                        if not self.is_active or self._session_generation != generation:
                            return
                        self.phase = ControlPhase.error(str(exc))
                    self._notify()
                    time.sleep(3.0)
                    with self._lock:
                        if self.is_active and self._session_generation == generation:
                            self._update_visible_phase_locked()
                    self._notify()
                    continue

                text = raw_text.strip()
                if not text:
                    continue

                with self._lock:
                    if not self.is_active or self._session_generation != generation:
                        return
                    target_pane = self.paired_pane or initial_pane
                    awaiting_pane = self._is_awaiting_pane_selection
                    if awaiting_pane:
                        self._is_awaiting_pane_selection = False
                        self._pane_selection_generation += 1

                if awaiting_pane:
                    if ControlCancelPhraseDetector.is_pure_cancel_command(text):
                        with self._lock:
                            self._flash_cancelled_locked()
                        self._notify()
                        continue
                    self._handle_pane_switch_by_name(text, explicit_pane_keyword=True, generation=generation)
                    continue

                if ControlCancelPhraseDetector.is_pure_cancel_command(text):
                    with self._lock:
                        self._utterance_queue.clear()
                        self.queued_count = 0
                        self._wait_generation += 1
                        self._waiting_for_pane = False
                        self._active_pane_prompt = None
                        self._active_pane_status = ControlPaneStatus.IDLE
                    try:
                        self._transport.interrupt(target_pane, hard=False)
                    except Exception:
                        pass
                    with self._lock:
                        if self.is_active and self._session_generation == generation:
                            self._flash_cancelled_locked()
                    self._notify()
                    return

                command = FlockVoiceCommandParser.parse(text)
                if command is not None:
                    handled = self._handle_flock_voice_command(command, generation=generation)
                    if handled:
                        continue

                with self._lock:
                    self.last_transcript = text
                    rec_cb = self._on_transcript_recorded
                    pre_send_fp = target_pane.output_fingerprint
                    needs_preamble = target_pane.is_agent and (target_pane.id not in self._primed_pane_ids)
                    outbound = ControlPromptFormatter.format_prompt(
                        text, target=target_pane, needs_context_preamble=needs_preamble
                    )
                    self.phase = ControlPhase.sending(prompt=text, queued_count=len(self._utterance_queue))
                self._notify()

                if rec_cb is not None:
                    try:
                        rec_cb(text, next_utt.duration_seconds)
                    except Exception:
                        pass

                try:
                    self._transport.send_prompt(outbound, target_pane)
                except Exception as exc:
                    with self._lock:
                        if not self.is_active or self._session_generation != generation:
                            return
                        self.phase = ControlPhase.error(str(exc))
                    self._notify()
                    time.sleep(3.0)
                    with self._lock:
                        if self.is_active and self._session_generation == generation:
                            self._update_visible_phase_locked()
                    self._notify()
                    continue

                with self._lock:
                    if not self.is_active or self._session_generation != generation:
                        return
                    if needs_preamble:
                        self._primed_pane_ids.add(target_pane.id)
                    self._active_pane_prompt = text
                    self._active_pane_status = ControlPaneStatus.WORKING
                    self._start_wait_for_pane_locked(target_pane, text, pre_send_fp)
                self._notify()
        finally:
            with self._lock:
                if self._session_generation == generation:
                    self._is_processing_queue = False
                    self.queued_count = len(self._utterance_queue)
                    if self.is_active and self.phase.kind not in (
                        ControlPhaseKind.CANCELLED,
                        ControlPhaseKind.ERROR,
                        ControlPhaseKind.ACTION_FEEDBACK,
                        ControlPhaseKind.AWAITING_PANE_SELECTION,
                    ):
                        self._update_visible_phase_locked()
            self._notify()

    def _refresh_processing_queue_count_locked(self) -> None:
        if self.phase.kind is ControlPhaseKind.TRANSCRIBING:
            self.phase = ControlPhase.transcribing(queued_count=len(self._utterance_queue))
        elif self.phase.kind is ControlPhaseKind.SENDING:
            self.phase = ControlPhase.sending(
                prompt=self.phase.prompt,
                queued_count=len(self._utterance_queue),
            )

    def _start_wait_for_pane_locked(
        self,
        pane: ControlPaneTarget,
        prompt: str,
        initial_fingerprint: str | None,
    ) -> None:
        self._wait_generation += 1
        token = self._wait_generation
        self._waiting_for_pane = True
        threading.Thread(
            target=self._wait_for_pane_loop,
            args=(token, pane, prompt, initial_fingerprint),
            name="flockerwhisper-ctrl-wait",
            daemon=True,
        ).start()

    def _wait_for_pane_loop(
        self,
        token: int,
        pane: ControlPaneTarget,
        prompt: str,
        initial_fingerprint: str | None,
    ) -> None:
        started_at = time.monotonic()
        last_output_change_at = started_at
        last_fp = initial_fingerprint
        observed_working = pane.status is ControlPaneStatus.WORKING
        observed_output_change = False

        while True:
            time.sleep(self._poll_interval_sec)
            with self._lock:
                if not self.is_active or self._wait_generation != token:
                    return

            snapshot = self._transport.pane_status(pane)
            with self._lock:
                if not self.is_active or self._wait_generation != token:
                    return
                if not snapshot.alive or snapshot.pane is None:
                    self._waiting_for_pane = False
                    self._active_pane_prompt = None
                    self._active_pane_status = ControlPaneStatus.IDLE
                    should_refresh = True
                else:
                    should_refresh = False
                    updated = snapshot.pane
                    self.paired_pane = updated
                    self._active_pane_status = updated.status
                    now = time.monotonic()

                    if updated.output_fingerprint != last_fp:
                        last_fp = updated.output_fingerprint
                        last_output_change_at = now
                        observed_output_change = True

                    if updated.status is ControlPaneStatus.WORKING:
                        observed_working = True
                        if not self._is_processing_queue:
                            self.phase = ControlPhase.waiting_for_pane(
                                prompt=prompt,
                                pane_status=ControlPaneStatus.WORKING,
                                is_speaking=self.is_user_speaking,
                                queued_count=self.queued_count,
                            )
                        self._notify()
                        continue

                    if observed_working and updated.status.is_settled:
                        self._waiting_for_pane = False
                        self._active_pane_prompt = None
                        if not self._is_processing_queue:
                            self._update_visible_phase_locked()
                        self._notify()
                        return

                    if (
                        observed_output_change
                        and updated.status is not ControlPaneStatus.WORKING
                        and (now - last_output_change_at) >= self._output_quiescence_sec
                    ):
                        self._waiting_for_pane = False
                        self._active_pane_prompt = None
                        if not self._is_processing_queue:
                            self._update_visible_phase_locked()
                        self._notify()
                        return

                    if (
                        not observed_working
                        and updated.status.is_settled
                        and (now - started_at) >= self._quick_settle_timeout_sec
                        and (now - last_output_change_at) >= min(self._output_quiescence_sec, 1.0)
                    ):
                        self._waiting_for_pane = False
                        self._active_pane_prompt = None
                        if not self._is_processing_queue:
                            self._update_visible_phase_locked()
                        self._notify()
                        return

                    if not self._is_processing_queue:
                        self.phase = ControlPhase.waiting_for_pane(
                            prompt=prompt,
                            pane_status=updated.status,
                            is_speaking=self.is_user_speaking,
                            queued_count=self.queued_count,
                        )
                    self._notify()

            if should_refresh:
                self.refresh_panes_and_auto_pair()
                return

    def _background_refresh_loop(self, generation: int) -> None:
        while True:
            time.sleep(2.5)
            with self._lock:
                if not self.is_active or self._session_generation != generation:
                    return
                busy = self._waiting_for_pane
            if not busy:
                try:
                    self.refresh_panes_and_auto_pair()
                except Exception:
                    pass

    # MARK: - Native Flock Voice Commands

    def _handle_flock_voice_command(self, command: FlockVoiceCommand, generation: int) -> bool:
        if command.kind is FlockVoiceCommandKind.PROMPT_FOR_PANE_SELECTION:
            with self._lock:
                self._is_awaiting_pane_selection = True
                self.phase = ControlPhase.awaiting_pane_selection(is_speaking=self.is_user_speaking)
                self._pane_selection_generation += 1
                sel_token = self._pane_selection_generation
            self._notify()
            threading.Thread(
                target=self._pane_selection_timeout,
                args=(sel_token,),
                daemon=True,
            ).start()
            threading.Thread(target=self._refresh_available_only, daemon=True).start()
            return True

        if command.kind is FlockVoiceCommandKind.WORKSPACE_ACTION and command.action is not None:
            action = command.action
            try:
                focused_id = self._transport.perform_flock_action(action)
            except Exception as exc:
                with self._lock:
                    if self.is_active and self._session_generation == generation:
                        self.phase = ControlPhase.error(str(exc))
                self._notify()
                time.sleep(3.0)
                with self._lock:
                    if self.is_active and self._session_generation == generation:
                        self._update_visible_phase_locked()
                self._notify()
                return True

            if action.syncs_focused_pane_after_action:
                time.sleep(0.15)
                discovery = self._transport.list_panes()
                with self._lock:
                    if not self.is_active or self._session_generation != generation:
                        return True
                    self.available_panes = list(discovery.panes)
                    self.flock_bridge_connected = discovery.flock_connected
                    self.local_herdr_connected = discovery.herdr_connected
                    next_id = focused_id or discovery.focused_pane_id
                    if next_id:
                        matched = next((p for p in discovery.panes if p.id == next_id), None)
                        if matched is not None:
                            self.paired_pane = matched
                            if self._set_last_paired_id:
                                self._set_last_paired_id(matched.id)

            with self._lock:
                if self.is_active and self._session_generation == generation:
                    self._flash_action_feedback_locked(action.feedback_label)
            self._notify()
            return True

        if command.kind is FlockVoiceCommandKind.SWITCH_TO_PANE:
            return self._handle_pane_switch_by_name(
                command.query,
                explicit_pane_keyword=command.explicit_pane_keyword,
                generation=generation,
            )

        return False

    def _handle_pane_switch_by_name(
        self,
        query: str,
        explicit_pane_keyword: bool,
        generation: int,
    ) -> bool:
        discovery = self._transport.list_panes()
        with self._lock:
            if not self.is_active or self._session_generation != generation:
                return True
            self.available_panes = list(discovery.panes)
            self.flock_bridge_connected = discovery.flock_connected
            self.local_herdr_connected = discovery.herdr_connected

        match = ControlPaneMatcher.best_match(query, discovery.panes)
        if match is not None:
            try:
                self._transport.focus(match)
            except Exception:
                pass
            with self._lock:
                if not self.is_active or self._session_generation != generation:
                    return True
                self._wait_generation += 1
                self._waiting_for_pane = False
                self._active_pane_prompt = None
                self._active_pane_status = match.status
                self.paired_pane = match
                if self._set_last_paired_id:
                    self._set_last_paired_id(match.id)
                self.last_transcript = f"Switched to {match.display_name}"
                self._flash_action_feedback_locked(f"Switched → {match.display_name}")
            self._notify()
            return True

        if explicit_pane_keyword:
            with self._lock:
                if self.is_active and self._session_generation == generation:
                    self._flash_action_feedback_locked(f'No pane matching "{query}"')
            self._notify()
            return True

        return False

    def _refresh_available_only(self) -> None:
        discovery = self._transport.list_panes()
        with self._lock:
            if not self.is_active:
                return
            self.available_panes = list(discovery.panes)
            self.flock_bridge_connected = discovery.flock_connected
            self.local_herdr_connected = discovery.herdr_connected
        self._notify()

    def _pane_selection_timeout(self, sel_token: int) -> None:
        time.sleep(12.0)
        with self._lock:
            if (
                not self.is_active
                or not self._is_awaiting_pane_selection
                or self._pane_selection_generation != sel_token
            ):
                return
            self._is_awaiting_pane_selection = False
            self._update_visible_phase_locked()
        self._notify()

    def _update_visible_phase_locked(self) -> None:
        if not self.is_active:
            return
        if self.paired_pane is None:
            self.phase = ControlPhase.no_pane_available("No active panes found")
        elif self._is_awaiting_pane_selection:
            self.phase = ControlPhase.awaiting_pane_selection(is_speaking=self.is_user_speaking)
        elif self._active_pane_prompt is not None and self._waiting_for_pane:
            self.phase = ControlPhase.waiting_for_pane(
                prompt=self._active_pane_prompt,
                pane_status=self._active_pane_status,
                is_speaking=self.is_user_speaking,
                queued_count=self.queued_count,
            )
        elif self._is_muted:
            self.phase = ControlPhase.muted(last_transcript=self.last_transcript)
        else:
            self.phase = ControlPhase.listening(
                is_speaking=self.is_user_speaking,
                queued_count=self.queued_count,
                last_transcript=self.last_transcript,
            )

    def _flash_cancelled_locked(self) -> None:
        self._banner_generation += 1
        token = self._banner_generation
        self.phase = ControlPhase.cancelled()
        threading.Thread(
            target=self._clear_banner_after,
            args=(token, ControlPhaseKind.CANCELLED, 0.75),
            daemon=True,
        ).start()

    def _flash_action_feedback_locked(self, message: str) -> None:
        self._banner_generation += 1
        token = self._banner_generation
        self.phase = ControlPhase.action_feedback(message)
        threading.Thread(
            target=self._clear_banner_after,
            args=(token, ControlPhaseKind.ACTION_FEEDBACK, 1.2),
            daemon=True,
        ).start()

    def _clear_banner_after(self, token: int, expected_kind: ControlPhaseKind, delay: float) -> None:
        time.sleep(delay)
        with self._lock:
            if (
                not self.is_active
                or self._banner_generation != token
                or self.phase.kind is not expected_kind
            ):
                return
            self._update_visible_phase_locked()
        self._notify()
