from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
import math
from typing import Sequence


@dataclass
class VADConfiguration:
    sample_rate: float = 16_000.0
    calibration_seconds: float = 0.12
    pre_roll_seconds: float = 0.30
    onset_hold_seconds: float = 0.06
    onset_grace_seconds: float = 0.08
    end_of_speech_silence_seconds: float = 0.40
    min_utterance_seconds: float = 0.15
    max_utterance_seconds: float = 30.0
    min_speech_rms: float = 0.0045
    noise_floor_multiplier: float = 1.85
    release_threshold_ratio: float = 0.68


class VADEventKind(str, Enum):
    SPEECH_STARTED = "speech_started"
    UTTERANCE_COMPLETED = "utterance_completed"
    SPEECH_DISCARDED = "speech_discarded"


@dataclass(frozen=True)
class VADEvent:
    kind: VADEventKind
    samples: list[float] | None = None
    duration_seconds: float = 0.0

    @classmethod
    def speech_started(cls) -> VADEvent:
        return cls(kind=VADEventKind.SPEECH_STARTED)

    @classmethod
    def utterance_completed(cls, samples: list[float], duration_seconds: float) -> VADEvent:
        return cls(
            kind=VADEventKind.UTTERANCE_COMPLETED,
            samples=samples,
            duration_seconds=duration_seconds,
        )

    @classmethod
    def speech_discarded(cls) -> VADEvent:
        return cls(kind=VADEventKind.SPEECH_DISCARDED)


