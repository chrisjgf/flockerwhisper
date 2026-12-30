import Foundation
import Observation
import OSLog

/// Coordinates hands-free continuous voice control over a paired Flock Mac / Herdr pane:
/// auto-pairs a pane, continuously runs local VAD, queues every completed utterance in strict FIFO
/// order so overlapping speech never drops a prior message, relays non-cancel commands directly into
/// the active pane (queueing into an in-flight action), and only interrupts the pane when explicitly
/// told to cancel/stop (by voice or the Stop button).
@MainActor
@Observable
public final class ControlSessionCoordinator {
    private static let logger = Logger(subsystem: "com.flockerwhisper.app", category: "ControlMode")
    public typealias TranscribeHandler = @Sendable (_ samples: [Float]) async throws -> String
    public typealias TranscriptRecordedHandler = @MainActor (_ text: String, _ duration: Double) -> Void

    private static let lastPairedPaneDefaultsKey = "Flockerwhisper.controlLastPairedPaneId"

    private struct PendingUtterance {
        let samples: [Float]
        let durationSeconds: Double
    }

    private let transport: any ControlPaneTransport
    private let userDefaults: UserDefaults
    private let pollInterval: Duration
    private let quickSettleTimeout: TimeInterval
    private let outputQuiescenceInterval: TimeInterval

    public private(set) var isActive: Bool = false
    public private(set) var phase: ControlPhase = .pairing
    public private(set) var availablePanes: [ControlPaneTarget] = []
    public private(set) var pairedPane: ControlPaneTarget?
    public private(set) var lastTranscript: String?
    public private(set) var flockBridgeConnected: Bool = false
    public private(set) var localHerdrConnected: Bool = false
    public private(set) var isUserSpeaking: Bool = false
    public private(set) var queuedCount: Int = 0

    private var vad: VoiceActivityDetector
    private var isMuted: Bool = false
    private var isAwaitingPaneSelection: Bool = false
    private var primedPaneIds: Set<String> = []
    private var transcribeHandler: TranscribeHandler?
    private var onTranscriptRecorded: TranscriptRecordedHandler?

    private var utteranceQueue: [PendingUtterance] = []
    private var isProcessingQueue: Bool = false
    private var activePanePrompt: String?
    private var activePaneStatus: ControlPaneStatus = .idle

    private var queueProcessorTask: Task<Void, Never>?
    private var waitForPaneTask: Task<Void, Never>?
    private var backgroundRefreshTask: Task<Void, Never>?
    private var transientBannerTask: Task<Void, Never>?
    private var paneSelectionTimeoutTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var waitGeneration: UInt64 = 0

    public init(
        transport: any ControlPaneTransport = UnixSocketControlTransport(),
        vadConfig: VoiceActivityDetector.Configuration = VoiceActivityDetector.Configuration(),
        userDefaults: UserDefaults = .standard,
        pollInterval: Duration = .milliseconds(200),
        quickSettleTimeout: TimeInterval = 2.0,
        outputQuiescenceInterval: TimeInterval = 1.4
    ) {
        self.transport = transport
        self.vad = VoiceActivityDetector(config: vadConfig)
        self.userDefaults = userDefaults
        self.pollInterval = pollInterval
        self.quickSettleTimeout = quickSettleTimeout
        self.outputQuiescenceInterval = outputQuiescenceInterval
    }

    public var lastPairedPaneId: String? {
        userDefaults.string(forKey: Self.lastPairedPaneDefaultsKey)
    }

    public func start(
        transcribe: @escaping TranscribeHandler,
        onTranscriptRecorded: TranscriptRecordedHandler? = nil
    ) async {
        stop()

        isActive = true
        isMuted = false
        isUserSpeaking = false
        queuedCount = 0
        vad.reset(recalibrate: true)
        transcribeHandler = transcribe
        self.onTranscriptRecorded = onTranscriptRecorded
        phase = .pairing

        await refreshPanesAndAutoPair()
        startBackgroundRefreshLoop()
    }

