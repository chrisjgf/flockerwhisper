import unittest

from flockerwhisper.core.models import ControlPaneSource, ControlPaneStatus, ControlPaneTarget
from flockerwhisper.core.voice_commands import (
    ControlPaneMatcher,
    FlockVoiceCommandKind,
    FlockVoiceCommandParser,
    FlockWorkspaceAction,
)


class FlockVoiceCommandsTests(unittest.TestCase):
    def test_parses_workspace_actions_with_fillers(self) -> None:
        cmd = FlockVoiceCommandParser.parse("Hey Flock, please split screen!")
        self.assertIsNotNone(cmd)
        assert cmd is not None
        self.assertEqual(cmd.kind, FlockVoiceCommandKind.WORKSPACE_ACTION)
        self.assertEqual(cmd.action, FlockWorkspaceAction.SPLIT_RIGHT)

        cmd2 = FlockVoiceCommandParser.parse("next tab")
        assert cmd2 is not None
        self.assertEqual(cmd2.action, FlockWorkspaceAction.NEXT_TAB)

    def test_parses_two_step_and_single_shot_pane_switches(self) -> None:
        two = FlockVoiceCommandParser.parse("switch to a different pane")
        assert two is not None
        self.assertEqual(two.kind, FlockVoiceCommandKind.PROMPT_FOR_PANE_SELECTION)

        explicit = FlockVoiceCommandParser.parse("go to the security pane")
        assert explicit is not None
        self.assertEqual(explicit.kind, FlockVoiceCommandKind.SWITCH_TO_PANE)
        self.assertEqual(explicit.query, "security")
        self.assertTrue(explicit.explicit_pane_keyword)

        general = FlockVoiceCommandParser.parse("go to swap")
        assert general is not None
        self.assertEqual(general.kind, FlockVoiceCommandKind.SWITCH_TO_PANE)
        self.assertEqual(general.query, "swap")
        self.assertFalse(general.explicit_pane_keyword)

    def test_url_does_not_parse_as_pane_switch(self) -> None:
        self.assertIsNone(FlockVoiceCommandParser.parse("go to github.com"))

    def test_fuzzy_pane_matcher(self) -> None:
        panes = [
            ControlPaneTarget(
                id="herdr::columbus::w1:p1",
                backend_pane_id="w1:p1",
                source=ControlPaneSource.FLOCK_REMOTE,
                title="Security Audit",
                subtitle="columbus · work",
                agent_kind="claude",
                status=ControlPaneStatus.IDLE,
                is_focused=False,
                is_local=False,
            ),
            ControlPaneTarget(
                id="herdr::columbus::w2:p1",
                backend_pane_id="w2:p1",
                source=ControlPaneSource.FLOCK_REMOTE,
                title="tgbp-swap",
                subtitle="columbus · swap",
                agent_kind="codex",
                status=ControlPaneStatus.IDLE,
                is_focused=True,
                is_local=False,
            ),
        ]
        m = ControlPaneMatcher.best_match("securty", panes)
        self.assertIsNotNone(m)
        assert m is not None
        self.assertEqual(m.id, "herdr::columbus::w1:p1")
        self.assertIsNone(ControlPaneMatcher.best_match("unrelated-xyz", panes))


if __name__ == "__main__":
    unittest.main()
