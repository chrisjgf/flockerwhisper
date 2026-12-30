from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
import re

from .models import ControlPaneTarget


class FlockWorkspaceAction(str, Enum):
    SPLIT_RIGHT = "split_right"
    SPLIT_DOWN = "split_down"
    TOGGLE_ZOOM = "toggle_zoom"
    TOGGLE_FLOAT = "toggle_float"
    NEW_TAB = "new_tab"
    NEXT_TAB = "next_tab"
    PREVIOUS_TAB = "prev_tab"
    FOCUS_LEFT = "focus_left"
    FOCUS_RIGHT = "focus_right"
    FOCUS_UP = "focus_up"
    FOCUS_DOWN = "focus_down"
    TOGGLE_BROWSER = "toggle_browser"
    TOGGLE_SIDEBAR = "toggle_sidebar"
    SHOW_FLOCK = "show_flock"

    @property
    def feedback_label(self) -> str:
        labels = {
            FlockWorkspaceAction.SPLIT_RIGHT: "Split screen",
            FlockWorkspaceAction.SPLIT_DOWN: "Split down",
            FlockWorkspaceAction.TOGGLE_ZOOM: "Toggled zoom",
            FlockWorkspaceAction.TOGGLE_FLOAT: "Toggled float",
            FlockWorkspaceAction.NEW_TAB: "New tab",
            FlockWorkspaceAction.NEXT_TAB: "Next tab",
            FlockWorkspaceAction.PREVIOUS_TAB: "Previous tab",
            FlockWorkspaceAction.FOCUS_LEFT: "Pane left",
            FlockWorkspaceAction.FOCUS_RIGHT: "Pane right",
            FlockWorkspaceAction.FOCUS_UP: "Pane up",
            FlockWorkspaceAction.FOCUS_DOWN: "Pane down",
            FlockWorkspaceAction.TOGGLE_BROWSER: "Toggled browser",
            FlockWorkspaceAction.TOGGLE_SIDEBAR: "Toggled sidebar",
            FlockWorkspaceAction.SHOW_FLOCK: "Flock",
        }
        return labels[self]

    @property
    def syncs_focused_pane_after_action(self) -> bool:
        return self in (
            FlockWorkspaceAction.SPLIT_RIGHT,
            FlockWorkspaceAction.SPLIT_DOWN,
            FlockWorkspaceAction.NEW_TAB,
            FlockWorkspaceAction.NEXT_TAB,
            FlockWorkspaceAction.PREVIOUS_TAB,
            FlockWorkspaceAction.FOCUS_LEFT,
            FlockWorkspaceAction.FOCUS_RIGHT,
            FlockWorkspaceAction.FOCUS_UP,
            FlockWorkspaceAction.FOCUS_DOWN,
        )


class FlockVoiceCommandKind(str, Enum):
    WORKSPACE_ACTION = "workspace_action"
    PROMPT_FOR_PANE_SELECTION = "prompt_for_pane_selection"
    SWITCH_TO_PANE = "switch_to_pane"


@dataclass(frozen=True)
class FlockVoiceCommand:
    kind: FlockVoiceCommandKind
    action: FlockWorkspaceAction | None = None
    query: str = ""
    explicit_pane_keyword: bool = False

    @classmethod
    def workspace_action(cls, action: FlockWorkspaceAction) -> FlockVoiceCommand:
        return cls(kind=FlockVoiceCommandKind.WORKSPACE_ACTION, action=action)

    @classmethod
    def prompt_for_pane_selection(cls) -> FlockVoiceCommand:
        return cls(kind=FlockVoiceCommandKind.PROMPT_FOR_PANE_SELECTION)

    @classmethod
    def switch_to_pane(cls, query: str, explicit_pane_keyword: bool) -> FlockVoiceCommand:
        return cls(
            kind=FlockVoiceCommandKind.SWITCH_TO_PANE,
            query=query,
            explicit_pane_keyword=explicit_pane_keyword,
        )