    public func stop() {
        isActive = false
        isMuted = false
        isAwaitingPaneSelection = false
        isUserSpeaking = false
        queuedCount = 0
        utteranceQueue.removeAll()
        isProcessingQueue = false
        activePanePrompt = nil
        activePaneStatus = .idle
        primedPaneIds.removeAll()
        sessionGeneration &+= 1
        waitGeneration &+= 1
        queueProcessorTask?.cancel()
        queueProcessorTask = nil
        waitForPaneTask?.cancel()
        waitForPaneTask = nil
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        transientBannerTask?.cancel()
        transientBannerTask = nil
        paneSelectionTimeoutTask?.cancel()
        paneSelectionTimeoutTask = nil
        vad.reset()
        transcribeHandler = nil
        onTranscriptRecorded = nil
    }

    public func refreshPanesAndAutoPair() async {
        let discovery = await transport.listPanes()
        guard isActive else { return }

        flockBridgeConnected = discovery.flockConnected
        localHerdrConnected = discovery.herdrConnected
        availablePanes = discovery.panes

        // Keep existing paired pane if still live (updating its status/title/fingerprint).
        if let current = pairedPane,
           let refreshed = discovery.panes.first(where: { $0.id == current.id }) {
            pairedPane = refreshed
            if case .pairing = phase {
                updateVisiblePhase()
            } else if case .noPaneAvailable = phase {
                updateVisiblePhase()
            }
            return
        }

        if let chosen = ControlPaneAutoPairer.selectPane(
            from: discovery.panes,
            lastPairedId: lastPairedPaneId,
            focusedId: discovery.focusedPaneId
        ) {
            pairedPane = chosen
            userDefaults.set(chosen.id, forKey: Self.lastPairedPaneDefaultsKey)
            if !isProcessingQueue && waitForPaneTask == nil {
                updateVisiblePhase()
            }
        } else {
            pairedPane = nil
            waitGeneration &+= 1
            waitForPaneTask?.cancel()
            waitForPaneTask = nil
            activePanePrompt = nil
            activePaneStatus = .idle
            let hint: String
            if !discovery.flockConnected && !discovery.herdrConnected {
                hint = "Open Flock Mac or start Herdr"
            } else {
                hint = "No active panes found"
            }
            phase = .noPaneAvailable(message: hint)
        }
    }

    public func selectPane(_ pane: ControlPaneTarget) {
        pairedPane = pane
        userDefaults.set(pane.id, forKey: Self.lastPairedPaneDefaultsKey)
        isAwaitingPaneSelection = false
        paneSelectionTimeoutTask?.cancel()
        paneSelectionTimeoutTask = nil
        sessionGeneration &+= 1
        waitGeneration &+= 1
        queueProcessorTask?.cancel()
        queueProcessorTask = nil
        waitForPaneTask?.cancel()
        waitForPaneTask = nil
        transientBannerTask?.cancel()
        transientBannerTask = nil
        utteranceQueue.removeAll()
        queuedCount = 0
        isProcessingQueue = false
        activePanePrompt = nil
        activePaneStatus = pane.status
        isUserSpeaking = false
        vad.reset()

        if isActive {
            updateVisiblePhase()
        }
    }

    public func toggleMute() {
        guard isActive else { return }
        isMuted.toggle()
        isUserSpeaking = false
        vad.reset()

        if !isProcessingQueue && waitForPaneTask == nil {
            updateVisiblePhase()
        }
    }

    public func manualInterrupt(hard: Bool = false) {
        guard isActive else { return }
        if isAwaitingPaneSelection {
            isAwaitingPaneSelection = false
            paneSelectionTimeoutTask?.cancel()
            paneSelectionTimeoutTask = nil
            flashCancelledThenListen()
            return
        }
        guard let pane = pairedPane else { return }
        sessionGeneration &+= 1
        waitGeneration &+= 1
        utteranceQueue.removeAll()
        queuedCount = 0
        isProcessingQueue = false
        activePanePrompt = nil
        activePaneStatus = .idle
        isUserSpeaking = false
        queueProcessorTask?.cancel()
        queueProcessorTask = nil
        waitForPaneTask?.cancel()
        waitForPaneTask = nil
        vad.reset()

        Task { [weak self] in
            guard let self else { return }
            try? await self.transport.interrupt(pane, hard: hard)
            guard self.isActive else { return }
            self.flashCancelledThenListen()
        }
    }

    public func focusPairedPane() {
        guard let pane = pairedPane else { return }
        Task { [weak self] in
            guard let self else { return }
            try? await self.transport.focus(pane)
        }
    }

