import threading
import time
import unittest

from flockerwhisper.core.control_client import (
    ControlDiscoveryResult,
    ControlPaneStatusSnapshot,
    UnixSocketControlTransport,
)
from flockerwhisper.core.control_coordinator import ControlSessionCoordinator
from flockerwhisper.core.models import (
    ControlCancelPhraseDetector,
    ControlPaneAutoPairer,
    ControlPaneSource,
    ControlPaneStatus,
    ControlPaneTarget,
    ControlPhaseKind,
)
from flockerwhisper.core.vad import VADConfiguration
from flockerwhisper.core.voice_commands import FlockWorkspaceAction


class _FakeTransport:
    def __init__(self, panes: list[ControlPaneTarget], focused_id: str | None = None) -> None:
        self.panes = list(panes)
        self.focused_id = focused_id
        self.prompts: list[tuple[str, str]] = []
        self.interrupts: list[tuple[str, bool]] = []
        self.focused: list[str] = []
        self.actions: list[FlockWorkspaceAction] = []
        self.lock = threading.Lock()

    def list_panes(self) -> ControlDiscoveryResult:
        with self.lock:
            return ControlDiscoveryResult(
                focused_pane_id=self.focused_id,
                panes=list(self.panes),
                flock_connected=True,
                herdr_connected=True,
            )

    def pane_status(self, target: ControlPaneTarget) -> ControlPaneStatusSnapshot:
        with self.lock:
            for p in self.panes:
                if p.id == target.id:
                    return ControlPaneStatusSnapshot(alive=True, pane=p)
            return ControlPaneStatusSnapshot(alive=False, pane=None)

    def send_prompt(self, text: str, target: ControlPaneTarget) -> None:
        with self.lock:
            self.prompts.append((target.id, text))

    def interrupt(self, target: ControlPaneTarget, hard: bool = False) -> None:
        with self.lock:
            self.interrupts.append((target.id, hard))

    def focus(self, target: ControlPaneTarget) -> None:
        with self.lock:
            self.focused.append(target.id)

    def perform_flock_action(self, action: FlockWorkspaceAction) -> str | None:
        with self.lock:
            self.actions.append(action)
            return self.focused_id


class ControlModeTests(unittest.TestCase):
    def _pane(self, pid: str, title: str, *, focused: bool = False, agent: str = "claude") -> ControlPaneTarget:
        return ControlPaneTarget(
            id=f"herdr::{pid}",
            backend_pane_id=pid,
            source=ControlPaneSource.DIRECT_HERDR,
            title=title,
            subtitle="Local Herdr",
            agent_kind=agent,
            status=ControlPaneStatus.IDLE,
            is_focused=focused,
            is_local=True,
        )

    def test_auto_pairer_priority(self) -> None:
        p1 = self._pane("p1", "Shell", agent="shell")
        p2 = self._pane("p2", "Claude", focused=True, agent="claude")
        p3 = self._pane("p3", "Codex", agent="codex")

        self.assertEqual(ControlPaneAutoPairer.select_pane([p1, p2, p3], "herdr::p3", "herdr::p2"), p3)
        self.assertEqual(ControlPaneAutoPairer.select_pane([p1, p2, p3], None, "herdr::p2"), p2)
        self.assertEqual(ControlPaneAutoPairer.select_pane([p1, p3], None, None), p3)

    def test_cancel_phrase_detector(self) -> None:
        self.assertTrue(ControlCancelPhraseDetector.is_pure_cancel_command("Stop!"))
        self.assertTrue(ControlCancelPhraseDetector.is_pure_cancel_command("cancel that"))
        self.assertFalse(ControlCancelPhraseDetector.is_pure_cancel_command("stop the server and restart it"))

    def test_parse_herdr_snapshot(self) -> None:
        raw = {
            "snapshot": {
                "focused_pane_id": "w1:p2",
                "workspaces": [{"workspace_id": "w1", "label": "work"}],
                "tabs": [{"tab_id": "t1", "label": "swap"}],
                "panes": [
                    {"pane_id": "w1:p2", "tab_id": "t1", "workspace_id": "w1", "cwd": "/home/dev"}
                ],
                "agents": [
                    {"pane_id": "w1:p2", "name": "Swap Agent", "agent": "claude", "agent_status": "idle"}
                ],
            }
        }
        focused, panes = UnixSocketControlTransport.parse_direct_herdr_snapshot(
            raw, socket_path="/tmp/test.sock", host_label="columbus"
        )
        self.assertEqual(focused, "herdr::columbus::w1:p2")
        self.assertEqual(len(panes), 1)
        self.assertEqual(panes[0].display_name, "Swap Agent")
        self.assertEqual(panes[0].subtitle, "columbus · work")
        self.assertEqual(panes[0].source, ControlPaneSource.FLOCK_REMOTE)

    def test_coordinator_relays_prompt_and_executes_cancel(self) -> None:
        pane = self._pane("w1:p1", "Main", focused=True)
        transport = _FakeTransport([pane], focused_id=pane.id)
        cfg = VADConfiguration(
            calibration_seconds=0.05,
            onset_hold_seconds=0.05,
            end_of_speech_silence_seconds=0.10,
            min_utterance_seconds=0.10,
        )
        coord = ControlSessionCoordinator(
            transport=transport,
            vad_config=cfg,
            poll_interval_sec=0.05,
            quick_settle_timeout_sec=0.15,
            output_quiescence_sec=0.10,
        )

        transcripts = iter(["run the tests", "stop"])
        coord.start(transcribe=lambda _s: next(transcripts))
        self.assertEqual(coord.paired_pane, pane)

        quiet = [0.0005] * 800
        speech = [0.09] * 800

        # Calibrate
        coord.ingest_audio_samples(quiet)

        # Utterance 1 -> "run the tests"
        for _ in range(3):
            coord.ingest_audio_samples(speech)
        for _ in range(3):
            coord.ingest_audio_samples(quiet)

        deadline = time.monotonic() + 2.0
        while not transport.prompts and time.monotonic() < deadline:
            time.sleep(0.02)

        self.assertEqual(len(transport.prompts), 1)
        self.assertIn("run the tests", transport.prompts[0][1])
        self.assertIn("[Voice Control Mode:", transport.prompts[0][1])

        # Utterance 2 -> "stop" triggers interrupt
        for _ in range(3):
            coord.ingest_audio_samples(speech)
        for _ in range(3):
            coord.ingest_audio_samples(quiet)

        deadline = time.monotonic() + 2.0
        while not transport.interrupts and time.monotonic() < deadline:
            time.sleep(0.02)

        self.assertEqual(len(transport.interrupts), 1)
        self.assertEqual(coord.phase.kind, ControlPhaseKind.CANCELLED)
        coord.stop()


if __name__ == "__main__":
    unittest.main()