class FlockVoiceCommandParser:
    _EXACT_ACTION_MAP: dict[str, FlockWorkspaceAction] = {
        "split screen": FlockWorkspaceAction.SPLIT_RIGHT,
        "split the screen": FlockWorkspaceAction.SPLIT_RIGHT,
        "split pane": FlockWorkspaceAction.SPLIT_RIGHT,
        "split the pane": FlockWorkspaceAction.SPLIT_RIGHT,
        "split right": FlockWorkspaceAction.SPLIT_RIGHT,
        "split pane right": FlockWorkspaceAction.SPLIT_RIGHT,
        "split screen right": FlockWorkspaceAction.SPLIT_RIGHT,
        "split vertically": FlockWorkspaceAction.SPLIT_RIGHT,
        "vertical split": FlockWorkspaceAction.SPLIT_RIGHT,
        "split down": FlockWorkspaceAction.SPLIT_DOWN,
        "split pane down": FlockWorkspaceAction.SPLIT_DOWN,
        "split screen down": FlockWorkspaceAction.SPLIT_DOWN,
        "split horizontally": FlockWorkspaceAction.SPLIT_DOWN,
        "horizontal split": FlockWorkspaceAction.SPLIT_DOWN,
        "split bottom": FlockWorkspaceAction.SPLIT_DOWN,
        "zoom pane": FlockWorkspaceAction.TOGGLE_ZOOM,
        "unzoom pane": FlockWorkspaceAction.TOGGLE_ZOOM,
        "toggle zoom": FlockWorkspaceAction.TOGGLE_ZOOM,
        "zoom in": FlockWorkspaceAction.TOGGLE_ZOOM,
        "zoom out": FlockWorkspaceAction.TOGGLE_ZOOM,
        "maximize pane": FlockWorkspaceAction.TOGGLE_ZOOM,
        "fullscreen pane": FlockWorkspaceAction.TOGGLE_ZOOM,
        "full screen pane": FlockWorkspaceAction.TOGGLE_ZOOM,
        "float pane": FlockWorkspaceAction.TOGGLE_FLOAT,
        "unfloat pane": FlockWorkspaceAction.TOGGLE_FLOAT,
        "dock pane": FlockWorkspaceAction.TOGGLE_FLOAT,
        "toggle float": FlockWorkspaceAction.TOGGLE_FLOAT,
        "new tab": FlockWorkspaceAction.NEW_TAB,
        "open new tab": FlockWorkspaceAction.NEW_TAB,
        "open a new tab": FlockWorkspaceAction.NEW_TAB,
        "create new tab": FlockWorkspaceAction.NEW_TAB,
        "create a new tab": FlockWorkspaceAction.NEW_TAB,
        "next tab": FlockWorkspaceAction.NEXT_TAB,
        "go to next tab": FlockWorkspaceAction.NEXT_TAB,
        "switch to next tab": FlockWorkspaceAction.NEXT_TAB,
        "previous tab": FlockWorkspaceAction.PREVIOUS_TAB,
        "prev tab": FlockWorkspaceAction.PREVIOUS_TAB,
        "go to previous tab": FlockWorkspaceAction.PREVIOUS_TAB,
        "switch to previous tab": FlockWorkspaceAction.PREVIOUS_TAB,
        "pane left": FlockWorkspaceAction.FOCUS_LEFT,
        "focus left": FlockWorkspaceAction.FOCUS_LEFT,
        "focus left pane": FlockWorkspaceAction.FOCUS_LEFT,
        "go to left pane": FlockWorkspaceAction.FOCUS_LEFT,
        "switch to left pane": FlockWorkspaceAction.FOCUS_LEFT,
        "left pane": FlockWorkspaceAction.FOCUS_LEFT,
        "pane right": FlockWorkspaceAction.FOCUS_RIGHT,
        "focus right": FlockWorkspaceAction.FOCUS_RIGHT,
        "focus right pane": FlockWorkspaceAction.FOCUS_RIGHT,
        "go to right pane": FlockWorkspaceAction.FOCUS_RIGHT,
        "switch to right pane": FlockWorkspaceAction.FOCUS_RIGHT,
        "right pane": FlockWorkspaceAction.FOCUS_RIGHT,
        "pane up": FlockWorkspaceAction.FOCUS_UP,
        "focus up": FlockWorkspaceAction.FOCUS_UP,
        "top pane": FlockWorkspaceAction.FOCUS_UP,
        "upper pane": FlockWorkspaceAction.FOCUS_UP,
        "pane down": FlockWorkspaceAction.FOCUS_DOWN,
        "focus down": FlockWorkspaceAction.FOCUS_DOWN,
        "bottom pane": FlockWorkspaceAction.FOCUS_DOWN,
        "lower pane": FlockWorkspaceAction.FOCUS_DOWN,
        "toggle browser": FlockWorkspaceAction.TOGGLE_BROWSER,
        "toggle browser pane": FlockWorkspaceAction.TOGGLE_BROWSER,
        "open browser pane": FlockWorkspaceAction.TOGGLE_BROWSER,
        "show browser pane": FlockWorkspaceAction.TOGGLE_BROWSER,
        "hide browser pane": FlockWorkspaceAction.TOGGLE_BROWSER,
        "split browser": FlockWorkspaceAction.TOGGLE_BROWSER,
        "toggle sidebar": FlockWorkspaceAction.TOGGLE_SIDEBAR,
        "show sidebar": FlockWorkspaceAction.TOGGLE_SIDEBAR,
        "hide sidebar": FlockWorkspaceAction.TOGGLE_SIDEBAR,
        "show flock": FlockWorkspaceAction.SHOW_FLOCK,
        "focus flock": FlockWorkspaceAction.SHOW_FLOCK,
        "open flock": FlockWorkspaceAction.SHOW_FLOCK,
        "bring up flock": FlockWorkspaceAction.SHOW_FLOCK,
        "switch to flock": FlockWorkspaceAction.SHOW_FLOCK,
    }

    _TWO_STEP_PANE_TRIGGERS: frozenset[str] = frozenset(
        {
            "go to a different pane",
            "go to different pane",
            "go to another pane",
            "switch to a different pane",
            "switch to different pane",
            "switch to another pane",
            "switch pane",
            "switch panes",
            "change pane",
            "change panes",
            "different pane",
            "another pane",
            "pick a pane",
            "select a pane",
            "choose a pane",
            "go to a different tab",
            "go to another tab",
            "switch to a different tab",
            "switch to another tab",
            "switch tab",
            "change tab",
            "different tab",
        }
    )

    _EXPLICIT_SWITCH_PREFIXES: tuple[str, ...] = (
        "go to the pane ",
        "go to pane ",
        "switch to the pane ",
        "switch to pane ",
        "switch pane to ",
        "change pane to ",
        "focus pane ",
        "focus the pane ",
        "open pane ",
        "open the pane ",
        "pair with ",
        "pair to ",
        "pair with pane ",
        "go to the tab ",
        "go to tab ",
        "switch to the tab ",
        "switch to tab ",
        "jump to pane ",
        "jump to tab ",
    )

    _GENERAL_SWITCH_PREFIXES: tuple[str, ...] = (
        "go to ",
        "switch to ",
        "jump to ",
        "focus ",
        "focus on ",
    )

    _URL_MARKERS: tuple[str, ...] = (
        "http://",
        "https://",
        "www.",
        ".com",
        ".io",
        ".org",
        ".net",
        ".dev",
        ".co",
        " dot com",
        " dot io",
        " dot org",
    )

    @classmethod
    def parse(cls, raw_text: str) -> FlockVoiceCommand | None:
        trimmed = raw_text.strip()
        if not trimmed:
            return None

        lower_raw = trimmed.lower()
        looks_like_url = any(marker in lower_raw for marker in cls._URL_MARKERS)

        normalized = cls.normalize(trimmed)
        if not normalized:
            return None

        stripped = cls._strip_leading_fillers(normalized)

        if stripped in cls._EXACT_ACTION_MAP:
            return FlockVoiceCommand.workspace_action(cls._EXACT_ACTION_MAP[stripped])

        if stripped in cls._TWO_STEP_PANE_TRIGGERS:
            return FlockVoiceCommand.prompt_for_pane_selection()

        for prefix in cls._EXPLICIT_SWITCH_PREFIXES:
            if stripped.startswith(prefix):
                query = cls.clean_pane_query(stripped[len(prefix) :])
                if query:
                    return FlockVoiceCommand.switch_to_pane(query, explicit_pane_keyword=True)

        for suffix in (" pane", " tab", " workspace", " space"):
            if stripped.endswith(suffix):
                body = stripped[: -len(suffix)]
                for prefix in (
                    "go to ",
                    "switch to ",
                    "jump to ",
                    "focus ",
                    "focus on ",
                    "open ",
                    "show ",
                ):
                    if body.startswith(prefix):
                        body = body[len(prefix) :]
                        break
                query = cls.clean_pane_query(body)
                if query and query not in {"a different", "different", "another", "other", "new"}:
                    return FlockVoiceCommand.switch_to_pane(query, explicit_pane_keyword=True)

        if not looks_like_url:
            for prefix in cls._GENERAL_SWITCH_PREFIXES:
                if stripped.startswith(prefix):
                    query = cls.clean_pane_query(stripped[len(prefix) :])
                    if query and len(query.split()) <= 4:
                        return FlockVoiceCommand.switch_to_pane(query, explicit_pane_keyword=False)

        return None

    @classmethod
    def clean_pane_query(cls, raw: str) -> str:
        stop_words = {
            "the",
            "a",
            "an",
            "my",
            "pane",
            "tab",
            "space",
            "workspace",
            "called",
            "named",
        }
        tokens = [t for t in cls.normalize(raw).split() if t not in stop_words]
        return " ".join(tokens)

    @staticmethod
    def normalize(text: str) -> str:
        tokens = [t for t in re.split(r"[^a-z0-9]+", text.lower()) if t]
        return " ".join(tokens)

    @staticmethod
    def _strip_leading_fillers(normalized: str) -> str:
        current = normalized
        prefixes = ("hey flock ", "flock ", "please ", "can you ", "could you ")
        changed = True
        while changed:
            changed = False
            for prefix in prefixes:
                if current.startswith(prefix):
                    current = current[len(prefix) :]
                    changed = True
        return current


