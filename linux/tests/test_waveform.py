import math
import unittest

from flockerwhisper.core.audio import DCBlocker
from flockerwhisper.core.waveform import WaveformMeter


class WaveformMeterTests(unittest.TestCase):
    def test_silence_produces_zero_level(self) -> None:
        self.assertEqual(WaveformMeter.normalized_level([0.0] * 512), 0.0)
        self.assertEqual(WaveformMeter.normalized_level([]), 0.0)

    def test_loud_signal_produces_high_level(self) -> None:
        sine = [0.5 * math.sin(i * 0.1) for i in range(512)]
        lvl = WaveformMeter.normalized_level(sine)
        self.assertGreater(lvl, 0.85)
        self.assertLessEqual(lvl, 1.0)

    def test_rolling_buffer_shifts_left(self) -> None:
        meter = WaveformMeter(bar_count=8)
        self.assertEqual(len(meter.current_levels), 8)
        levels = meter.push(0.75)
        self.assertEqual(levels[-1], 0.75)
        self.assertEqual(levels[0], 0.0)
        meter.reset()
        self.assertEqual(meter.current_levels, [0.0] * 8)

    def test_dc_blocker_removes_hardware_bias_and_preserves_speech(self) -> None:
        blocker = DCBlocker()
        # Constant -0.27 DC bias (ThinkPad ALC257 digital mic quirk) -> 0.0 output
        dc_only = [-0.27] * 560
        cleaned = blocker.process(dc_only)
        self.assertAlmostEqual(WaveformMeter.normalized_level(cleaned), 0.0, places=5)

        # Speech sine (300 Hz at 16 kHz) riding on -0.27 DC bias passes cleanly
        speech = [-0.27 + 0.15 * math.sin(2.0 * math.pi * 300.0 * i / 16000.0) for i in range(560)]
        out = blocker.process(speech)
        self.assertGreater(WaveformMeter.normalized_level(out), 0.55)
        self.assertTrue(all(math.isfinite(x) and -1.0 <= x <= 1.0 for x in out))

        # Non-finite values are sanitized
        sanitized = blocker.process([float("nan"), float("inf"), -0.27])
        self.assertTrue(all(math.isfinite(x) for x in sanitized))


if __name__ == "__main__":
    unittest.main()
