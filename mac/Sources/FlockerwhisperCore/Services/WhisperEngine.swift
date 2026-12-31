import Foundation
import WhisperKit

public enum WhisperEngineError: LocalizedError, Sendable {
    case emptyAudio
    case cancelled
    case modelLoadFailed(String)
    case transcriptionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyAudio:
            return "No speech detected."
        case .cancelled:
            return "Transcription cancelled."
        case .modelLoadFailed(let reason):
            return "Failed to load local Whisper model: \(reason)"
        case .transcriptionFailed(let reason):
            return "Transcription failed: \(reason)"
        }
    }
}

public actor WhisperEngine {
    /// Keep up to 2 warm pipelines (e.g. Dictation Large v3 Turbo + Control Mode Base/Tiny)
    /// so toggling between Dictation and Control Mode is instant without reloading Core ML models.
    private static let maxLoadedPipelines = 2

    private var pipelines: [String: WhisperKit] = [:]
    private var pipelineAccessOrder: [String] = []
    private var prepareTasks: [String: Task<WhisperKit, Error>] = [:]

    private let modelsBaseURL: URL
    private let cacheHygiene: CacheHygiene

    public init(modelsBaseURL: URL? = nil, cacheHygiene: CacheHygiene = .shared) {
        self.cacheHygiene = cacheHygiene
        if let modelsBaseURL {
            self.modelsBaseURL = modelsBaseURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.modelsBaseURL = appSupport
                .appendingPathComponent("Flockerwhisper", isDirectory: true)
                .appendingPathComponent("Models", isDirectory: true)
        }
    }

    public func isReady(for variant: String) -> Bool {
        pipelines[variant] != nil
    }

    public func preload(
        variant: String,
        prewarm: Bool = false,
        onStatus: @escaping @Sendable (ModelEngineStatus) -> Void
    ) async throws {
        _ = try await ensurePipeline(variant: variant, prewarm: prewarm, onStatus: onStatus)
    }

    public func transcribe(
        samples rawSamples: [Float],
        variant: String,
        lowLatency: Bool = false,
        language: String? = "en",
        onStatus: @escaping @Sendable (ModelEngineStatus) -> Void,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard rawSamples.count > 1600 else { // < 0.1s of 16 kHz audio
            throw WhisperEngineError.emptyAudio
        }

        let samples = lowLatency ? rawSamples : Self.trimSilence(rawSamples)
        guard samples.count > 1600 else {
            throw WhisperEngineError.emptyAudio
        }

        try Task.checkCancellation()

        let pipeline: WhisperKit
        if let existing = pipelines[variant] {
            touchPipeline(variant)
            pipeline = existing
        } else {
            onProgress(0.05, "Preparing local model…")
            pipeline = try await ensurePipeline(variant: variant, prewarm: lowLatency) { status in
                onStatus(status)
                switch status {
                case .downloading(_, let fraction):
                    onProgress(0.05 + fraction * 0.65, "Downloading model (\(Int((fraction * 100).rounded()))%)…")
                case .loading:
                    onProgress(0.75, "Loading Core ML model…")
                case .ready:
                    onProgress(0.85, "Analysing audio…")
                default:
                    break
                }
            }
        }

        try Task.checkCancellation()

        let audioSeconds = max(1.0, Double(samples.count) / 16_000.0)
        let expectedChunks = max(1, Int(ceil(audioSeconds / 30.0)))
        let isEnglishOnly = variant.hasSuffix(".en")
        let effectiveLanguage = isEnglishOnly ? "en" : language

        onProgress(0.06, expectedChunks > 1 ? "Transcribing chunk 1 of \(expectedChunks)…" : "Transcribing speech…")

        let decodeOptions: DecodingOptions
        if lowLatency {
            decodeOptions = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: effectiveLanguage,
                temperature: 0.0,
                temperatureFallbackCount: 0,
                usePrefillPrompt: !isEnglishOnly,
                detectLanguage: false,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                wordTimestamps: false,
                suppressBlank: true,
                compressionRatioThreshold: nil,
                logProbThreshold: nil,
                firstTokenLogProbThreshold: nil,
                noSpeechThreshold: 0.6,
                concurrentWorkerCount: 1,
                chunkingStrategy: nil
            )
        } else {
            decodeOptions = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: effectiveLanguage,
                temperature: 0.0,
                temperatureFallbackCount: 1,
                usePrefillPrompt: true,
                detectLanguage: effectiveLanguage == nil,
                skipSpecialTokens: true,
                withoutTimestamps: false,
                suppressBlank: true,
                noSpeechThreshold: 0.6,
                concurrentWorkerCount: 4,
                chunkingStrategy: audioSeconds > 30.0 ? .vad : nil
            )
        }

        let tracker = ChunkProgressTracker(totalChunks: expectedChunks)
        let whisperProgress = pipeline.progress
        let results: [TranscriptionResult]
        do {
            results = try await pipeline.transcribe(
                audioArray: samples,
                decodeOptions: decodeOptions,
                callback: { progress in
                    if Task.isCancelled {
                        return false
                    }
                    let (completed, total, fraction) = tracker.record(
                        windowId: progress.windowId,
                        whisperProgress: whisperProgress.fractionCompleted
                    )
                    let label = total > 1
                        ? "Transcribing chunk \(min(completed + 1, total)) of \(total)…"
                        : "Transcribing speech…"
                    let mapped = min(0.95, max(0.08, 0.08 + fraction * 0.87))
                    onProgress(mapped, label)
                    return true
                }
            )
        } catch is CancellationError {
            throw WhisperEngineError.cancelled
        } catch {
            if Task.isCancelled {
                throw WhisperEngineError.cancelled
            }
            throw WhisperEngineError.transcriptionFailed(error.localizedDescription)
        }

        try Task.checkCancellation()
        onProgress(0.97, "Finalising transcript…")

        let joined = results.map(\.text).joined(separator: " ")
        let cleaned = TranscriptTextCleaner.clean(joined)
        onProgress(1.0, "Copied to clipboard")
        return cleaned
    }

    /// Removes dead silence before the first and after the last speech frame (keeping 200 ms padding)
    /// so empty lead-in / tail audio never wastes encoder time.
    public static func trimSilence(_ samples: [Float], threshold: Float = 0.006, padSamples: Int = 3200) -> [Float] {
        guard samples.count > padSamples * 2 else { return samples }
        let frame = 400 // 25 ms @ 16 kHz
        var firstSpeech: Int?
        var i = 0
        while i + frame <= samples.count {
            var sumSq: Float = 0
            for j in i..<(i + frame) {
                sumSq += samples[j] * samples[j]
            }
            if sqrt(sumSq / Float(frame)) > threshold {
                firstSpeech = i
                break
            }
            i += frame
        }
        guard let startFrame = firstSpeech else { return [] }

        var lastSpeech = samples.count
        var k = samples.count
        while k - frame >= startFrame {
            var sumSq: Float = 0
            for j in (k - frame)..<k {
                sumSq += samples[j] * samples[j]
            }
            if sqrt(sumSq / Float(frame)) > threshold {
                lastSpeech = k
                break
            }
            k -= frame
        }

        let start = max(0, startFrame - padSamples)
        let end = min(samples.count, lastSpeech + padSamples)
        if start == 0 && end == samples.count { return samples }
        return Array(samples[start..<end])
    }

    private func ensurePipeline(
        variant: String,
        prewarm: Bool = false,
        onStatus: @escaping @Sendable (ModelEngineStatus) -> Void
    ) async throws -> WhisperKit {
        if let existing = pipelines[variant] {
            touchPipeline(variant)
            onStatus(.ready(variant: variant))
            return existing
        }

        if let existingTask = prepareTasks[variant] {
            let kit = try await existingTask.value
            touchPipeline(variant)
            onStatus(.ready(variant: variant))
            return kit
        }

        let baseURL = modelsBaseURL
        let shouldPrewarm = prewarm
        let hygiene = cacheHygiene
        let task = Task<WhisperKit, Error> {
            do {
                await hygiene.waitForCoreMLHygiene()
                try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true)

                let modelFolder: URL
                if let cached = Self.findCachedModelFolder(baseURL: baseURL, variant: variant) {
                    modelFolder = cached
                } else {
                    onStatus(.downloading(variant: variant, progress: 0))
                    modelFolder = try await WhisperKit.download(
                        variant: variant,
                        downloadBase: baseURL,
                        progressCallback: { progress in
                            onStatus(.downloading(variant: variant, progress: progress.fractionCompleted))
                        }
                    )
                }

                onStatus(.loading(variant: variant))

                let config = WhisperKitConfig(
                    modelFolder: modelFolder.path,
                    verbose: false,
                    logLevel: .error,
                    prewarm: shouldPrewarm,
                    load: true,
                    download: false
                )

                let kit = try await WhisperKit(config)
                onStatus(.ready(variant: variant))
                return kit
            } catch {
                onStatus(.failed(error.localizedDescription))
                throw WhisperEngineError.modelLoadFailed(error.localizedDescription)
            }
        }

        prepareTasks[variant] = task

        do {
            let kit = try await task.value
            prepareTasks.removeValue(forKey: variant)
            await storePipeline(kit, for: variant)
            return kit
        } catch {
            prepareTasks.removeValue(forKey: variant)
            throw error
        }
    }

    private func storePipeline(_ kit: WhisperKit, for variant: String) async {
        pipelines[variant] = kit
        touchPipeline(variant)

        while pipelines.count > Self.maxLoadedPipelines, let evictedVariant = pipelineAccessOrder.first {
            pipelineAccessOrder.removeFirst()
            if evictedVariant != variant, let evictedKit = pipelines.removeValue(forKey: evictedVariant) {
                await evictedKit.unloadModels()
            }
        }
    }

    private func touchPipeline(_ variant: String) {
        pipelineAccessOrder.removeAll { $0 == variant }
        pipelineAccessOrder.append(variant)
    }

    private static func findCachedModelFolder(baseURL: URL, variant: String) -> URL? {
        let fm = FileManager.default
        let hubModelsRoot = baseURL
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("argmaxinc", isDirectory: true)
            .appendingPathComponent("whisperkit-coreml", isDirectory: true)

        guard let entries = try? fm.contentsOfDirectory(
            at: hubModelsRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        for entry in entries {
            let name = entry.lastPathComponent
            if name == variant || name == "openai_whisper-\(variant)" || name.hasSuffix("-\(variant)") {
                let melPath = entry.appendingPathComponent("MelSpectrogram.mlmodelc").path
                let encoderPath = entry.appendingPathComponent("AudioEncoder.mlmodelc").path
                let decoderPath = entry.appendingPathComponent("TextDecoder.mlmodelc").path
                if fm.fileExists(atPath: melPath)
                    && fm.fileExists(atPath: encoderPath)
                    && fm.fileExists(atPath: decoderPath)
                {
                    return entry
                }
            }
        }

        return nil
    }
}

/// Tracks real decoded window progress without any fake timer cap.
private final class ChunkProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let totalChunks: Int
    private var seenWindows = Set<Int>()
    private var ticks = 0

    init(totalChunks: Int) {
        self.totalChunks = max(1, totalChunks)
    }

    func record(windowId: Int, whisperProgress: Double) -> (completed: Int, total: Int, fraction: Double) {
        lock.lock()
        defer { lock.unlock() }
        seenWindows.insert(windowId)
        ticks += 1
        let observedTotal = max(totalChunks, windowId + 1)
        let byWindow = Double(seenWindows.count) / Double(observedTotal + 1)
        let clampedWhisper = whisperProgress.isFinite ? max(0, min(1, whisperProgress)) : 0
        let singleWindowRamp = totalChunks == 1 ? min(0.85, Double(ticks) / 28.0) : 0
        let fraction = max(byWindow, max(clampedWhisper, singleWindowRamp))
        return (seenWindows.count - 1, observedTotal, min(0.95, fraction))
    }
}
