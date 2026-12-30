import FlockerwhisperCore
import XCTest

final class VoiceActivityDetectorTests: XCTestCase {
    private func frame(amplitude: Float, milliseconds: Int = 50, sampleRate: Double = 16_000) -> [Float] {
        let count = Int(sampleRate * Double(milliseconds) / 1000.0)
        return Array(repeating: amplitude, count: count)
    }

    func testIgnoresShortTransientNoiseClicks() {
        var vad = VoiceActivityDetector(config: .init(
            calibrationSeconds: 0,
            onsetHoldSeconds: 0.14,
            onsetGraceSeconds: 0.04,
            endOfSpeechSilenceSeconds: 0.5,
            minUtteranceSeconds: 0.2
        ))

        // 50ms loud click followed by silence beyond onsetGraceSeconds should never trigger speechStarted.
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.001)), [])
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.2)), [])
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.001)), [])
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.001)), [])
        XCTAssertFalse(vad.isSpeaking)
    }

    func testQuietDeskDistanceSpeechTriggersAndCompletes() {
        var vad = VoiceActivityDetector(config: .init(
            calibrationSeconds: 0.10,
            preRollSeconds: 0.15,
            onsetHoldSeconds: 0.08,
            endOfSpeechSilenceSeconds: 0.30,
            minUtteranceSeconds: 0.16
        ))

        // Calibrate quiet room (~ -58 dB).
        for _ in 0..<3 {
            XCTAssertEqual(vad.process(samples: frame(amplitude: 0.0012, milliseconds: 50)), [])
        }

        // Quiet MacBook desk speech (~ -43 dB, RMS 0.007) should trigger speechStarted cleanly.
        var startedCount = 0
        for _ in 0..<5 {
            let events = vad.process(samples: frame(amplitude: 0.007, milliseconds: 50))
            if events.contains(.speechStarted) { startedCount += 1 }
        }
        XCTAssertEqual(startedCount, 1)
        XCTAssertTrue(vad.isSpeaking)

        // Trailing silence ends utterance.
        var completedSamples: [Float]?
        for _ in 0..<7 {
            for event in vad.process(samples: frame(amplitude: 0.0012, milliseconds: 50)) {
                if case .utteranceCompleted(let samples, _) = event {
                    completedSamples = samples
                }
            }
        }

        XCTAssertNotNil(completedSamples)
        XCTAssertGreaterThan(completedSamples?.count ?? 0, 1600)
        XCTAssertFalse(vad.isSpeaking)
    }

    func testSteadyAmbientFanNoiseCalibratesWithoutStuckSpeaking() {
        var vad = VoiceActivityDetector(config: .init(
            calibrationSeconds: 0.15,
            onsetHoldSeconds: 0.08,
            endOfSpeechSilenceSeconds: 0.25,
            minUtteranceSeconds: 0.15
        ))

        // Steady fan noise at 0.012 RMS during calibration and idle.
        for _ in 0..<8 {
            XCTAssertEqual(vad.process(samples: frame(amplitude: 0.012, milliseconds: 50)), [])
        }
        XCTAssertFalse(vad.isSpeaking)

        // Speech above calibrated fan floor triggers and completes back to fan baseline.
        var started = false
        for _ in 0..<5 {
            if vad.process(samples: frame(amplitude: 0.035, milliseconds: 50)).contains(.speechStarted) {
                started = true
            }
        }
        XCTAssertTrue(started)

        var completed = false
        for _ in 0..<6 {
            for event in vad.process(samples: frame(amplitude: 0.012, milliseconds: 50)) {
                if case .utteranceCompleted = event { completed = true }
            }
        }
        XCTAssertTrue(completed)
        XCTAssertFalse(vad.isSpeaking)
    }

    func testConsonantDipDuringOnsetStillTriggersAndFlushPreservesSpeech() {
        var vad = VoiceActivityDetector(config: .init(
            calibrationSeconds: 0,
            preRollSeconds: 0.10,
            onsetHoldSeconds: 0.09,
            onsetGraceSeconds: 0.06,
            endOfSpeechSilenceSeconds: 0.90,
            minUtteranceSeconds: 0.15
        ))

        // Syllable + brief 40ms consonant dip + syllable -> should trigger speechStarted.
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.05, milliseconds: 50)), [])
        XCTAssertEqual(vad.process(samples: frame(amplitude: 0.001, milliseconds: 40)), [])
        let onsetEvents = vad.process(samples: frame(amplitude: 0.05, milliseconds: 50))
        XCTAssertEqual(onsetEvents, [.speechStarted])

        // More speech then manual flush() with zero trailing silence must preserve full speech.
        _ = vad.process(samples: frame(amplitude: 0.05, milliseconds: 200))
        let flushed = vad.flush()
        guard case .utteranceCompleted(let samples, let duration) = flushed else {
            return XCTFail("Expected utteranceCompleted from flush()")
        }
        XCTAssertGreaterThan(duration, 0.30)
        XCTAssertGreaterThan(samples.count, 4800)
    }
}
