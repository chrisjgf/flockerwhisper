from __future__ import annotations

import json
import os
from pathlib import Path

from .models import PasteShortcut, WhisperModelOption


class AppSettings:
    """User preferences stored under ~/.config/flockerwhisper/settings.json."""

    def __init__(self, path: Path | None = None) -> None:
        self.path = path or self.default_path()
        self.selected_model: WhisperModelOption = WhisperModelOption.default_option()
        self.selected_control_model: WhisperModelOption = WhisperModelOption.default_control_option()
        self.auto_paste_enabled: bool = True
        self.paste_shortcut: PasteShortcut = PasteShortcut.SHIFT_INSERT
        self.control_last_paired_pane_id: str | None = None
        self.portal_restore_token: str | None = None
        self.is_compact_hud: bool = False
        self._load()

    @staticmethod
    def default_path() -> Path:
        xdg_config = os.environ.get("XDG_CONFIG_HOME")
        base = Path(xdg_config) if xdg_config else (Path.home() / ".config")
        return base / "flockerwhisper" / "settings.json"

    def _load(self) -> None:
        if not self.path.exists():
            return
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                return
            self.selected_model = WhisperModelOption.from_raw(
                data.get("selectedModel"), WhisperModelOption.default_option()
            )
            self.selected_control_model = WhisperModelOption.from_raw(
                data.get("selectedControlModel"), WhisperModelOption.default_control_option()
            )
            if "autoPasteEnabled" in data:
                self.auto_paste_enabled = bool(data["autoPasteEnabled"])
            raw_shortcut = data.get("pasteShortcut")
            if isinstance(raw_shortcut, str):
                try:
                    self.paste_shortcut = PasteShortcut(raw_shortcut)
                except ValueError:
                    pass
            if isinstance(data.get("controlLastPairedPaneId"), str):
                self.control_last_paired_pane_id = data["controlLastPairedPaneId"]
            if isinstance(data.get("portalRestoreToken"), str) and data["portalRestoreToken"]:
                self.portal_restore_token = data["portalRestoreToken"]
            if "isCompactHud" in data:
                self.is_compact_hud = bool(data["isCompactHud"])
        except Exception:
            pass

    def save(self) -> None:
        try:
            self.path.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "selectedModel": self.selected_model.value,
                "selectedControlModel": self.selected_control_model.value,
                "autoPasteEnabled": self.auto_paste_enabled,
                "pasteShortcut": self.paste_shortcut.value,
                "controlLastPairedPaneId": self.control_last_paired_pane_id,
                "portalRestoreToken": self.portal_restore_token,
                "isCompactHud": self.is_compact_hud,
            }
            tmp = self.path.with_suffix(".json.tmp")
            tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
            os.replace(tmp, self.path)
        except Exception:
            pass
