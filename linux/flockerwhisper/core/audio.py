from __future__ import annotations

import array
import logging
import math
import shutil
import subprocess
import threading
import time
from typing import Callable

from .waveform import WaveformMeter

logger = logging.getLogger(__name__)


class DCBlocker:
    """First-order high-pass DC-blocking filter (~12.7 Hz cutoff at 16 kHz).

    Removes hardware DC bias (e.g. Realtek ALC257 ThinkPad digital mics that sit around -0.27 DC)
    without affecting speech frequencies, initializes cleanly on the first sample to avoid
    turn-on clicks, and sanitizes any non-finite or clipped samples.
    """

    def __init__(self, r: float = 0.995) -> None:
        self._r = r
        self._initialized = False
        self._prev_x = 0.0
        self._prev_y = 0.0

    def reset(self) -> None:
        self._initialized = False
        self._prev_x = 0.0
        self._prev_y = 0.0

    def process(self, samples: list[float]) -> list[float]:
        if not samples:
            return []
        r = self._r
        out = [0.0] * len(samples)
        prev_x = self._prev_x
        prev_y = self._prev_y
        initialized = self._initialized

        for i, raw in enumerate(samples):
            x = raw if math.isfinite(raw) else 0.0
            if not initialized:
                prev_x = x
                prev_y = 0.0
                initialized = True
            y = x - prev_x + r * prev_y
            prev_x = x
            prev_y = y
            if y > 1.0:
                out[i] = 1.0
            elif y < -1.0:
                out[i] = -1.0
            else:
                out[i] = y

        self._prev_x = prev_x
        self._prev_y = prev_y
        self._initialized = initialized
        return out


class AudioCaptureError(RuntimeError):
    """Raised when Linux microphone capture cannot start."""


