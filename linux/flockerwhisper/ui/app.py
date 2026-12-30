from __future__ import annotations

import logging
import signal
import threading
import time
from typing import Any

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
from gi.repository import Gdk, Gio, GLib, Gtk  # noqa: E402

from ..core.audio import AudioCaptureError, AudioCaptureService
from ..core.auto_paste import AutoPasteResult, AutoPasteService
from ..core.autostart import is_launch_at_login_enabled, set_launch_at_login
from ..core.control_coordinator import ControlSessionCoordinator
from ..core.ipc import IPCServer
from ..core.models import (
    AppMode,
    ModelEngineStatus,
    ModelStatusKind,
    OverlayPhase,
    OverlayPhaseKind,
    PasteShortcut,
    WhisperModelOption,
)
from ..core.settings import AppSettings
from ..core.store import TranscriptStore
from ..core.whisper_engine import (
    WhisperCancelledError,
    WhisperEmptyAudioError,
    WhisperEngine,
)
from .history_window import HistoryWindow
from .overlay_window import OverlayHUDWindow
from .tray import StatusNotifierTray

logger = logging.getLogger(__name__)


class FlockerwhisperApp(Gtk.Application):
    """Main GTK4 daemon controller for Flockerwhisper Linux."""

    def __init__(self, initial_action: str | None = None) -> None:
        super().__init__(
            application_id="com.flockerwhisper.app",
            flags=Gio.ApplicationFlags.FLAGS_NONE,
        )
        self._initial_action = initial_action

        self.settings = AppSettings()
        self.transcript_store = TranscriptStore()
        self.audio_service = AudioCaptureService(bar_count=64)
        self.whisper_engine = WhisperEngine()
        self.auto_paste_service = AutoPasteService(
            get_restore_token=lambda: self.settings.portal_restore_token,
            set_restore_token=self._save_portal_token,
        )
        self.control_coordinator = ControlSessionCoordinator(
            get_last_paired_id=lambda: self.settings.control_last_paired_pane_id,
            set_last_paired_id=self._save_last_paired_pane,
            on_state_changed=lambda: GLib.idle_add(self._on_control_state_changed),
        )

        self.mode: AppMode = AppMode.DICTATION
        self.phase: OverlayPhase = OverlayPhase.hidden()
        self.model_status: ModelEngineStatus = ModelEngineStatus.idle()
        self.control_model_status: ModelEngineStatus = ModelEngineStatus.idle()
        self.waveform_levels: list[float] = [0.0] * 64
        self.is_compact_hud: bool = self.settings.is_compact_hud
        self.launch_at_login: bool = is_launch_at_login_enabled()

        self._overlay: OverlayHUDWindow | None = None
        self._history: HistoryWindow | None = None
        self._tray: StatusNotifierTray | None = None
        self._ipc: IPCServer | None = None

        self._cancel_event: threading.Event | None = None
        self._progress_timer_id: int | None = None
        self._dismiss_timer_id: int | None = None
        self._session_seq: int = 0
        self._started: bool = False

    def do_activate(self) -> None:
        if self._started:
            # Second activation from desktop launcher opens History window.
            self.open_history()
            return

        self._started = True
        # Keep daemon running even when all windows are hidden.
        self.hold()

        self.transcript_store.set_on_change(lambda: GLib.idle_add(self._refresh_history_if_open))

        self._overlay = OverlayHUDWindow(self)
        self._history = HistoryWindow(self)

        self._tray = StatusNotifierTray(
            on_open_history=self.toggle_history,
            on_toggle_dictation=self.toggle_from_hotkey,
            on_toggle_control=self.toggle_control_mode,
            on_toggle_auto_paste=lambda: self.set_auto_paste_enabled(not self.settings.auto_paste_enabled),
            on_quit=self.quit_app,
            get_menu_state=self._tray_menu_state,
        )
        self._tray.start()

        self._ipc = IPCServer(handler=self._handle_ipc_command)
        self._ipc.start()

        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGINT, self._on_unix_signal)
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGTERM, self._on_unix_signal)

        # Silently restore saved Wayland RemoteDesktop portal permission (never pops up at boot)
        threading.Thread(
            target=self._silent_restore_auto_paste,
            name="flockerwhisper-portal-init",
            daemon=True,
        ).start()

        # Preload Control Mode fast model first, then Dictation model
        self._preload_models()
        self._update_tray()

        if self._initial_action == "toggle":
            GLib.idle_add(self.toggle_from_hotkey)
        elif self._initial_action == "control":
            GLib.idle_add(self.switch_to_control_mode)
        elif self._initial_action == "history":
            GLib.idle_add(self.open_history)

    def _on_unix_signal(self) -> bool:
        self.quit_app()
        return False

    def quit_app(self) -> None:
        self.control_coordinator.stop()
        self.audio_service.cancel_recording()
        if self._ipc is not None:
            self._ipc.stop()
        if self._tray is not None:
            self._tray.stop()
        self.release()
        self.quit()

    # MARK: - Settings & Persistence Callbacks

    def _save_portal_token(self, token: str) -> None:
        self.settings.portal_restore_token = token
        self.settings.save()

    def _save_last_paired_pane(self, pane_id: str) -> None:
        self.settings.control_last_paired_pane_id = pane_id
        self.settings.save()

    def select_model(self, option: WhisperModelOption) -> None:
        if option is self.settings.selected_model:
            return
        self.settings.selected_model = option
        self.settings.save()
        self._preload_dictation_model()
        self._refresh_history_if_open()
        self._update_tray()

    def select_control_model(self, option: WhisperModelOption) -> None:
        if option is self.settings.selected_control_model:
            return
        self.settings.selected_control_model = option
        self.settings.save()
        self._preload_control_model()
        self._refresh_history_if_open()

    def set_auto_paste_enabled(self, enabled: bool) -> None:
        self.settings.auto_paste_enabled = enabled
        self.settings.save()
        if enabled and not self.auto_paste_service.is_authorized:
            self.request_paste_permission()
        self._refresh_history_if_open()
        self._update_tray()

    def set_paste_shortcut(self, shortcut: PasteShortcut) -> None:
        self.settings.paste_shortcut = shortcut
        self.settings.save()
        self._refresh_history_if_open()

    def set_launch_at_login(self, enabled: bool) -> None:
        self.launch_at_login = set_launch_at_login(enabled)
        self._refresh_history_if_open()

    def toggle_compact_hud(self) -> None:
        self.is_compact_hud = not self.is_compact_hud
        self.settings.is_compact_hud = self.is_compact_hud
        self.settings.save()
        if self._overlay is not None and self._overlay.get_visible():
            self._overlay.sync_view()

    def request_paste_permission(self) -> None:
        def _worker() -> None:
            self.auto_paste_service.request_permission()
            GLib.idle_add(self._refresh_history_if_open)

        threading.Thread(target=_worker, name="flockerwhisper-portal-auth", daemon=True).start()

    def _silent_restore_auto_paste(self) -> None:
        self.auto_paste_service.try_silent_connect()
        GLib.idle_add(self._refresh_history_if_open)

    # MARK: - Clipboard

    def copy_to_clipboard(self, text: str) -> None:
        display = Gdk.Display.get_default()
        if display is None:
            return
        try:
            display.get_clipboard().set(text)
        except Exception as exc:
            logger.warning("Failed to set CLIPBOARD: %s", exc)
        try:
            display.get_primary_clipboard().set(text)
        except Exception:
            pass

    # MARK: - History Window

    def open_history(self) -> None:
        if self._history is None:
            return
        self._history.refresh()
        self._history.present()

    def toggle_history(self) -> None:
        if self._history is None:
            return
        if self._history.get_visible():
            self._history.set_visible(False)
        else:
            self.open_history()

    def _refresh_history_if_open(self) -> bool:
        if self._history is not None and self._history.get_visible():
            self._history.refresh()
        return False

    # MARK: - Hotkey & Dictation Flow

    def toggle_from_hotkey(self) -> None:
        if self.mode is AppMode.CONTROL:
            self.exit_control_mode()
            return
        if self.phase.kind in (
            OverlayPhaseKind.HIDDEN,
            OverlayPhaseKind.COPIED,
            OverlayPhaseKind.ERROR,
        ):
            self.start_recording_flow()
        elif self.phase.kind is OverlayPhaseKind.RECORDING:
            self.stop_and_transcribe()

    def toggle_control_mode(self) -> None:
        if self.mode is AppMode.CONTROL:
            self.exit_control_mode()
        else:
            self.switch_to_control_mode()

    def start_recording_flow(self) -> None:
        self._cancel_timers()
        self._cancel_active_transcription()
        self._session_seq += 1
        seq = self._session_seq

        self.mode = AppMode.DICTATION
        self.waveform_levels = [0.0] * 64
        if self._overlay is not None:
            self._overlay.reset_waveforms()
        self._show_hud(OverlayPhase.recording())

        try:
            self.audio_service.start_recording(
                on_levels=lambda lvls: GLib.idle_add(self._on_dictation_levels, seq, lvls),
                on_error=lambda msg: GLib.idle_add(self._on_audio_error, seq, msg),
            )
        except AudioCaptureError as exc:
            self._show_hud(OverlayPhase.error(str(exc), show_audio_help=True))

    def _on_dictation_levels(self, seq: int, levels: list[float]) -> bool:
        if seq != self._session_seq or self.mode is not AppMode.DICTATION or not self.phase.is_recording:
            return False
        self.waveform_levels = levels
        if self._overlay is not None and self._overlay.get_visible():
            self._overlay.update_waveform(levels)
        return False

    def _on_audio_error(self, seq: int, msg: str) -> bool:
        if seq != self._session_seq:
            return False
        self.audio_service.cancel_recording()
        if self.mode is AppMode.CONTROL:
            self.control_coordinator.stop()
            self.mode = AppMode.DICTATION
        self._show_hud(OverlayPhase.error(msg, show_audio_help=True))
        return False

    def stop_and_transcribe(self) -> None:
        if self.mode is not AppMode.DICTATION or not self.phase.is_recording:
            return

        samples, duration = self.audio_service.stop_recording()
        self.waveform_levels = [0.0] * 64

        if len(samples) <= 1600:
            self._hide_hud()
            return

        self._session_seq += 1
        seq = self._session_seq
        cancel_ev = threading.Event()
        self._cancel_event = cancel_ev
        variant = self.settings.selected_model.value

        self._show_hud(OverlayPhase.transcribing(0.08, "Analysing audio…"))
        self._start_smooth_progress_ticker(seq)

        def _worker() -> None:
            try:
                text = self.whisper_engine.transcribe(
                    samples=samples,
                    variant=variant,
                    low_latency=False,
                    cancel_event=cancel_ev,
                    on_status=lambda st: GLib.idle_add(self._on_dictation_model_status, st),
                    on_progress=lambda p, txt: GLib.idle_add(self._on_transcribe_progress, seq, p, txt),
                )
                GLib.idle_add(self._on_transcription_done, seq, text, duration, variant)
            except (WhisperCancelledError, WhisperEmptyAudioError):
                GLib.idle_add(self._on_transcription_cancelled, seq)
            except Exception as exc:
                GLib.idle_add(self._on_transcription_failed, seq, str(exc))

        threading.Thread(target=_worker, name="flockerwhisper-transcribe", daemon=True).start()

    def _on_transcribe_progress(self, seq: int, progress: float, status_text: str) -> bool:
        if seq != self._session_seq or not self.phase.is_processing:
            return False
        nxt = max(self.phase.progress, progress)
        if self.model_status.kind is ModelStatusKind.DOWNLOADING:
            self.phase = OverlayPhase.downloading_model(nxt, status_text)
        else:
            self.phase = OverlayPhase.transcribing(nxt, status_text)
        if self._overlay is not None:
            self._overlay.sync_view()
        return False

    def _on_transcription_done(
        self,
        seq: int,
        text: str,
        duration: float,
        variant: str,
    ) -> bool:
        if seq != self._session_seq:
            return False
        self._stop_progress_ticker()
        self._cancel_event = None

        if not text:
            self._hide_hud()
            return False

        # Copy to CLIPBOARD + PRIMARY while HUD is still mapped on Wayland!
        self.copy_to_clipboard(text)
        self.transcript_store.add(text=text, duration_seconds=duration, model_variant=variant)

        if self.settings.auto_paste_enabled and self.auto_paste_service.is_authorized:
            # Hide HUD immediately so Wayland restores keyboard focus to the user's app before pasting.
            self._hide_hud(immediate=True)
            shortcut = self.settings.paste_shortcut

            def _do_paste() -> None:
                res = self.auto_paste_service.paste(
                    shortcut=shortcut,
                    prompt_if_untrusted=False,
                    settle_delay_sec=0.11,
                )
                if res is not AutoPasteResult.PASTED:
                    GLib.idle_add(
                        self._show_copied_feedback,
                        seq,
                        text,
                        False,
                        res is AutoPasteResult.PERMISSION_REQUIRED,
                    )

            threading.Thread(target=_do_paste, name="flockerwhisper-paste", daemon=True).start()
            return False

        needs_perm = self.settings.auto_paste_enabled and not self.auto_paste_service.is_authorized
        self._show_copied_feedback(seq, text, False, needs_perm)
        return False

    def _show_copied_feedback(
        self,
        seq: int,
        text: str,
        did_auto_paste: bool,
        needs_permission: bool,
    ) -> bool:
        if seq != self._session_seq:
            return False
        self._show_hud(
            OverlayPhase.copied(
                preview=text,
                did_auto_paste=did_auto_paste,
                needs_paste_permission=needs_permission,
            )
        )
        delay_ms = 2600 if needs_permission else 600
        self._dismiss_timer_id = GLib.timeout_add(delay_ms, self._on_dismiss_timer, seq)
        return False

    def _on_dismiss_timer(self, seq: int) -> bool:
        self._dismiss_timer_id = None
        if seq == self._session_seq and self.mode is AppMode.DICTATION:
            self._hide_hud()
        return False

    def _on_transcription_cancelled(self, seq: int) -> bool:
        if seq != self._session_seq:
            return False
        self._stop_progress_ticker()
        self._cancel_event = None
        self._hide_hud()
        return False

    def _on_transcription_failed(self, seq: int, message: str) -> bool:
        if seq != self._session_seq:
            return False
        self._stop_progress_ticker()
        self._cancel_event = None
        self._show_hud(OverlayPhase.error(message, show_audio_help=False))
        return False

    def cancel_current_session(self) -> None:
        if self.mode is AppMode.CONTROL:
            self.exit_control_mode()
            return
        self._cancel_timers()
        self._cancel_active_transcription()
        self._session_seq += 1
        self.audio_service.cancel_recording()
        self.waveform_levels = [0.0] * 64
        self._hide_hud()

    # MARK: - Control Mode Flow

    def switch_to_control_mode(self) -> None:
        self._cancel_timers()
        self._cancel_active_transcription()
        self.audio_service.cancel_recording()
        self._session_seq += 1
        seq = self._session_seq

        self.mode = AppMode.CONTROL
        self.phase = OverlayPhase.recording()
        self.waveform_levels = [0.0] * 64

        if self._overlay is not None:
            self._overlay.reset_waveforms()
            self._overlay.sync_view()
            self._overlay.show_smooth()
        self._update_tray()
        self._refresh_history_if_open()

        self._preload_control_model()

        def _transcribe_control(samples: list[float]) -> str:
            variant = self.settings.selected_control_model.value
            return self.whisper_engine.transcribe(
                samples=samples,
                variant=variant,
                low_latency=True,
                on_status=lambda st: GLib.idle_add(self._on_control_model_status, st),
            )

        def _on_recorded(text: str, duration: float) -> None:
            variant = self.settings.selected_control_model.value
            GLib.idle_add(self.transcript_store.add, text, duration, variant)

        def _boot_control() -> None:
            self.control_coordinator.start(
                transcribe=_transcribe_control,
                on_transcript_recorded=_on_recorded,
            )
            GLib.idle_add(self._start_control_audio, seq)

        threading.Thread(target=_boot_control, name="flockerwhisper-ctrl-start", daemon=True).start()

    def _start_control_audio(self, seq: int) -> bool:
        if seq != self._session_seq or self.mode is not AppMode.CONTROL:
            return False
        try:
            self.audio_service.start_continuous_capture(
                on_frame=lambda samples, lvls: self._on_control_audio_frame(seq, samples, lvls),
                on_error=lambda msg: GLib.idle_add(self._on_audio_error, seq, msg),
            )
        except AudioCaptureError as exc:
            self.control_coordinator.stop()
            self.mode = AppMode.DICTATION
            self._show_hud(OverlayPhase.error(str(exc), show_audio_help=True))
        return False

    def _on_control_audio_frame(self, seq: int, samples: list[float], levels: list[float]) -> None:
        if seq != self._session_seq or self.mode is not AppMode.CONTROL:
            return
        if samples:
            self.control_coordinator.ingest_audio_samples(samples)
        GLib.idle_add(self._update_control_waveform, seq, levels)

    def _update_control_waveform(self, seq: int, levels: list[float]) -> bool:
        if seq != self._session_seq or self.mode is not AppMode.CONTROL:
            return False
        self.waveform_levels = levels
        if self._overlay is not None and self._overlay.get_visible():
            self._overlay.update_waveform(levels)
        return False

    def _on_control_state_changed(self) -> bool:
        if self.mode is AppMode.CONTROL and self._overlay is not None and self._overlay.get_visible():
            self._overlay.sync_view()
        self._update_tray()
        return False

    def refresh_control_panes(self) -> None:
        threading.Thread(
            target=self.control_coordinator.refresh_panes_and_auto_pair,
            name="flockerwhisper-ctrl-manual-refresh",
            daemon=True,
        ).start()

    def switch_to_dictation_mode(self) -> None:
        self.control_coordinator.stop()
        self.audio_service.stop_continuous_capture()
        self.mode = AppMode.DICTATION
        self.start_recording_flow()

    def exit_control_mode(self) -> None:
        self.control_coordinator.stop()
        self.audio_service.stop_continuous_capture()
        self.waveform_levels = [0.0] * 64
        self.mode = AppMode.DICTATION
        self._hide_hud()

    # MARK: - Model Preloading

    def _preload_models(self) -> None:
        self._preload_control_model()
        self._preload_dictation_model()

    def _preload_control_model(self) -> None:
        variant = self.settings.selected_control_model.value

        def _worker() -> None:
            try:
                self.whisper_engine.preload(
                    variant,
                    on_status=lambda st: GLib.idle_add(self._on_control_model_status, st),
                )
            except Exception:
                pass

        threading.Thread(target=_worker, name="flockerwhisper-preload-ctrl", daemon=True).start()

    def _preload_dictation_model(self) -> None:
        variant = self.settings.selected_model.value

        def _worker() -> None:
            try:
                self.whisper_engine.preload(
                    variant,
                    on_status=lambda st: GLib.idle_add(self._on_dictation_model_status, st),
                )
            except Exception:
                pass

        threading.Thread(target=_worker, name="flockerwhisper-preload-dict", daemon=True).start()

    def _on_dictation_model_status(self, status: ModelEngineStatus) -> bool:
        self.model_status = status
        self._refresh_history_if_open()
        self._update_tray()
        return False

    def _on_control_model_status(self, status: ModelEngineStatus) -> bool:
        self.control_model_status = status
        if self.mode is AppMode.CONTROL and self._overlay is not None and self._overlay.get_visible():
            self._overlay.sync_view()
        return False

    # MARK: - HUD & Tray Helpers

    def _show_hud(self, phase: OverlayPhase) -> None:
        self.phase = phase
        if self._overlay is not None:
            self._overlay.sync_view()
            if not self._overlay.get_visible():
                self._overlay.show_smooth()
        self._update_tray()
        self._refresh_history_if_open()

    def _hide_hud(self, immediate: bool = False) -> None:
        self.phase = OverlayPhase.hidden()
        if self._overlay is not None and self._overlay.get_visible():
            self._overlay.hide_smooth(immediate=immediate)
        self._update_tray()
        self._refresh_history_if_open()

    def _tray_menu_state(self) -> dict[str, object]:
        return {
            "is_recording": self.mode is AppMode.DICTATION and self.phase.is_recording,
            "is_control": self.mode is AppMode.CONTROL,
            "model_label": self.model_status.short_label,
            "auto_paste": self.settings.auto_paste_enabled,
        }

    def _update_tray(self) -> None:
        if self._tray is None:
            return
        if self.mode is AppMode.CONTROL:
            state = "control"
            pane_name = (
                self.control_coordinator.paired_pane.display_name
                if self.control_coordinator.paired_pane
                else "No pane"
            )
            tip = f"Control Mode · {pane_name}"
        elif self.phase.kind is OverlayPhaseKind.RECORDING:
            state = "recording"
            tip = "Listening… Press Alt+Space to stop"
        elif self.phase.is_processing:
            state = "processing"
            tip = self.phase.status_text or "Transcribing…"
        else:
            state = "idle"
            tip = f"{self.model_status.short_label} — Press Alt+Space to dictate"
        self._tray.update(state, tip)

    def _start_smooth_progress_ticker(self, seq: int) -> None:
        self._stop_progress_ticker()
        started = time.monotonic()

        def _tick() -> bool:
            if seq != self._session_seq or self.phase.kind is not OverlayPhaseKind.TRANSCRIBING:
                self._progress_timer_id = None
                return False
            elapsed = time.monotonic() - started
            # Smooth asymptotic curve matched to ~1.6s CPU inference (reaches ~91% smoothly)
            import math

            curve = 0.08 + 0.84 * (1.0 - math.exp(-elapsed / 1.15))
            nxt = max(self.phase.progress, min(0.92, curve))
            if nxt > self.phase.progress + 0.002:
                status = self.phase.status_text
                if elapsed > 0.35 and status == "Analysing audio…":
                    status = "Converting speech to text…"
                self.phase = OverlayPhase.transcribing(nxt, status)
                if self._overlay is not None:
                    self._overlay.sync_view()
            return True

        self._progress_timer_id = GLib.timeout_add(45, _tick)

    def _stop_progress_ticker(self) -> None:
        if self._progress_timer_id is not None:
            GLib.source_remove(self._progress_timer_id)
            self._progress_timer_id = None

    def _cancel_timers(self) -> None:
        self._stop_progress_ticker()
        if self._dismiss_timer_id is not None:
            GLib.source_remove(self._dismiss_timer_id)
            self._dismiss_timer_id = None

    def _cancel_active_transcription(self) -> None:
        if self._cancel_event is not None:
            self._cancel_event.set()
            self._cancel_event = None

    # MARK: - IPC Handler

    def _handle_ipc_command(self, command: str, _params: dict[str, Any]) -> dict[str, Any]:
        if command == "toggle":
            GLib.idle_add(self.toggle_from_hotkey)
            return {"ok": True, "mode": self.mode.value, "phase": self.phase.kind.value}
        if command == "control":
            GLib.idle_add(self.toggle_control_mode)
            return {"ok": True, "mode": self.mode.value}
        if command == "cancel":
            GLib.idle_add(self.cancel_current_session)
            return {"ok": True}
        if command == "history":
            GLib.idle_add(self.toggle_history)
            return {"ok": True}
        if command == "quit":
            GLib.idle_add(self.quit_app)
            return {"ok": True}
        if command == "status":
            pane = self.control_coordinator.paired_pane
            return {
                "ok": True,
                "mode": self.mode.value,
                "phase": self.phase.kind.value,
                "model": self.settings.selected_model.value,
                "modelStatus": self.model_status.short_label,
                "controlModel": self.settings.selected_control_model.value,
                "controlModelStatus": self.control_model_status.short_label,
                "autoPasteEnabled": self.settings.auto_paste_enabled,
                "autoPasteAuthorized": self.auto_paste_service.is_authorized,
                "pasteShortcut": self.settings.paste_shortcut.value,
                "pairedPane": pane.display_name if pane else None,
                "historyCount": len(self.transcript_store.items),
            }
        return {"ok": False, "error": f"Unknown command: {command}"}