    public func resetContextPrimingForPairedPane() {
        if let pane = pairedPane {
            primedPaneIds.remove(pane.id)
        }
    }

    public func flushCurrentSpeech() {
        guard isActive, !isMuted else { return }
        if let event = vad.flush() {
            handleVADEvent(event)
        }
    }

    /// Feeds 16 kHz mono PCM frames from `AudioCaptureService` (or tests) into the VAD state machine.
    public func ingestAudioSamples(_ samples: [Float]) {
        guard isActive, !isMuted, pairedPane != nil, !samples.isEmpty else { return }
        let events = vad.process(samples: samples)
        for event in events {
            handleVADEvent(event)
        }
    }

    // MARK: - VAD Event Handling & FIFO Utterance Queue

    private func handleVADEvent(_ event: VoiceActivityDetector.Event) {
        switch event {
        case .speechStarted:
            handleSpeechStarted()

        case .utteranceCompleted(let samples, let durationSeconds):
            handleUtteranceCompleted(samples: samples, durationSeconds: durationSeconds)

        case .speechDiscarded:
            isUserSpeaking = false
            if !isProcessingQueue {
                updateVisiblePhase()
            }
        }
    }

    private func handleSpeechStarted() {
        transientBannerTask?.cancel()
        transientBannerTask = nil
        if isAwaitingPaneSelection {
            paneSelectionTimeoutTask?.cancel()
            paneSelectionTimeoutTask = nil
        }
        isUserSpeaking = true

        // Never cancel an in-flight transcription, drop a queued utterance, or interrupt an active
        // pane action on speech onset. New speech is queued cleanly unless the user explicitly says
        // a cancel/stop command.
        Self.logger.info("VAD speechStarted (queued=\(self.queuedCount, privacy: .public), waiting=\(self.waitForPaneTask != nil, privacy: .public), awaitingPane=\(self.isAwaitingPaneSelection, privacy: .public), floor=\(self.vad.noiseFloorRMS, privacy: .public))")
        if !isProcessingQueue {
            updateVisiblePhase()
        }
    }

    private func handleUtteranceCompleted(samples: [Float], durationSeconds: Double) {
        isUserSpeaking = false
        guard isActive, pairedPane != nil, transcribeHandler != nil else { return }

        utteranceQueue.append(PendingUtterance(samples: samples, durationSeconds: durationSeconds))
        queuedCount = utteranceQueue.count
        startQueueProcessorIfNeeded()
    }

    private func startQueueProcessorIfNeeded() {
        guard queueProcessorTask == nil else {
            // Processor is already running; reflect updated queue depth on HUD.
            refreshProcessingPhaseQueueCount()
            return
        }

        let generation = sessionGeneration
        isProcessingQueue = true
        queueProcessorTask = Task { [weak self] in
            guard let self else { return }
            await self.drainUtteranceQueue(generation: generation)
        }
    }

