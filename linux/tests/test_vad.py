import unittest

from flockerwhisper.core.vad import VADConfiguration, VADEventKind, VoiceActivityDetector


class VoiceActivityDetectorTests(unittest.TestCase):
    def test_detects_speech_onset_and_completes_on_silence(self) -> None:
        cfg = VADConfiguration(
            sample_rate=16_000.0,
            calibration_seconds=0.10,
            onset_hold_seconds=0.05,
            end_of_speech_silence_seconds=0.20,
            min_utterance_seconds=0.10,
        )
        vad = VoiceActivityDetector(cfg)

        quiet = [0.001] * 800  # 50 ms
        speech = [0.08] * 800  # 50 ms

        # Calibration (2 * 50ms = 100ms)
        self.assertEqual(vad.process(quiet), [])
        self.assertEqual(vad.process(quiet), [])

        # Speech onset
        events = vad.process(speech)
        self.assertEqual([e.kind for e in events], [VADEventKind.SPEECH_STARTED])
        self.assertTrue(vad.is_speaking)

        # Continue speech for 150ms
        for _ in range(3):
            self.assertEqual(vad.process(speech), [])

        # Trailing silence (4 * 50ms = 200ms)
        completed = []
        for _ in range(4):
            completed.extend(vad.process(quiet))

        self.assertEqual([e.kind for e in completed], [VADEventKind.UTTERANCE_COMPLETED])
        self.assertFalse(vad.is_speaking)
        assert completed[0].samples is not None
        self.assertGreater(len(completed[0].samples), 1600)

    def test_discards_very_short_burst(self) -> None:
        cfg = VADConfiguration(
            calibration_seconds=0.05,
            onset_hold_seconds=0.05,
            end_of_speech_silence_seconds=0.10,
            min_utterance_seconds=0.25,
        )
        vad = VoiceActivityDetector(cfg)
        quiet = [0.0005] * 800
        speech = [0.09] * 800

        vad.process(quiet)
        ev = vad.process(speech)
        self.assertEqual([e.kind for e in ev], [VADEventKind.SPEECH_STARTED])

        out = []
        for _ in range(3):
            out.extend(vad.process(quiet))
        self.assertEqual([e.kind for e in out], [VADEventKind.SPEECH_DISCARDED])

    def test_manual_flush_completes_active_speech(self) -> None:
        cfg = VADConfiguration(calibration_seconds=0.05, onset_hold_seconds=0.05, min_utterance_seconds=0.10)
        vad = VoiceActivityDetector(cfg)
        vad.process([0.0005] * 800)
        vad.process([0.08] * 800)
        vad.process([0.08] * 800)
        flushed = vad.flush()
        self.assertIsNotNone(flushed)
        assert flushed is not None
        self.assertEqual(flushed.kind, VADEventKind.UTTERANCE_COMPLETED)


if __name__ == "__main__":
    unittest.main()
