from __future__ import annotations

import re


class TranscriptTextCleaner:
    _NOISE_PATTERNS: tuple[re.Pattern[str], ...] = tuple(
        re.compile(pattern, re.IGNORECASE)
        for pattern in (
            r"\[BLANK_AUDIO\]",
            r"\(blank audio\)",
            r"\[SILENCE\]",
            r"\(silence\)",
            r"\[INAUDIBLE\]",
            r"\(inaudible\)",
            r"\[MUSIC\]",
            r"\(music\)",
            r"<\|[^|>]+\|>",
        )
    )

    @classmethod
    def clean(cls, raw: str) -> str:
        result = raw
        for pattern in cls._NOISE_PATTERNS:
            result = pattern.sub(" ", result)
        return " ".join(result.split()).strip()