    private func drainUtteranceQueue(generation: UInt64) async {
        defer {
            if self.sessionGeneration == generation {
                self.isProcessingQueue = false
                self.queueProcessorTask = nil
                self.queuedCount = self.utteranceQueue.count
                if self.isActive {
                    switch self.phase {
                    case .cancelled, .error, .actionFeedback, .awaitingPaneSelection:
                        break
                    default:
                        self.updateVisiblePhase()
                    }
                }
            }
        }

        while self.isActive
            && !Task.isCancelled
            && self.sessionGeneration == generation
            && !self.utteranceQueue.isEmpty
        {
            guard let transcribe = self.transcribeHandler,
                  let initialPane = self.pairedPane
            else {
                return
            }

            let next = self.utteranceQueue.removeFirst()
            self.queuedCount = self.utteranceQueue.count
            self.phase = .transcribing(queuedCount: self.utteranceQueue.count)

            do {
                let rawText = try await transcribe(next.samples)
                guard self.isActive, !Task.isCancelled, self.sessionGeneration == generation else { return }

                let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                // Re-fetch active pane reference in case status refreshed while transcribing.
                let targetPane = self.pairedPane ?? initialPane

                // 2-step conversational pane selection ("go to a different pane" -> "Security").
                if self.isAwaitingPaneSelection {
                    self.isAwaitingPaneSelection = false
                    self.paneSelectionTimeoutTask?.cancel()
                    self.paneSelectionTimeoutTask = nil

                    if ControlCancelPhraseDetector.isPureCancelCommand(text) {
                        self.flashCancelledThenListen()
                        continue
                    }

                    await self.handlePaneSwitchByName(query: text, explicitPaneKeyword: true, generation: generation)
                    continue
                }

                // Explicit cancel command: interrupt the running pane action and discard any queued follow-ups.
                if ControlCancelPhraseDetector.isPureCancelCommand(text) {
                    Self.logger.info("Explicit voice cancel received ('\(text, privacy: .public)'); interrupting pane \(targetPane.id, privacy: .public)")
                    self.utteranceQueue.removeAll()
                    self.queuedCount = 0
                    self.waitGeneration &+= 1
                    self.waitForPaneTask?.cancel()
                    self.waitForPaneTask = nil
                    self.activePanePrompt = nil
                    self.activePaneStatus = .idle

                    try? await self.transport.interrupt(targetPane, hard: false)
                    guard self.isActive, !Task.isCancelled, self.sessionGeneration == generation else { return }
                    self.flashCancelledThenListen()
                    return
                }

                // Instant native Flock Mac voice commands ("split screen", "go to Security", "next tab", etc.).
                if let command = FlockVoiceCommandParser.parse(text) {
                    let handled = await self.handleFlockVoiceCommand(command, generation: generation)
                    if handled {
                        continue
                    }
                }

                self.lastTranscript = text
                self.onTranscriptRecorded?(text, next.durationSeconds)

                // Use cached fingerprint to avoid a blocking pre-send RPC round-trip before every prompt.
                let preSendFingerprint = targetPane.outputFingerprint

                let needsContextPreamble = targetPane.isAgent && !self.primedPaneIds.contains(targetPane.id)
                let outboundPrompt = ControlPromptFormatter.formatPrompt(
                    text,
                    target: targetPane,
                    needsContextPreamble: needsContextPreamble
                )

                self.phase = .sending(prompt: text, queuedCount: self.utteranceQueue.count)
                Self.logger.info("Relaying prompt (\(text.count, privacy: .public) chars, primed=\(needsContextPreamble, privacy: .public), queuedRemaining=\(self.utteranceQueue.count, privacy: .public)) to pane \(targetPane.id, privacy: .public)")
                try await self.transport.sendPrompt(outboundPrompt, to: targetPane)
                guard self.isActive, !Task.isCancelled, self.sessionGeneration == generation else { return }

                if needsContextPreamble {
                    self.primedPaneIds.insert(targetPane.id)
                }

                self.activePanePrompt = text
                self.activePaneStatus = .working
                self.startWaitForPaneCompletion(
                    pane: targetPane,
                    prompt: text,
                    initialFingerprint: preSendFingerprint
                )
            } catch is CancellationError {
                return
            } catch {
                guard self.isActive, !Task.isCancelled, self.sessionGeneration == generation else { return }
                Self.logger.error("Control prompt relay failed: \(error.localizedDescription, privacy: .public)")
                self.phase = .error(message: error.localizedDescription)
                try? await Task.sleep(for: .seconds(3))
                guard self.isActive, !Task.isCancelled, self.sessionGeneration == generation else { return }
                self.updateVisiblePhase()
            }
        }
    }

    private func refreshProcessingPhaseQueueCount() {
        switch phase {
        case .transcribing:
            phase = .transcribing(queuedCount: utteranceQueue.count)
        case .sending(let prompt, _):
            phase = .sending(prompt: prompt, queuedCount: utteranceQueue.count)
        default:
            break
        }
    }

    // MARK: - Pane Turn Completion Tracking

