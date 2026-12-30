from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import Enum
import re
import uuid


class AppMode(str, Enum):
    DICTATION = "dictation"
    CONTROL = "control"


class PasteShortcut(str, Enum):
    SHIFT_INSERT = "shift+insert"
    CTRL_SHIFT_V = "ctrl+shift+v"
    CTRL_V = "ctrl+v"

    @property
    def display_name(self) -> str:
        if self is PasteShortcut.SHIFT_INSERT:
            return "Shift+Insert (Universal)"
        if self is PasteShortcut.CTRL_SHIFT_V:
            return "Ctrl+Shift+V (Terminals / Plain)"
        return "Ctrl+V (Standard GUI)"


class WhisperModelOption(str, Enum):
    LARGE_V3_TURBO_Q5 = "large-v3-turbo-q5_0"
    LARGE_V3_TURBO_Q8 = "large-v3-turbo-q8_0"
    SMALL_EN_Q5 = "small.en-q5_1"
    BASE_EN = "base.en"
    TINY_EN = "tiny.en"

    @property
    def display_name(self) -> str:
        names = {
            WhisperModelOption.SMALL_EN_Q5: "Small (English · Default)",
            WhisperModelOption.BASE_EN: "Base (English · Fast)",
            WhisperModelOption.TINY_EN: "Tiny (English · Fastest)",
            WhisperModelOption.LARGE_V3_TURBO_Q5: "Large v3 Turbo (Q5 · High Accuracy)",
            WhisperModelOption.LARGE_V3_TURBO_Q8: "Large v3 Turbo (Q8 · Max Accuracy)",
        }
        return names[self]

    @property
    def subtitle(self) -> str:
        subtitles = {
            WhisperModelOption.SMALL_EN_Q5: "Fast, accurate English dictation on CPU (~190 MB)",
            WhisperModelOption.BASE_EN: "Sub-second English commands (~148 MB)",
            WhisperModelOption.TINY_EN: "Instant English commands (~78 MB)",
            WhisperModelOption.LARGE_V3_TURBO_Q5: "Multilingual high accuracy, slower on CPU (~574 MB)",
            WhisperModelOption.LARGE_V3_TURBO_Q8: "Multilingual max accuracy, slower on CPU (~874 MB)",
        }
        return subtitles[self]

    @property
    def ggml_filename(self) -> str:
        return f"ggml-{self.value}.bin"

    @property
    def download_url(self) -> str:
        return f"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/{self.ggml_filename}"

    @property
    def is_english_only(self) -> bool:
        return ".en" in self.value

    @classmethod
    def default_option(cls) -> WhisperModelOption:
        return cls.SMALL_EN_Q5

    @classmethod
    def default_control_option(cls) -> WhisperModelOption:
        return cls.BASE_EN

    @classmethod
    def fast_control_options(cls) -> list[WhisperModelOption]:
        return [
            cls.TINY_EN,
            cls.BASE_EN,
            cls.SMALL_EN_Q5,
            cls.LARGE_V3_TURBO_Q5,
            cls.LARGE_V3_TURBO_Q8,
        ]

    @classmethod
    def from_raw(cls, raw: str | None, default: WhisperModelOption) -> WhisperModelOption:
        if not raw:
            return default
        try:
            return cls(raw)
        except ValueError:
            return default


class OverlayPhaseKind(str, Enum):
    HIDDEN = "hidden"
    RECORDING = "recording"
    DOWNLOADING_MODEL = "downloading_model"
    TRANSCRIBING = "transcribing"
    COPIED = "copied"
    ERROR = "error"


