from __future__ import annotations

import logging
import math
import os
from pathlib import Path
import threading
import urllib.request
from typing import Callable, Sequence

from .cleaner import TranscriptTextCleaner
from .models import ModelEngineStatus, WhisperModelOption

logger = logging.getLogger(__name__)


class WhisperEngineError(RuntimeError):
    """Base error for local whisper.cpp inference."""


class WhisperCancelledError(WhisperEngineError):
    """Raised when transcription is cancelled mid-flight."""


class WhisperEmptyAudioError(WhisperEngineError):
    """Raised when audio is too short or silent."""


class WhisperEngine:
    """Thread-safe local Whisper engine backed by whisper.cpp (`pywhispercpp`).

    Matches macOS Flockerwhisper's WhisperEngine design:
    - Keeps up to 2 warm models in memory (LRU eviction) so switching between Dictation
      (`large-v3-turbo-q5_0`) and Control Mode (`base.en`) is instant.
    - Downloads GGML models once from Hugging Face (`ggerganov/whisper.cpp`) into
      `~/.local/share/flockerwhisper/models/` with live download progress and atomic rename.
    - Supports `low_latency` decoding for hands-free Control Mode and full accuracy for Dictation.
    - Supports live progress updates and immediate cancellation via `abort_callback`.
    """

    MAX_LOADED_PIPELINES = 2

    def __init__(self, models_dir: Path | None = None) -> None:
        self.models_dir = models_dir or self.default_models_dir()
        self._lock = threading.RLock()
        self._pipelines: dict[str, object] = {}
        self._access_order: list[str] = []
        self._prepare_locks: dict[str, threading.Lock] = {}
        self._transcribe_locks: dict[str, threading.Lock] = {}
        self._n_threads = self._choose_thread_count()

    @staticmethod
    def default_models_dir() -> Path:
        xdg_data = os.environ.get("XDG_DATA_HOME")
        base = Path(xdg_data) if xdg_data else (Path.home() / ".local" / "share")
        return base / "flockerwhisper" / "models"

    @staticmethod
    def _choose_thread_count() -> int:
        # Use physical-core heuristic (half of SMT threads on 8+ logical CPUs, capped at 8)
        logical = os.cpu_count() or 4
        if logical >= 12:
            return min(8, logical // 2)
        if logical >= 6:
            return min(6, max(4, logical // 2))
        return max(2, logical)

    def is_ready(self, variant: str) -> bool:
        with self._lock:
            return variant in self._pipelines

    def model_path(self, variant: str) -> Path:
        opt = WhisperModelOption.from_raw(variant, WhisperModelOption.default_option())
        return self.models_dir / opt.ggml_filename

    def preload(
        self,
        variant: str,
        on_status: Callable[[ModelEngineStatus], None] | None = None,
    ) -> None:
        self._ensure_pipeline(variant, on_status=on_status)

    def transcribe(
        self,
        samples: Sequence[float],
        variant: str,
        low_latency: bool = False,
        cancel_event: threading.Event | None = None,
        on_status: Callable[[ModelEngineStatus], None] | None = None,
        on_progress: Callable[[float, str], None] | None = None,
    ) -> str:
        if len(samples) <= 1600:
            raise WhisperEmptyAudioError("No speech detected.")

        if cancel_event is not None and cancel_event.is_set():
            raise WhisperCancelledError("Transcription cancelled.")

        def _report_progress(fraction: float, text: str) -> None:
            if on_progress is not None:
                on_progress(fraction, text)

        def _handle_status(status: ModelEngineStatus) -> None:
            if on_status is not None:
                on_status(status)
            if status.kind.value == "downloading":
                pct = int(round(status.progress * 100))
                _report_progress(0.05 + status.progress * 0.65, f"Downloading model ({pct}%)…")
            elif status.kind.value == "loading":
                _report_progress(0.75, "Loading local Whisper model…")
            elif status.kind.value == "ready":
                _report_progress(0.85, "Analysing audio…")

        if self.is_ready(variant):
            pipeline = self._ensure_pipeline(variant, on_status=on_status)
        else:
            _report_progress(0.05, "Preparing local model…")
            pipeline = self._ensure_pipeline(variant, on_status=_handle_status)

        if cancel_event is not None and cancel_event.is_set():
            raise WhisperCancelledError("Transcription cancelled.")

        _report_progress(0.25, "Analysing speech…")

        import numpy as np

        audio_array = np.asarray(samples, dtype=np.float32)
        audio_seconds = max(1.0, len(audio_array) / 16_000.0)
        expected_segments = max(1.0, math.ceil(audio_seconds / 6.0))
        opt = WhisperModelOption.from_raw(variant, WhisperModelOption.default_option())

        seen_segments = 0

        def _on_segment(_segment: object) -> None:
            nonlocal seen_segments
            seen_segments += 1
            frac = min(0.92, 0.30 + (seen_segments / (expected_segments + 0.5)) * 0.62)
            _report_progress(frac, "Converting speech to text…")

        def _should_abort() -> bool:
            return cancel_event is not None and cancel_event.is_set()

        decode_kwargs: dict[str, object] = {
            "n_threads": self._n_threads,
            "suppress_blank": True,
            "no_speech_thold": 0.6,
            "print_progress": False,
            "print_realtime": False,
            "print_timestamps": False,
            "print_special": False,
        }
        if opt.is_english_only:
            decode_kwargs["language"] = "en"
        else:
            decode_kwargs["language"] = ""
        if low_latency:
            decode_kwargs.update(
                {
                    "temperature": 0.0,
                    "temperature_inc": 0.0,
                    "no_timestamps": True,
                    "single_segment": True,
                    "no_context": True,
                }
            )
        else:
            decode_kwargs.update(
                {
                    "temperature": 0.0,
                    "temperature_inc": 0.0,
                    "no_timestamps": True,
                }
            )

        with self._lock:
            t_lock = self._transcribe_locks.setdefault(variant, threading.Lock())

        try:
            with t_lock:
                segments = pipeline.transcribe(  # type: ignore[attr-defined]
                    audio_array,
                    new_segment_callback=_on_segment,
                    abort_callback=_should_abort,
                    **decode_kwargs,
                )
        except Exception as exc:
            if cancel_event is not None and cancel_event.is_set():
                raise WhisperCancelledError("Transcription cancelled.") from exc
            raise WhisperEngineError(f"Transcription failed: {exc}") from exc

        if cancel_event is not None and cancel_event.is_set():
            raise WhisperCancelledError("Transcription cancelled.")

        _report_progress(0.96, "Finalising transcript…")
        joined = " ".join(getattr(seg, "text", "") for seg in segments)
        cleaned = TranscriptTextCleaner.clean(joined)
        _report_progress(1.0, "Copied to clipboard")
        return cleaned

    def _ensure_pipeline(
        self,
        variant: str,
        on_status: Callable[[ModelEngineStatus], None] | None = None,
    ) -> object:
        with self._lock:
            existing = self._pipelines.get(variant)
            if existing is not None:
                self._touch_locked(variant)
                if on_status:
                    on_status(ModelEngineStatus.ready(variant))
                return existing
            prep_lock = self._prepare_locks.setdefault(variant, threading.Lock())

        with prep_lock:
            with self._lock:
                existing = self._pipelines.get(variant)
                if existing is not None:
                    self._touch_locked(variant)
                    if on_status:
                        on_status(ModelEngineStatus.ready(variant))
                    return existing

            try:
                opt = WhisperModelOption.from_raw(variant, WhisperModelOption.default_option())
                self.models_dir.mkdir(parents=True, exist_ok=True)
                target_path = self.models_dir / opt.ggml_filename

                if not target_path.exists() or target_path.stat().st_size < 1_000_000:
                    self._download_model(opt, target_path, on_status=on_status)

                if on_status:
                    on_status(ModelEngineStatus.loading(variant))

                from pywhispercpp.model import Model

                model = Model(
                    model=str(target_path),
                    models_dir=str(self.models_dir),
                    redirect_whispercpp_logs_to=False,
                    n_threads=self._n_threads,
                )

                with self._lock:
                    self._pipelines[variant] = model
                    self._touch_locked(variant)
                    while len(self._pipelines) > self.MAX_LOADED_PIPELINES and self._access_order:
                        evict = self._access_order.pop(0)
                        if evict != variant:
                            self._pipelines.pop(evict, None)

                if on_status:
                    on_status(ModelEngineStatus.ready(variant))
                return model
            except Exception as exc:
                logger.exception("Failed to prepare Whisper model %s", variant)
                if on_status:
                    on_status(ModelEngineStatus.failed(str(exc)))
                raise WhisperEngineError(f"Failed to load local Whisper model: {exc}") from exc

    def _download_model(
        self,
        opt: WhisperModelOption,
        target_path: Path,
        on_status: Callable[[ModelEngineStatus], None] | None = None,
    ) -> None:
        tmp_path = target_path.with_suffix(".bin.part")
        if on_status:
            on_status(ModelEngineStatus.downloading(opt.value, 0.0))

        req = urllib.request.Request(
            opt.download_url,
            headers={"User-Agent": "Flockerwhisper-Linux/1.0"},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                total = int(resp.headers.get("Content-Length") or 0)
                downloaded = 0
                last_reported = -1.0
                with tmp_path.open("wb") as fh:
                    while True:
                        chunk = resp.read(256 * 1024)
                        if not chunk:
                            break
                        fh.write(chunk)
                        downloaded += len(chunk)
                        if total > 0 and on_status is not None:
                            frac = min(1.0, downloaded / total)
                            if frac - last_reported >= 0.01 or frac >= 1.0:
                                last_reported = frac
                                on_status(ModelEngineStatus.downloading(opt.value, frac))
            os.replace(tmp_path, target_path)
        except Exception:
            try:
                if tmp_path.exists():
                    tmp_path.unlink()
            except OSError:
                pass
            raise

    def _touch_locked(self, variant: str) -> None:
        if variant in self._access_order:
            self._access_order.remove(variant)
        self._access_order.append(variant)
