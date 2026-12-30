import Foundation

/// Deterministic energy-based Voice Activity Detector (VAD) tuned for built-in MacBook microphones:
/// - Calibrates ambient room noise quickly on start/reset so steady fans don't lock the detector on.
/// - Sensitive enough (-47 dB floor) for normal desk-distance speech that visibly moves the waveform.
/// - Allows brief plosive/consonant dips during onset while rejecting isolated key clicks.
/// - Trims only actual trailing silence on completion or manual flush.
public struct VoiceActivityDetector: Sendable {
    public struct Configuration: Equatable, Sendable {
        public var sampleRate: Double
        public var calibrationSeconds: Double
        public var preRollSeconds: Double
        public var onsetHoldSeconds: Double
        public var onsetGraceSeconds: Double
        public var endOfSpeechSilenceSeconds: Double
        public var minUtteranceSeconds: Double
        public var maxUtteranceSeconds: Double
        public var minSpeechRMS: Float
        public var noiseFloorMultiplier: Float
        public var releaseThresholdRatio: Float

        public init(
            sampleRate: Double = 16_000,
            calibrationSeconds: Double = 0.12,
            preRollSeconds: Double = 0.30,
            onsetHoldSeconds: Double = 0.06,
            onsetGraceSeconds: Double = 0.08,
            endOfSpeechSilenceSeconds: Double = 0.40,
            minUtteranceSeconds: Double = 0.15,
            maxUtteranceSeconds: Double = 30.0,
            minSpeechRMS: Float = 0.0045,
            noiseFloorMultiplier: Float = 1.85,
            releaseThresholdRatio: Float = 0.68
        ) {
            self.sampleRate = sampleRate
            self.calibrationSeconds = calibrationSeconds
            self.preRollSeconds = preRollSeconds
            self.onsetHoldSeconds = onsetHoldSeconds
            self.onsetGraceSeconds = onsetGraceSeconds
            self.endOfSpeechSilenceSeconds = endOfSpeechSilenceSeconds
            self.minUtteranceSeconds = minUtteranceSeconds
            self.maxUtteranceSeconds = maxUtteranceSeconds
            self.minSpeechRMS = minSpeechRMS
            self.noiseFloorMultiplier = noiseFloorMultiplier
            self.releaseThresholdRatio = releaseThresholdRatio
        }
    }

    public enum Event: Equatable, Sendable {
        /// Fired once onset hold confirms real speech (used to immediately barge-in / interrupt).
        case speechStarted
        /// Fired when trailing silence (or max duration / flush) ends the spoken prompt.
        case utteranceCompleted(samples: [Float], durationSeconds: Double)
        /// Fired if a brief burst did not meet minimum utterance duration.
        case speechDiscarded
    }

    public let config: Configuration

    public private(set) var noiseFloorRMS: Float = 0.0025
    private var calibratedDuration: Double = 0
    private var calibrationRMSSum: Float = 0
    private var calibrationFrameCount: Int = 0

    private var preRollBuffer: [Float] = []
    private var pendingOnsetSamples: [Float] = []
    private var pendingOnsetSpeechDuration: Double = 0
    private var pendingOnsetGapDuration: Double = 0

    private var activeSpeechSamples: [Float] = []
    private var activeSpeechDuration: Double = 0
    private var trailingSilenceDuration: Double = 0
    private var activeWindowMinRMS: Float = .greatestFiniteMagnitude

    public private(set) var isSpeaking: Bool = false

    public init(config: Configuration = Configuration()) {
        self.config = config
    }

    public mutating func reset(recalibrate: Bool = false) {
        preRollBuffer.removeAll(keepingCapacity: true)
        pendingOnsetSamples.removeAll(keepingCapacity: true)
        pendingOnsetSpeechDuration = 0
        pendingOnsetGapDuration = 0
        activeSpeechSamples.removeAll(keepingCapacity: true)
        activeSpeechDuration = 0
        trailingSilenceDuration = 0
        activeWindowMinRMS = .greatestFiniteMagnitude
        isSpeaking = false
        if recalibrate {
            calibratedDuration = 0
            calibrationRMSSum = 0
            calibrationFrameCount = 0
            noiseFloorRMS = 0.0025
        }
    }