@dataclass(frozen=True)
class OverlayPhase:
    kind: OverlayPhaseKind
    started_at: datetime | None = None
    progress: float = 0.0
    status_text: str = ""
    preview: str = ""
    did_auto_paste: bool = False
    needs_paste_permission: bool = False
    message: str = ""
    show_audio_help: bool = False

    @classmethod
    def hidden(cls) -> OverlayPhase:
        return cls(kind=OverlayPhaseKind.HIDDEN)

    @classmethod
    def recording(cls, started_at: datetime | None = None) -> OverlayPhase:
        return cls(
            kind=OverlayPhaseKind.RECORDING,
            started_at=started_at or datetime.now(timezone.utc),
        )

    @classmethod
    def downloading_model(cls, progress: float, status_text: str) -> OverlayPhase:
        return cls(
            kind=OverlayPhaseKind.DOWNLOADING_MODEL,
            progress=progress,
            status_text=status_text,
        )

    @classmethod
    def transcribing(cls, progress: float, status_text: str) -> OverlayPhase:
        return cls(
            kind=OverlayPhaseKind.TRANSCRIBING,
            progress=progress,
            status_text=status_text,
        )

    @classmethod
    def copied(
        cls,
        preview: str,
        did_auto_paste: bool = False,
        needs_paste_permission: bool = False,
    ) -> OverlayPhase:
        return cls(
            kind=OverlayPhaseKind.COPIED,
            preview=preview,
            did_auto_paste=did_auto_paste,
            needs_paste_permission=needs_paste_permission,
        )

    @classmethod
    def error(cls, message: str, show_audio_help: bool = False) -> OverlayPhase:
        return cls(
            kind=OverlayPhaseKind.ERROR,
            message=message,
            show_audio_help=show_audio_help,
        )

    @property
    def is_visible(self) -> bool:
        return self.kind is not OverlayPhaseKind.HIDDEN

    @property
    def is_recording(self) -> bool:
        return self.kind is OverlayPhaseKind.RECORDING

    @property
    def is_processing(self) -> bool:
        return self.kind in (OverlayPhaseKind.DOWNLOADING_MODEL, OverlayPhaseKind.TRANSCRIBING)


class ModelStatusKind(str, Enum):
    IDLE = "idle"
    DOWNLOADING = "downloading"
    LOADING = "loading"
    READY = "ready"
    FAILED = "failed"


@dataclass(frozen=True)
class ModelEngineStatus:
    kind: ModelStatusKind
    variant: str = ""
    progress: float = 0.0
    error_message: str = ""

    @classmethod
    def idle(cls) -> ModelEngineStatus:
        return cls(kind=ModelStatusKind.IDLE)

    @classmethod
    def downloading(cls, variant: str, progress: float) -> ModelEngineStatus:
        return cls(kind=ModelStatusKind.DOWNLOADING, variant=variant, progress=progress)

    @classmethod
    def loading(cls, variant: str) -> ModelEngineStatus:
        return cls(kind=ModelStatusKind.LOADING, variant=variant)

    @classmethod
    def ready(cls, variant: str) -> ModelEngineStatus:
        return cls(kind=ModelStatusKind.READY, variant=variant)

    @classmethod
    def failed(cls, message: str) -> ModelEngineStatus:
        return cls(kind=ModelStatusKind.FAILED, error_message=message)

    @property
    def short_label(self) -> str:
        if self.kind is ModelStatusKind.IDLE:
            return "Not loaded"
        if self.kind is ModelStatusKind.DOWNLOADING:
            pct = int(round(max(0.0, min(1.0, self.progress)) * 100))
            return f"Downloading {pct}%"
        if self.kind is ModelStatusKind.LOADING:
            return "Loading model…"
        if self.kind is ModelStatusKind.READY:
            try:
                opt = WhisperModelOption(self.variant)
                return f"{opt.display_name} ready"
            except ValueError:
                return "Ready"
        return "Model error"


@dataclass(frozen=True)
class TranscriptItem:
    text: str
    duration_seconds: float
    model_variant: str
    id: str = field(default_factory=lambda: str(uuid.uuid4()))
    created_at: datetime = field(default_factory=lambda: datetime.now(timezone.utc))

    def to_dict(self) -> dict[str, object]:
        return {
            "id": self.id,
            "text": self.text,
            "createdAt": self.created_at.astimezone(timezone.utc).isoformat().replace("+00:00", "Z"),
            "durationSeconds": self.duration_seconds,
            "modelVariant": self.model_variant,
        }

    @classmethod
    def from_dict(cls, raw: dict[str, object]) -> TranscriptItem:
        created_str = str(raw.get("createdAt", ""))
        if created_str.endswith("Z"):
            created_str = created_str[:-1] + "+00:00"
        try:
            created_at = datetime.fromisoformat(created_str)
            if created_at.tzinfo is None:
                created_at = created_at.replace(tzinfo=timezone.utc)
        except ValueError:
            created_at = datetime.now(timezone.utc)

        return cls(
            id=str(raw.get("id") or uuid.uuid4()),
            text=str(raw.get("text") or ""),
            created_at=created_at,
            duration_seconds=float(raw.get("durationSeconds") or 0.0),
            model_variant=str(raw.get("modelVariant") or ""),
        )