    private func startWaitForPaneCompletion(
        pane: ControlPaneTarget,
        prompt: String,
        initialFingerprint: String?
    ) {
        waitGeneration &+= 1
        let token = waitGeneration
        waitForPaneTask?.cancel()
        waitForPaneTask = Task { [weak self] in
            guard let self else { return }

            let startedAt = Date()
            var lastOutputChangeAt = startedAt
            var lastFingerprint = initialFingerprint
            var observedWorking = (pane.status == .working)
            var observedOutputChange = false

            while !Task.isCancelled && self.isActive && self.waitGeneration == token {
                try? await Task.sleep(for: self.pollInterval)
                guard !Task.isCancelled, self.isActive, self.waitGeneration == token else { return }

                let snapshot = await self.transport.paneStatus(for: pane)
                guard !Task.isCancelled, self.isActive, self.waitGeneration == token else { return }

                guard snapshot.alive, let updated = snapshot.pane else {
                    self.waitForPaneTask = nil
                    self.activePanePrompt = nil
                    self.activePaneStatus = .idle
                    await self.refreshPanesAndAutoPair()
                    return
                }

                self.pairedPane = updated
                self.activePaneStatus = updated.status
                let now = Date()

                if updated.outputFingerprint != lastFingerprint {
                    lastFingerprint = updated.outputFingerprint
                    lastOutputChangeAt = now
                    observedOutputChange = true
                }

                if updated.status == .working {
                    observedWorking = true
                    if !self.isProcessingQueue {
                        self.phase = .waitingForPane(
                            prompt: prompt,
                            paneStatus: .working,
                            isSpeaking: self.isUserSpeaking,
                            queuedCount: self.queuedCount
                        )
                    }
                    continue
                }

                // Authoritative agent lifecycle settled after working.
                if observedWorking && updated.status.isSettled {
                    self.waitForPaneTask = nil
                    self.activePanePrompt = nil
                    if !self.isProcessingQueue {
                        self.updateVisiblePhase()
                    }
                    return
                }

                // Local shell / CLI without title spinner: output changed then went quiet.
                if observedOutputChange
                    && updated.status != .working
                    && now.timeIntervalSince(lastOutputChangeAt) >= self.outputQuiescenceInterval {
                    self.waitForPaneTask = nil
                    self.activePanePrompt = nil
                    if !self.isProcessingQueue {
                        self.updateVisiblePhase()
                    }
                    return
                }

                // Very fast command that completed before first poll caught `.working`.
                if !observedWorking
                    && updated.status.isSettled
                    && now.timeIntervalSince(startedAt) >= self.quickSettleTimeout
                    && now.timeIntervalSince(lastOutputChangeAt) >= min(self.outputQuiescenceInterval, 1.0) {
                    self.waitForPaneTask = nil
                    self.activePanePrompt = nil
                    if !self.isProcessingQueue {
                        self.updateVisiblePhase()
                    }
                    return
                }

                if !self.isProcessingQueue {
                    self.phase = .waitingForPane(
                        prompt: prompt,
                        paneStatus: updated.status,
                        isSpeaking: self.isUserSpeaking,
                        queuedCount: self.queuedCount
                    )
                }
            }
        }
    }

