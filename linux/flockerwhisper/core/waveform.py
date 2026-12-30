from __future__ import annotations

import math
from typing import Sequence


class WaveformMeter:
    """Rolling normalized loudness meter matching macOS Flockerwhisper."""

    def __init__(self, bar_count: int = 64) -> None:
        self.bar_count = max(8, bar_count)
        self._levels: list[float] = [0.0] * self.bar_count

    @property
    def current_levels(self) -> list[float]:
        return list(self._levels)

    def reset(self) -> None:
        self._levels = [0.0] * self.bar_count

    def ingest(self, samples: Sequence[float]) -> list[float]:
        level = self.normalized_level(samples)
        return self.push(level)

    def push(self, level: float) -> list[float]:
        clamped = max(0.0, min(1.0, float(level)))
        if self._levels:
            self._levels.pop(0)
            self._levels.append(clamped)
        return list(self._levels)

    @staticmethod
    def normalized_level(samples: Sequence[float]) -> float:
        n = len(samples)
        if n == 0:
            return 0.0
        # Fast path when given a numpy ndarray
        if hasattr(samples, "dtype"):
            rms = float(math.sqrt(float((samples * samples).mean())))
        else:
            sum_sq = 0.0
            for s in samples:
                sum_sq += s * s
            rms = math.sqrt(sum_sq / n)

        if rms <= 0.0001:
            return 0.0

        db = 20.0 * math.log10(rms)
        min_db = -50.0
        max_db = -10.0
        linear = (db - min_db) / (max_db - min_db)
        clamped = max(0.0, min(1.0, linear))
        return clamped**1.25