class ControlPaneSource(str, Enum):
    FLOCK_LOCAL = "flock-local"
    FLOCK_REMOTE = "flock-remote"
    DIRECT_HERDR = "direct-herdr"

    @property
    def badge_label(self) -> str:
        if self is ControlPaneSource.FLOCK_LOCAL:
            return "Flock Local"
        if self is ControlPaneSource.FLOCK_REMOTE:
            return "Flock Remote"
        return "Local Herdr"


class ControlPaneStatus(str, Enum):
    IDLE = "idle"
    WORKING = "working"
    BLOCKED = "blocked"
    DONE = "done"
    UNKNOWN = "unknown"

    @classmethod
    def from_raw(cls, raw_status: str | None) -> ControlPaneStatus:
        normalized = (raw_status or "unknown").strip().lower()
        try:
            return cls(normalized)
        except ValueError:
            return cls.UNKNOWN

    @property
    def is_working(self) -> bool:
        return self is ControlPaneStatus.WORKING

    @property
    def is_settled(self) -> bool:
        return self in (
            ControlPaneStatus.IDLE,
            ControlPaneStatus.DONE,
            ControlPaneStatus.BLOCKED,
        )


@dataclass(frozen=True)
class ControlPaneTarget:
    id: str
    backend_pane_id: str
    source: ControlPaneSource
    title: str
    subtitle: str
    agent_kind: str
    status: ControlPaneStatus
    is_focused: bool
    is_local: bool
    cwd: str | None = None
    output_fingerprint: str | None = None
    last_line: str | None = None
    socket_path: str | None = None

    @property
    def is_agent(self) -> bool:
        k = self.agent_kind.lower().strip()
        return bool(k) and k != "shell"

    @property
    def display_name(self) -> str:
        trimmed = self.title.strip()
        return trimmed if trimmed else self.backend_pane_id


class ControlPhaseKind(str, Enum):
    PAIRING = "pairing"
    LISTENING = "listening"
    AWAITING_PANE_SELECTION = "awaiting_pane_selection"
    ACTION_FEEDBACK = "action_feedback"
    MUTED = "muted"
    TRANSCRIBING = "transcribing"
    SENDING = "sending"
    WAITING_FOR_PANE = "waiting_for_pane"
    CANCELLED = "cancelled"
    NO_PANE_AVAILABLE = "no_pane_available"
    ERROR = "error"