    private func startBackgroundRefreshLoop() {
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2.5))
                guard let self, self.isActive, !Task.isCancelled else { return }
                // Avoid extra polling while actively waiting on pane (already polling at 200ms).
                if self.waitForPaneTask == nil {
                    await self.refreshPanesAndAutoPair()
                }
            }
        }
    }

    // MARK: - Native Flock Voice Commands

    private func handleFlockVoiceCommand(
        _ command: FlockVoiceCommand,
        generation: UInt64
    ) async -> Bool {
        switch command {
        case .promptForPaneSelection:
            Self.logger.info("Voice command: prompting user for target pane name")
            isAwaitingPaneSelection = true
            phase = .awaitingPaneSelection(isSpeaking: isUserSpeaking)
            startPaneSelectionTimeout()
            Task { [weak self] in
                await self?.refreshAvailablePanesOnly()
            }
            return true

        case .workspaceAction(let action):
            Self.logger.info("Voice command: executing Flock workspace action \(action.rawValue, privacy: .public)")
            do {
                let focusedId = try await transport.performFlockAction(action)
                guard isActive, sessionGeneration == generation else { return true }

                if action.syncsFocusedPaneAfterAction {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard isActive, sessionGeneration == generation else { return true }
                    let discovery = await transport.listPanes()
                    guard isActive, sessionGeneration == generation else { return true }
                    availablePanes = discovery.panes
                    flockBridgeConnected = discovery.flockConnected
                    localHerdrConnected = discovery.herdrConnected
                    let nextFocusedId = focusedId ?? discovery.focusedPaneId
                    if let nextFocusedId,
                       let matched = discovery.panes.first(where: { $0.id == nextFocusedId }) {
                        pairedPane = matched
                        userDefaults.set(matched.id, forKey: Self.lastPairedPaneDefaultsKey)
                    }
                }

                flashActionFeedback(action.feedbackLabel)
            } catch {
                guard isActive, sessionGeneration == generation else { return true }
                Self.logger.error("Flock workspace action failed: \(error.localizedDescription, privacy: .public)")
                phase = .error(message: error.localizedDescription)
                try? await Task.sleep(for: .seconds(3))
                guard isActive, sessionGeneration == generation else { return true }
                updateVisiblePhase()
            }
            return true

        case .switchToPane(let query, let explicitPaneKeyword):
            return await handlePaneSwitchByName(
                query: query,
                explicitPaneKeyword: explicitPaneKeyword,
                generation: generation
            )
        }
    }

    @discardableResult
    private func handlePaneSwitchByName(
        query: String,
        explicitPaneKeyword: Bool,
        generation: UInt64
    ) async -> Bool {
        let discovery = await transport.listPanes()
        guard isActive, sessionGeneration == generation else { return true }
        availablePanes = discovery.panes
        flockBridgeConnected = discovery.flockConnected
        localHerdrConnected = discovery.herdrConnected

        if let match = ControlPaneMatcher.bestMatch(for: query, in: discovery.panes) {
            Self.logger.info("Voice command: switching to pane \(match.displayName, privacy: .public) (\(match.id, privacy: .public))")
            try? await transport.focus(match)
            guard isActive, sessionGeneration == generation else { return true }
            waitGeneration &+= 1
            waitForPaneTask?.cancel()
            waitForPaneTask = nil
            activePanePrompt = nil
            activePaneStatus = match.status
            pairedPane = match
            userDefaults.set(match.id, forKey: Self.lastPairedPaneDefaultsKey)
            lastTranscript = "Switched to \(match.displayName)"
            flashActionFeedback("Switched → \(match.displayName)")
            return true
        }

        if explicitPaneKeyword {
            flashActionFeedback("No pane matching \"\(query)\"")
            return true
        }

        // General "go to <X>" didn't match any live Flock pane -> fall through to paired LLM pane.
        return false
    }

    private func refreshAvailablePanesOnly() async {
        let discovery = await transport.listPanes()
        guard isActive else { return }
        availablePanes = discovery.panes
        flockBridgeConnected = discovery.flockConnected
        localHerdrConnected = discovery.herdrConnected
    }

    private func startPaneSelectionTimeout() {
        paneSelectionTimeoutTask?.cancel()
        paneSelectionTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard let self, !Task.isCancelled, self.isActive, self.isAwaitingPaneSelection else { return }
            self.isAwaitingPaneSelection = false
            self.updateVisiblePhase()
        }
    }

    private func updateVisiblePhase() {
        guard isActive else { return }
        if pairedPane == nil {
            phase = .noPaneAvailable(message: "No active panes found")
        } else if isAwaitingPaneSelection {
            phase = .awaitingPaneSelection(isSpeaking: isUserSpeaking)
        } else if let prompt = activePanePrompt, waitForPaneTask != nil {
            phase = .waitingForPane(
                prompt: prompt,
                paneStatus: activePaneStatus,
                isSpeaking: isUserSpeaking,
                queuedCount: queuedCount
            )
        } else if isMuted {
            phase = .muted(lastTranscript: lastTranscript)
        } else {
            phase = .listening(
                isSpeaking: isUserSpeaking,
                queuedCount: queuedCount,
                lastTranscript: lastTranscript
            )
        }
    }

    private func flashCancelledThenListen() {
        transientBannerTask?.cancel()
        phase = .cancelled
        transientBannerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, self.isActive, !Task.isCancelled else { return }
            if case .cancelled = self.phase {
                self.updateVisiblePhase()
            }
        }
    }

    private func flashActionFeedback(_ message: String) {
        transientBannerTask?.cancel()
        phase = .actionFeedback(message: message)
        transientBannerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self, self.isActive, !Task.isCancelled else { return }
            if case .actionFeedback = self.phase {
                self.updateVisiblePhase()
            }
        }
    }
}