class AudioCaptureService:
    """16 kHz mono float32 microphone capture via PipeWire (`pw-record`) or PulseAudio (`parecord`)."""

    TARGET_SAMPLE_RATE: int = 16_000
    CHUNK_FRAMES: int = 560  # ~35 ms at 16 kHz for responsive VAD & low-latency stop
    WAVEFORM_STEP_SAMPLES: int = 1520  # ~95 ms per waveform bar (~10.5 Hz, matching macOS scroll speed)
    STARTUP_SETTLE_SAMPLES: int = 1440  # ~90 ms to absorb ALSA/PipeWire DMIC turn-on pop
    BYTES_PER_SAMPLE: int = 4  # IEEE 754 float32 little-endian

    def __init__(self, bar_count: int = 64) -> None:
        self._lock = threading.Lock()
        self._meter = WaveformMeter(bar_count=bar_count)
        self._dc_blocker = DCBlocker()
        self._captured_samples: list[float] = []
        self._process: subprocess.Popen[bytes] | None = None
        self._reader_thread: threading.Thread | None = None
        self._is_capturing: bool = False
        self._started_at: float | None = None

    @staticmethod
    def _build_capture_command() -> list[str]:
        if shutil.which("pw-record"):
            return [
                "pw-record",
                "--raw",
                "--format",
                "f32",
                "--rate",
                str(AudioCaptureService.TARGET_SAMPLE_RATE),
                "--channels",
                "1",
                "-",
            ]
        if shutil.which("parecord"):
            return [
                "parecord",
                "--format=float32le",
                f"--rate={AudioCaptureService.TARGET_SAMPLE_RATE}",
                "--channels=1",
                "--raw",
                "--latency-msec=35",
            ]
        if shutil.which("arecord"):
            return [
                "arecord",
                "-q",
                "-t",
                "raw",
                "-f",
                "FLOAT_LE",
                "-r",
                str(AudioCaptureService.TARGET_SAMPLE_RATE),
                "-c",
                "1",
            ]
        raise AudioCaptureError(
            "No supported audio capture binary found. Install PipeWire (`pw-record`) or PulseAudio (`parecord`)."
        )

    def start_recording(
        self,
        on_levels: Callable[[list[float]], None],
        on_error: Callable[[str], None] | None = None,
    ) -> None:
        self._stop_stream_only()
        cmd = self._build_capture_command()

        with self._lock:
            self._captured_samples = []
            self._meter.reset()
            self._dc_blocker.reset()
            self._started_at = time.monotonic()
            self._is_capturing = True
            initial_levels = self._meter.current_levels

        on_levels(initial_levels)
        self._spawn_reader(
            cmd=cmd,
            store_samples=True,
            on_levels=on_levels,
            on_frame=None,
            on_error=on_error,
        )

    def stop_recording(self) -> tuple[list[float], float]:
        self._stop_stream_only()

        with self._lock:
            samples = self._captured_samples
            if samples:
                duration = len(samples) / float(self.TARGET_SAMPLE_RATE)
            elif self._started_at is not None:
                duration = max(0.0, time.monotonic() - self._started_at)
            else:
                duration = 0.0
            self._captured_samples = []
            self._meter.reset()
            self._started_at = None
            self._is_capturing = False

        return samples, duration

    def start_continuous_capture(
        self,
        on_frame: Callable[[list[float], list[float]], None],
        on_error: Callable[[str], None] | None = None,
    ) -> None:
        self._stop_stream_only()
        cmd = self._build_capture_command()

        with self._lock:
            self._captured_samples = []
            self._meter.reset()
            self._dc_blocker.reset()
            self._started_at = time.monotonic()
            self._is_capturing = True
            initial_levels = self._meter.current_levels

        on_frame([], initial_levels)
        self._spawn_reader(
            cmd=cmd,
            store_samples=False,
            on_levels=None,
            on_frame=on_frame,
            on_error=on_error,
        )

    def stop_continuous_capture(self) -> None:
        self.cancel_recording()

    def cancel_recording(self) -> None:
        self._stop_stream_only()
        with self._lock:
            self._captured_samples = []
            self._meter.reset()
            self._started_at = None
            self._is_capturing = False

    def _spawn_reader(
        self,
        cmd: list[str],
        store_samples: bool,
        on_levels: Callable[[list[float]], None] | None,
        on_frame: Callable[[list[float], list[float]], None] | None,
        on_error: Callable[[str], None] | None,
    ) -> None:
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                bufsize=0,
            )
        except OSError as exc:
            with self._lock:
                self._is_capturing = False
            raise AudioCaptureError(f"Could not start microphone capture ({cmd[0]}): {exc}") from exc

        with self._lock:
            self._process = proc

        chunk_bytes = self.CHUNK_FRAMES * self.BYTES_PER_SAMPLE

        def _reader() -> None:
            stdout = proc.stdout
            if stdout is None:
                return
            buf = bytearray()
            wf_accum: list[float] = []
            seen_samples = 0
            try:
                while True:
                    with self._lock:
                        if not self._is_capturing or self._process is not proc:
                            break
                    raw = stdout.read(chunk_bytes)
                    if not raw:
                        break
                    buf.extend(raw)

                    while len(buf) >= chunk_bytes:
                        frame_bytes = bytes(buf[:chunk_bytes])
                        del buf[:chunk_bytes]
                        floats = array.array("f")
                        floats.frombytes(frame_bytes)
                        raw_samples = floats.tolist()

                        with self._lock:
                            if not self._is_capturing or self._process is not proc:
                                return
                            samples = self._dc_blocker.process(raw_samples)
                            seen_samples += len(samples)
                            # Ignore initial hardware turn-on pop on ThinkPad/ALSA DMICs
                            if seen_samples <= self.STARTUP_SETTLE_SAMPLES:
                                continue
                            if store_samples:
                                self._captured_samples.extend(samples)
                            wf_accum.extend(samples)
                            updated_levels: list[float] | None = None
                            if len(wf_accum) >= self.WAVEFORM_STEP_SAMPLES:
                                updated_levels = self._meter.ingest(wf_accum)
                                wf_accum.clear()
                            current_levels = updated_levels if updated_levels is not None else self._meter.current_levels

                        if on_levels is not None:
                            if updated_levels is not None:
                                on_levels(updated_levels)
                        elif on_frame is not None:
                            on_frame(samples, current_levels)
            except Exception as exc:
                logger.exception("Audio capture reader error: %s", exc)
                if on_error is not None:
                    on_error(str(exc))
            finally:
                rc = proc.poll()
                if rc is not None and rc != 0:
                    with self._lock:
                        still_capturing = self._is_capturing and self._process is proc
                    if still_capturing and on_error is not None:
                        stderr_msg = ""
                        try:
                            if proc.stderr:
                                stderr_msg = proc.stderr.read().decode("utf-8", errors="replace").strip()
                        except Exception:
                            pass
                        on_error(stderr_msg or f"Microphone capture exited with code {rc}")

        thread = threading.Thread(target=_reader, name="flockerwhisper-audio", daemon=True)
        with self._lock:
            self._reader_thread = thread
        thread.start()

    def _stop_stream_only(self) -> None:
        with self._lock:
            proc = self._process
            self._process = None
            self._is_capturing = False
            thread = self._reader_thread
            self._reader_thread = None

        if proc is not None:
            try:
                proc.terminate()
            except OSError:
                pass
            try:
                proc.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                try:
                    proc.kill()
                    proc.wait(timeout=0.3)
                except OSError:
                    pass
            try:
                if proc.stdout:
                    proc.stdout.close()
                if proc.stderr:
                    proc.stderr.close()
            except OSError:
                pass

        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=0.5)