class ControlPaneMatcher:
    @classmethod
    def best_match(
        cls,
        raw_query: str,
        panes: list[ControlPaneTarget],
        minimum_score: int = 55,
    ) -> ControlPaneTarget | None:
        query = FlockVoiceCommandParser.clean_pane_query(raw_query)
        if not query or not panes:
            return None

        query_tokens = query.split()
        best_pane: ControlPaneTarget | None = None
        best_score = 0

        for pane in panes:
            score = cls._match_score(query, query_tokens, pane)
            if score > best_score:
                best_score = score
                best_pane = pane

        if best_score < minimum_score:
            return None
        return best_pane

    @classmethod
    def _match_score(
        cls,
        query: str,
        query_tokens: list[str],
        pane: ControlPaneTarget,
    ) -> int:
        title = FlockVoiceCommandParser.normalize(pane.display_name)
        subtitle = FlockVoiceCommandParser.normalize(pane.subtitle)
        agent = FlockVoiceCommandParser.normalize(pane.agent_kind)
        combined = " ".join(p for p in (title, subtitle, agent) if p)

        title_tokens = title.split()
        subtitle_tokens = subtitle.split()
        combined_tokens = combined.split()

        if title == query:
            return 100
        if title.startswith(query):
            return 92
        if query in title_tokens:
            return 90
        if query_tokens and all(
            any(tt == qt or tt.startswith(qt) for tt in title_tokens) for qt in query_tokens
        ):
            return 84
        if subtitle == query or query in subtitle_tokens:
            return 74
        if query_tokens and all(
            any(ct == qt or ct.startswith(qt) for ct in combined_tokens) for qt in query_tokens
        ):
            return 70
        if len(query) >= 3 and query in title:
            return 66

        if len(query_tokens) == 1 and len(query) >= 5:
            max_dist = 2 if len(query) >= 8 else 1
            for token in title_tokens:
                if abs(len(token) - len(query)) <= max_dist:
                    if cls._levenshtein(query, token) <= max_dist:
                        return 60
            for token in subtitle_tokens:
                if abs(len(token) - len(query)) <= max_dist:
                    if cls._levenshtein(query, token) <= max_dist:
                        return 56

        return 0

    @staticmethod
    def _levenshtein(a: str, b: str) -> int:
        if not a:
            return len(b)
        if not b:
            return len(a)
        prev = list(range(len(b) + 1))
        curr = [0] * (len(b) + 1)
        for i, ca in enumerate(a, start=1):
            curr[0] = i
            for j, cb in enumerate(b, start=1):
                cost = 0 if ca == cb else 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            prev, curr = curr, prev
        return prev[len(b)]