@dataclass(frozen=True)
class ControlPhase:
    kind: ControlPhaseKind
    is_speaking: bool = False
    queued_count: int = 0
    last_transcript: str | None = None
    message: str = ""
    prompt: str = ""
    pane_status: ControlPaneStatus = ControlPaneStatus.IDLE

    @classmethod
    def pairing(cls) -> ControlPhase:
        return cls(kind=ControlPhaseKind.PAIRING)

    @classmethod
    def listening(
        cls,
        is_speaking: bool,
        queued_count: int,
        last_transcript: str | None,
    ) -> ControlPhase:
        return cls(
            kind=ControlPhaseKind.LISTENING,
            is_speaking=is_speaking,
            queued_count=queued_count,
            last_transcript=last_transcript,
        )

    @classmethod
    def awaiting_pane_selection(cls, is_speaking: bool) -> ControlPhase:
        return cls(kind=ControlPhaseKind.AWAITING_PANE_SELECTION, is_speaking=is_speaking)

    @classmethod
    def action_feedback(cls, message: str) -> ControlPhase:
        return cls(kind=ControlPhaseKind.ACTION_FEEDBACK, message=message)

    @classmethod
    def muted(cls, last_transcript: str | None) -> ControlPhase:
        return cls(kind=ControlPhaseKind.MUTED, last_transcript=last_transcript)

    @classmethod
    def transcribing(cls, queued_count: int) -> ControlPhase:
        return cls(kind=ControlPhaseKind.TRANSCRIBING, queued_count=queued_count)

    @classmethod
    def sending(cls, prompt: str, queued_count: int) -> ControlPhase:
        return cls(kind=ControlPhaseKind.SENDING, prompt=prompt, queued_count=queued_count)

    @classmethod
    def waiting_for_pane(
        cls,
        prompt: str,
        pane_status: ControlPaneStatus,
        is_speaking: bool,
        queued_count: int,
    ) -> ControlPhase:
        return cls(
            kind=ControlPhaseKind.WAITING_FOR_PANE,
            prompt=prompt,
            pane_status=pane_status,
            is_speaking=is_speaking,
            queued_count=queued_count,
        )

    @classmethod
    def cancelled(cls) -> ControlPhase:
        return cls(kind=ControlPhaseKind.CANCELLED)

    @classmethod
    def no_pane_available(cls, message: str) -> ControlPhase:
        return cls(kind=ControlPhaseKind.NO_PANE_AVAILABLE, message=message)

    @classmethod
    def error(cls, message: str) -> ControlPhase:
        return cls(kind=ControlPhaseKind.ERROR, message=message)

    @property
    def is_listening(self) -> bool:
        return self.kind is ControlPhaseKind.LISTENING

    @property
    def is_awaiting_pane_selection(self) -> bool:
        return self.kind is ControlPhaseKind.AWAITING_PANE_SELECTION

    @property
    def is_waiting_for_pane(self) -> bool:
        return self.kind is ControlPhaseKind.WAITING_FOR_PANE

    @property
    def is_muted(self) -> bool:
        return self.kind is ControlPhaseKind.MUTED


class ControlPaneAutoPairer:
    """Auto-pair selection rule matching macOS Flockerwhisper."""

    @staticmethod
    def select_pane(
        panes: list[ControlPaneTarget],
        last_paired_id: str | None,
        focused_id: str | None,
    ) -> ControlPaneTarget | None:
        if not panes:
            return None

        if last_paired_id:
            for pane in panes:
                if pane.id == last_paired_id:
                    return pane

        if focused_id:
            for pane in panes:
                if pane.id == focused_id:
                    return pane

        for pane in panes:
            if pane.is_focused:
                return pane

        for pane in panes:
            if pane.is_local and pane.is_agent:
                return pane

        for pane in panes:
            if pane.is_agent:
                return pane

        return panes[0]


class ControlCancelPhraseDetector:
    CANCEL_PHRASES: frozenset[str] = frozenset(
        {
            "stop",
            "cancel",
            "abort",
            "halt",
            "never mind",
            "nevermind",
            "stop that",
            "cancel that",
            "abort that",
            "never mind that",
            "stop it",
            "stop please",
            "cancel please",
            "cancel action",
            "stop action",
            "cancel the action",
            "stop the action",
            "cancel current action",
            "stop current action",
        }
    )

    @classmethod
    def is_pure_cancel_command(cls, text: str) -> bool:
        tokens = [t for t in re.split(r"[^a-z0-9]+", text.lower()) if t]
        normalized = " ".join(tokens)
        if not normalized:
            return True
        return normalized in cls.CANCEL_PHRASES


class ControlPromptFormatter:
    LINUX_CONTROL_CONTEXT_PREAMBLE = (
        "[Voice Control Mode: You are paired with a continuous hands-free voice controller "
        "driving Chris's Linux workstation. Execute requested actions directly and concisely "
        "without exploratory loops or unnecessary follow-ups. Keep replies to one brief "
        "confirmation line so the turn finishes immediately; for irreversible external sends "
        "(messages/emails) or destructive actions, draft or open first and confirm briefly "
        "unless explicitly told to send now. Inputs come from fast local speech-to-text, so "
        "infer obvious intent cleanly from minor homophones.]"
    )

    @classmethod
    def format_prompt(
        cls,
        spoken_command: str,
        target: ControlPaneTarget,
        needs_context_preamble: bool,
    ) -> str:
        trimmed = spoken_command.strip()
        if not needs_context_preamble or not target.is_agent or not trimmed:
            return trimmed
        return f"{cls.LINUX_CONTROL_CONTEXT_PREAMBLE}\n\n{trimmed}"
