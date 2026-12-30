from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Callable

from .cleaner import TranscriptTextCleaner
from .models import TranscriptItem


class TranscriptStore:
    """Persistent local transcript history stored as JSON under XDG_DATA_HOME."""

    def __init__(
        self,
        storage_path: Path | None = None,
        max_items: int = 200,
        on_change: Callable[[], None] | None = None,
    ) -> None:
        self.storage_path = storage_path or self.default_storage_path()
        self.max_items = max(1, max_items)
        self._on_change = on_change
        self.items: list[TranscriptItem] = []
        self._load()

    @staticmethod
    def default_storage_path() -> Path:
        xdg_data = os.environ.get("XDG_DATA_HOME")
        base = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
        return base / "flockerwhisper" / "history.json"

    def set_on_change(self, callback: Callable[[], None] | None) -> None:
        self._on_change = callback

    def add(
        self,
        text: str,
        duration_seconds: float,
        model_variant: str,
    ) -> TranscriptItem | None:
        cleaned = TranscriptTextCleaner.clean(text)
        if not cleaned:
            return None

        item = TranscriptItem(
            text=cleaned,
            duration_seconds=max(0.0, float(duration_seconds)),
            model_variant=model_variant,
        )
        self.items.insert(0, item)
        if len(self.items) > self.max_items:
            self.items = self.items[: self.max_items]
        self._save()
        if self._on_change:
            self._on_change()
        return item

    def delete(self, item_id: str) -> None:
        before = len(self.items)
        self.items = [it for it in self.items if it.id != item_id]
        if len(self.items) != before:
            self._save()
            if self._on_change:
                self._on_change()

    def clear_all(self) -> None:
        if not self.items:
            return
        self.items.clear()
        self._save()
        if self._on_change:
            self._on_change()

    def filtered(self, query: str) -> list[TranscriptItem]:
        trimmed = query.strip().lower()
        if not trimmed:
            return list(self.items)
        return [it for it in self.items if trimmed in it.text.lower()]

    def _load(self) -> None:
        if not self.storage_path.exists():
            self.items = []
            return
        try:
            raw = json.loads(self.storage_path.read_text(encoding="utf-8"))
            if isinstance(raw, list):
                self.items = [TranscriptItem.from_dict(entry) for entry in raw if isinstance(entry, dict)]
            else:
                self.items = []
        except Exception:
            self.items = []

    def _save(self) -> None:
        try:
            self.storage_path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path = self.storage_path.with_suffix(".json.tmp")
            payload = [item.to_dict() for item in self.items]
            tmp_path.write_text(
                json.dumps(payload, indent=2, ensure_ascii=False) + "\n",
                encoding="utf-8",
            )
            os.replace(tmp_path, self.storage_path)
        except Exception:
            pass
