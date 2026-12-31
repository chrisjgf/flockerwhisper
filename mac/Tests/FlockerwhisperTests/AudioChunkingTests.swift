@testable import FlockerwhisperCore
import XCTest

final class AudioChunkingTests: XCTestCase {
    func testTrimSilenceRemovesLeadAndTailPadding() {
        var samples = Array(repeating: Float(0), count: 16_000)
        samples += Array(repeating: Float(0.25), count: 8_000)
        samples += Array(repeating: Float(0), count: 16_000)

        let trimmed = WhisperEngine.trimSilence(samples)
        XCTAssertLessThan(trimmed.count, samples.count)
        XCTAssertGreaterThanOrEqual(trimmed.count, 13_600)
        XCTAssertLessThanOrEqual(trimmed.count, 15_600)
    }

    func testTrimSilenceReturnsEmptyForAllSilence() {
        let silent = Array(repeating: Float(0.0005), count: 16_000)
        XCTAssertTrue(WhisperEngine.trimSilence(silent).isEmpty)
    }

    func testFindQuietestCutIndexSelectsLowEnergyPause() {
        var samples = Array(repeating: Float(0.3), count: 16_000 * 6)
        for i in (16_000 * 3)..<(Int(16_000 * 3.4)) {
            samples[i] = 0
        }
        let cut = AudioCaptureService.findQuietestCutIndex(
            in: samples,
            from: 16_000 * 1,
            to: 16_000 * 5
        )
        XCTAssertGreaterThanOrEqual(cut, 16_000 * 3)
        XCTAssertLessThanOrEqual(cut, Int(16_000 * 3.4))
    }
}