class VoiceActivityDetector:
    """Deterministic energy-based VAD tuned for laptop microphones."""

    def __init__(self, config: VADConfiguration | None = None) -> None:
        self.config = config or VADConfiguration()
        self.noise_floor_rms: float = 0.0025
        self._calibrated_duration: float = 0.0
        self._calibration_rms_sum: float = 0.0
        self._calibration_frame_count: int = 0

        self._pre_roll_buffer: list[float] = []
        self._pending_onset_samples: list[float] = []
        self._pending_onset_speech_duration: float = 0.0
        self._pending_onset_gap_duration: float = 0.0

        self._active_speech_samples: list[float] = []
        self._active_speech_duration: float = 0.0
        self._trailing_silence_duration: float = 0.0
        self._active_window_min_rms: float = float("inf")

        self.is_speaking: bool = False

    def reset(self, recalibrate: bool = False) -> None:
        self._pre_roll_buffer.clear()
        self._pending_onset_samples.clear()
        self._pending_onset_speech_duration = 0.0
        self._pending_onset_gap_duration = 0.0
        self._active_speech_samples.clear()
        self._active_speech_duration = 0.0
        self._trailing_silence_duration = 0.0
        self._active_window_min_rms = float("inf")
        self.is_speaking = False
        if recalibrate:
            self._calibrated_duration = 0.0
            self._calibration_rms_sum = 0.0
            self._calibration_frame_count = 0
            self.noise_floor_rms = 0.0025

    def process(self, samples: Sequence[float]) -> list[VADEvent]:
        if len(samples) == 0:
            return []

        sample_list = samples.tolist() if hasattr(samples, "tolist") else list(samples)
        frame_duration = len(sample_list) / self.config.sample_rate
        rms = self.rms(samples)

        if not self.is_speaking and self._calibrated_duration < self.config.calibration_seconds:
            self._calibrated_duration += frame_duration
            self._calibration_rms_sum += rms
            self._calibration_frame_count += 1
            mean_rms = self._calibration_rms_sum / max(1, self._calibration_frame_count)
            self.noise_floor_rms = min(max(mean_rms, 0.0008), 0.015)
            self._append_pre_roll(sample_list)
            return []

        onset_threshold = max(
            self.config.min_speech_rms,
            self.noise_floor_rms * self.config.noise_floor_multiplier,
        )
        release_threshold = max(
            self.config.min_speech_rms * self.config.release_threshold_ratio,
            self.noise_floor_rms
            * max(1.35, self.config.noise_floor_multiplier * self.config.release_threshold_ratio),
        )

        events: list[VADEvent] = []

        if not self.is_speaking:
            if rms >= onset_threshold:
                self._pending_onset_samples.extend(sample_list)
                self._pending_onset_speech_duration += frame_duration
                self._pending_onset_gap_duration = 0.0

                if self._pending_onset_speech_duration >= self.config.onset_hold_seconds:
                    self.is_speaking = True
                    self._active_speech_samples = []
                    self._active_speech_samples.extend(self._pre_roll_buffer)
                    self._active_speech_samples.extend(self._pending_onset_samples)
                    self._active_speech_duration = self._pending_onset_speech_duration
                    self._trailing_silence_duration = 0.0
                    self._active_window_min_rms = rms
                    self._pending_onset_samples.clear()
                    self._pending_onset_speech_duration = 0.0
                    self._pending_onset_gap_duration = 0.0
                    self._pre_roll_buffer.clear()
                    events.append(VADEvent.speech_started())
            elif self._pending_onset_speech_duration > 0.0:
                self._pending_onset_samples.extend(sample_list)
                self._pending_onset_gap_duration += frame_duration
                if self._pending_onset_gap_duration > self.config.onset_grace_seconds:
                    self._append_pre_roll(self._pending_onset_samples)
                    self._pending_onset_samples.clear()
                    self._pending_onset_speech_duration = 0.0
                    self._pending_onset_gap_duration = 0.0
                    self._update_noise_floor(rms)
            else:
                self._append_pre_roll(sample_list)
                self._update_noise_floor(rms)
            return events

        # Currently speaking
        self._active_speech_samples.extend(sample_list)
        self._active_window_min_rms = min(self._active_window_min_rms, rms)

        if rms >= release_threshold:
            self._active_speech_duration += frame_duration
            self._trailing_silence_duration = 0.0
            if (
                self._active_speech_duration > 3.0
                and self._active_window_min_rms > self.noise_floor_rms * 1.15
            ):
                lifted = min(self._active_window_min_rms * 0.98, 0.020)
                self.noise_floor_rms = self.noise_floor_rms * 0.96 + lifted * 0.04
        else:
            self._trailing_silence_duration += frame_duration

        total_buffered_seconds = len(self._active_speech_samples) / self.config.sample_rate
        if (
            self._trailing_silence_duration >= self.config.end_of_speech_silence_seconds
            or total_buffered_seconds >= self.config.max_utterance_seconds
        ):
            event = self._finish_utterance()
            if event is not None:
                events.append(event)

        return events

    def flush(self) -> VADEvent | None:
        if not self.is_speaking:
            return None
        return self._finish_utterance()

    def _finish_utterance(self) -> VADEvent | None:
        speech_duration = self._active_speech_duration
        actual_trailing_silence = self._trailing_silence_duration
        captured = list(self._active_speech_samples)

        self._active_speech_samples.clear()
        self._active_speech_duration = 0.0
        self._trailing_silence_duration = 0.0
        self._active_window_min_rms = float("inf")
        self.is_speaking = False

        if speech_duration < self.config.min_utterance_seconds or len(captured) <= 1600:
            return VADEvent.speech_discarded()

        keep_tail_padding = 0.12
        trim_seconds = max(0.0, actual_trailing_silence - keep_tail_padding)
        trim_samples = int(trim_seconds * self.config.sample_rate)
        if trim_samples > 0 and len(captured) > trim_samples + 1600:
            final_samples = captured[:-trim_samples]
        else:
            final_samples = captured

        final_duration = len(final_samples) / self.config.sample_rate
        return VADEvent.utterance_completed(final_samples, final_duration)

    def _append_pre_roll(self, samples: list[float]) -> None:
        max_samples = max(1, int(self.config.pre_roll_seconds * self.config.sample_rate))
        self._pre_roll_buffer.extend(samples)
        if len(self._pre_roll_buffer) > max_samples:
            del self._pre_roll_buffer[: len(self._pre_roll_buffer) - max_samples]

    def _update_noise_floor(self, rms: float) -> None:
        clamped = min(max(rms, 0.0008), 0.015)
        self.noise_floor_rms = self.noise_floor_rms * 0.92 + clamped * 0.08

    @staticmethod
    def rms(samples: Sequence[float]) -> float:
        n = len(samples)
        if n == 0:
            return 0.0
        if hasattr(samples, "dtype"):
            return float(math.sqrt(float((samples * samples).mean())))
        sum_sq = 0.0
        for s in samples:
            sum_sq += s * s
        return math.sqrt(sum_sq / n)