    /// Processes a chunk of 16 kHz mono PCM samples and returns any VAD lifecycle events triggered.
    public mutating func process(samples: [Float]) -> [Event] {
        guard !samples.isEmpty else { return [] }

        let frameDuration = Double(samples.count) / config.sampleRate
        let rms = Self.rms(of: samples)

        // Fast ambient baseline calibration right after capture starts so steady room/fan noise
        // doesn't immediately lock the detector into speaking.
        if !isSpeaking && calibratedDuration < config.calibrationSeconds {
            calibratedDuration += frameDuration
            calibrationRMSSum += rms
            calibrationFrameCount += 1
            let meanRMS = calibrationRMSSum / Float(max(1, calibrationFrameCount))
            noiseFloorRMS = min(max(meanRMS, 0.0008), 0.015)
            appendPreRoll(samples)
            return []
        }

        let onsetThreshold = max(config.minSpeechRMS, noiseFloorRMS * config.noiseFloorMultiplier)
        let releaseThreshold = max(
            config.minSpeechRMS * config.releaseThresholdRatio,
            noiseFloorRMS * max(1.35, config.noiseFloorMultiplier * config.releaseThresholdRatio)
        )

        var events: [Event] = []

        if !isSpeaking {
            if rms >= onsetThreshold {
                pendingOnsetSamples.append(contentsOf: samples)
                pendingOnsetSpeechDuration += frameDuration
                pendingOnsetGapDuration = 0

                if pendingOnsetSpeechDuration >= config.onsetHoldSeconds {
                    isSpeaking = true
                    activeSpeechSamples.removeAll(keepingCapacity: true)
                    activeSpeechSamples.reserveCapacity(Int(config.sampleRate * 8))
                    activeSpeechSamples.append(contentsOf: preRollBuffer)
                    activeSpeechSamples.append(contentsOf: pendingOnsetSamples)
                    activeSpeechDuration = pendingOnsetSpeechDuration
                    trailingSilenceDuration = 0
                    activeWindowMinRMS = rms
                    pendingOnsetSamples.removeAll(keepingCapacity: true)
                    pendingOnsetSpeechDuration = 0
                    pendingOnsetGapDuration = 0
                    preRollBuffer.removeAll(keepingCapacity: true)
                    events.append(.speechStarted)
                }
            } else if pendingOnsetSpeechDuration > 0 {
                // Allow a brief consonant/plosive dip during onset without resetting speech buildup.
                pendingOnsetSamples.append(contentsOf: samples)
                pendingOnsetGapDuration += frameDuration
                if pendingOnsetGapDuration > config.onsetGraceSeconds {
                    appendPreRoll(pendingOnsetSamples)
                    pendingOnsetSamples.removeAll(keepingCapacity: true)
                    pendingOnsetSpeechDuration = 0
                    pendingOnsetGapDuration = 0
                    updateNoiseFloor(with: rms)
                }
            } else {
                appendPreRoll(samples)
                updateNoiseFloor(with: rms)
            }
            return events
        }

        // Currently speaking
        activeSpeechSamples.append(contentsOf: samples)
        activeWindowMinRMS = min(activeWindowMinRMS, rms)

        if rms >= releaseThreshold {
            activeSpeechDuration += frameDuration
            trailingSilenceDuration = 0
            // If ambient noise suddenly jumped (e.g. a fan turned on mid-session), prevent permanent lock-on
            // by gently lifting the floor toward the quietest frame seen during long continuous activity.
            if activeSpeechDuration > 3.0 && activeWindowMinRMS > noiseFloorRMS * 1.15 {
                let lifted = min(activeWindowMinRMS * 0.98, 0.020)
                noiseFloorRMS = noiseFloorRMS * 0.96 + lifted * 0.04
            }
        } else {
            trailingSilenceDuration += frameDuration
        }

        let totalBufferedSeconds = Double(activeSpeechSamples.count) / config.sampleRate
        if trailingSilenceDuration >= config.endOfSpeechSilenceSeconds || totalBufferedSeconds >= config.maxUtteranceSeconds {
            if let event = finishUtterance() {
                events.append(event)
            }
        }

        return events
    }

    /// Forces completion of any active speech segment (for example when user manually taps Send).
    public mutating func flush() -> Event? {
        guard isSpeaking else { return nil }
        return finishUtterance()
    }

    private mutating func finishUtterance() -> Event? {
        let speechDuration = activeSpeechDuration
        let actualTrailingSilence = trailingSilenceDuration
        let captured = activeSpeechSamples

        activeSpeechSamples.removeAll(keepingCapacity: true)
        activeSpeechDuration = 0
        trailingSilenceDuration = 0
        activeWindowMinRMS = .greatestFiniteMagnitude
        isSpeaking = false

        guard speechDuration >= config.minUtteranceSeconds, captured.count > 1600 else {
            return .speechDiscarded
        }

        // Trim trailing silence beyond 120ms padding so Whisper encodes minimal dead air while manual flushes never clip speech.
        let keepTailPadding = 0.12
        let trimSeconds = max(0, actualTrailingSilence - keepTailPadding)
        let trimSamples = Int(trimSeconds * config.sampleRate)
        let finalSamples: [Float]
        if trimSamples > 0 && captured.count > trimSamples + 1600 {
            finalSamples = Array(captured.dropLast(trimSamples))
        } else {
            finalSamples = captured
        }

        let finalDuration = Double(finalSamples.count) / config.sampleRate
        return .utteranceCompleted(samples: finalSamples, durationSeconds: finalDuration)
    }

    private mutating func appendPreRoll(_ samples: [Float]) {
        let maxSamples = max(1, Int(config.preRollSeconds * config.sampleRate))
        preRollBuffer.append(contentsOf: samples)
        if preRollBuffer.count > maxSamples {
            preRollBuffer.removeFirst(preRollBuffer.count - maxSamples)
        }
    }

    private mutating func updateNoiseFloor(with rms: Float) {
        // Track ambient room tone gently and clamp so transient noise doesn't deafen speech detection.
        let clamped = min(max(rms, 0.0008), 0.015)
        noiseFloorRMS = noiseFloorRMS * 0.92 + clamped * 0.08
    }

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSquares: Float = 0
        for s in samples {
            sumSquares += s * s
        }
        return sqrt(sumSquares / Float(samples.count))
    }
}
