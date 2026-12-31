import AppKit
import FlockerwhisperCore
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppController {
    private static let selectedModelDefaultsKey = "Flockerwhisper.selectedModelVariant"
    private static let selectedControlModelDefaultsKey = "Flockerwhisper.controlModelVariant"
    private static let selectedLanguageDefaultsKey = "Flockerwhisper.selectedLanguage"
    private static let autoPasteDefaultsKey = "Flockerwhisper.autoPasteEnabled"

    let transcriptStore: TranscriptStore
    let controlCoordinator: ControlSessionCoordinator
    private let audioService: AudioCaptureService
    private let whisperEngine: WhisperEngine
    private let flockControl: FlockControlClient
    private let hotKeyManager: GlobalHotKeyManager
    private let panelController: OverlayPanelController
    private let autoPasteService: AutoPasteService

    var mode: AppMode = .dictation
    var phase: OverlayPhase = .hidden
    var modelStatus: ModelEngineStatus = .idle
    var controlModelStatus: ModelEngineStatus = .idle
    var waveformLevels: [Float] = Array(repeating: 0, count: 64)
    var isCompactHUD = false
    var selectedModel: WhisperModelOption
    var selectedControlModel: WhisperModelOption
    var selectedLanguage: WhisperLanguageOption
    var launchAtLogin: Bool = false
    var autoPasteEnabled: Bool = true
    var accessibilityTrusted: Bool = false

    private var transcriptionTask: Task<Void, Never>?
    private var chunkLoopTask: Task<Void, Never>?
    private var pendingChunkTasks: [Task<String, Error>] = []
    private var completedChunkCount: Int = 0
    private var lockedFlockSession: Bool = false
    private var lockedFlockPaneId: String?
    private var dismissTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var controlPreloadTask: Task<Void, Never>?
    private var controlStartTask: Task<Void, Never>?
    private var lastExternalApplication: NSRunningApplication?
    @ObservationIgnored nonisolated(unsafe) private var workspaceActivationObserver: NSObjectProtocol?

    init(
        transcriptStore: TranscriptStore? = nil,
        controlCoordinator: ControlSessionCoordinator? = nil,
        audioService: AudioCaptureService = AudioCaptureService(barCount: 64),
        whisperEngine: WhisperEngine = WhisperEngine(),
        flockControl: FlockControlClient = FlockControlClient(),
        hotKeyManager: GlobalHotKeyManager? = nil,
        panelController: OverlayPanelController? = nil,
        autoPasteService: AutoPasteService? = nil
    ) {
        // Rotate/prune stale CoreML E5RT caches and cap URLCache before preloadSelectedModel() loads WhisperKit.
        CacheHygiene.shared.prepareAtLaunch()

        self.transcriptStore = transcriptStore ?? TranscriptStore()
        self.controlCoordinator = controlCoordinator ?? ControlSessionCoordinator()
        self.audioService = audioService
        self.whisperEngine = whisperEngine
        self.flockControl = flockControl
        self.hotKeyManager = hotKeyManager ?? GlobalHotKeyManager()
        self.panelController = panelController ?? OverlayPanelController()
        self.autoPasteService = autoPasteService ?? AutoPasteService()

        if let saved = UserDefaults.standard.string(forKey: Self.selectedModelDefaultsKey),
           let option = WhisperModelOption(rawValue: saved)
        {
            self.selectedModel = option
        } else {
            self.selectedModel = .defaultOption
        }

        if let savedControl = UserDefaults.standard.string(forKey: Self.selectedControlModelDefaultsKey),
           let controlOption = WhisperModelOption(rawValue: savedControl)
        {
            self.selectedControlModel = controlOption
        } else {
            self.selectedControlModel = .defaultControlOption
        }

        if let savedLang = UserDefaults.standard.string(forKey: Self.selectedLanguageDefaultsKey),
           let langOption = WhisperLanguageOption(rawValue: savedLang)
        {
            self.selectedLanguage = langOption
        } else {
            self.selectedLanguage = .defaultOption
        }

        if UserDefaults.standard.object(forKey: Self.autoPasteDefaultsKey) != nil {
            self.autoPasteEnabled = UserDefaults.standard.bool(forKey: Self.autoPasteDefaultsKey)
        } else {
            self.autoPasteEnabled = true
        }

        self.launchAtLogin = SMAppService.mainApp.status == .enabled
        self.accessibilityTrusted = self.autoPasteService.isAccessibilityTrusted

        captureExternalFrontmostAppIfNeeded()
        observeWorkspaceActivation()
        setupHotKeys()
        preloadSelectedModel()
    }

    deinit {
        if let observer = workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    var menuBarIconName: String {
        if mode == .control {
            return "dot.radiowaves.left.and.right"
        }
        switch phase {
        case .recording:
            return "mic.fill"
        case .downloadingModel, .transcribing:
            return "waveform.badge.magnifyingglass"
        default:
            return "waveform"
        }
    }

    func toggleCompactHUD() {
        isCompactHUD.toggle()
        DispatchQueue.main.async { [weak self] in
            self?.panelController.updateLayout(placement: self?.mode == .control ? .topCenter : .center)
        }
    }

    func relayoutOverlayIfNeeded() {
        guard phase.isVisible || mode == .control else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.panelController.updateLayout(
                placement: self.mode == .control ? .topCenter : .center,
                animated: false
            )
        }
    }

    func selectModel(_ option: WhisperModelOption) {
        guard option != selectedModel else { return }
        selectedModel = option
        UserDefaults.standard.set(option.rawValue, forKey: Self.selectedModelDefaultsKey)
        preloadSelectedModel()
    }

    func selectControlModel(_ option: WhisperModelOption) {
        guard option != selectedControlModel else { return }
        selectedControlModel = option
        UserDefaults.standard.set(option.rawValue, forKey: Self.selectedControlModelDefaultsKey)
        preloadControlModel()
    }

    func selectLanguage(_ option: WhisperLanguageOption) {
        guard option != selectedLanguage else { return }
        selectedLanguage = option
        UserDefaults.standard.set(option.rawValue, forKey: Self.selectedLanguageDefaultsKey)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    func setAutoPasteEnabled(_ enabled: Bool) {
        autoPasteEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.autoPasteDefaultsKey)
        accessibilityTrusted = autoPasteService.isAccessibilityTrusted
        if enabled && !accessibilityTrusted {
            accessibilityTrusted = autoPasteService.requestAccessibilityPermission()
        }
    }

    func refreshAccessibilityStatus() {
        accessibilityTrusted = autoPasteService.isAccessibilityTrusted
    }

    func requestAccessibilityAndOpenSettings() {
        accessibilityTrusted = autoPasteService.requestAccessibilityPermission()
        if !accessibilityTrusted {
            autoPasteService.openAccessibilityPrivacySettings()
        }
    }

    func toggleFromHotKey() {
        if mode == .control {
            exitControlMode()
            return
        }
        switch phase {
        case .hidden, .copied, .error:
            startRecordingFlow()
        case .recording:
            stopAndTranscribe()
        case .downloadingModel, .transcribing:
            // Already processing the utterance; ignore repeated Option+Space until done or cancelled.
            break
        }
    }

    func switchToControlMode() {
        dismissTask?.cancel()
        dismissTask = nil
        resetLiveChunks()
        releaseFlockLock()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        controlStartTask?.cancel()
        controlStartTask = nil
        audioService.cancelRecording()

        mode = .control
        phase = .recording(startedAt: Date())
        waveformLevels = Array(repeating: 0, count: 64)
        // Do not hijack global Escape while the persistent top Control Bar stays open across macOS apps.
        hotKeyManager.setEscapeHotKeyEnabled(false)

        panelController.show(placement: .topCenter, animated: true) {
            OverlayHUDView(controller: self)
        }

        controlStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await AudioCaptureService.requestPermission()
            guard !Task.isCancelled, self.mode == .control else { return }
            guard granted else {
                self.mode = .dictation
                self.showHUD(phase: .error(
                    message: AudioCaptureError.permissionDenied.localizedDescription,
                    showMicrophoneSettings: true
                ))
                return
            }

            // Kick off background warm-up of the fast Control Mode model immediately.
            self.preloadControlModel()

            let whisperEngine = self.whisperEngine
            let selectedControlVariant = { [weak self] in
                self?.selectedControlModel.rawValue ?? WhisperModelOption.defaultControlOption.rawValue
            }

            await self.controlCoordinator.start(
                transcribe: { [weak self] samples in
                    let variant = await MainActor.run { selectedControlVariant() }
                    return try await whisperEngine.transcribe(
                        samples: samples,
                        variant: variant,
                        lowLatency: true,
                        onStatus: { [weak self] status in
                            Task { @MainActor [weak self] in
                                self?.controlModelStatus = status
                            }
                        },
                        onProgress: { _, _ in }
                    )
                },
                onTranscriptRecorded: { [weak self] text, duration in
                    guard let self else { return }
                    self.transcriptStore.add(
                        text: text,
                        durationSeconds: duration,
                        modelVariant: self.selectedControlModel.rawValue
                    )
                }
            )

            guard !Task.isCancelled, self.mode == .control else { return }

            do {
                try self.audioService.startContinuousCapture { [weak self] samples, levels in
                    Task { @MainActor [weak self] in
                        guard let self, self.mode == .control else { return }
                        self.waveformLevels = levels
                        if !samples.isEmpty {
                            self.controlCoordinator.ingestAudioSamples(samples)
                        }
                    }
                }
            } catch {
                self.mode = .dictation
                self.controlCoordinator.stop()
                self.showHUD(phase: .error(
                    message: error.localizedDescription,
                    showMicrophoneSettings: false
                ))
                return
            }

            // Re-center horizontally once the paired pane name populates the bar.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mode == .control else { return }
                self.panelController.updateLayout(placement: .topCenter, animated: true)
            }
        }
    }

    func switchToDictationMode() {
        controlStartTask?.cancel()
        controlStartTask = nil
        controlCoordinator.stop()
        audioService.stopContinuousCapture()
        mode = .dictation
        startRecordingFlow()
    }

    func exitControlMode() {
        controlStartTask?.cancel()
        controlStartTask = nil
        controlCoordinator.stop()
        audioService.stopContinuousCapture()
        waveformLevels = Array(repeating: 0, count: 64)
        mode = .dictation
        hideHUD()
    }

    func startRecordingFlow() {
        captureExternalFrontmostAppIfNeeded()
        dismissTask?.cancel()
        dismissTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        resetLiveChunks()
        releaseFlockLock()

        // Capture the exact Flock chat where dictation started BEFORE presenting the HUD.
        let frontBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let startedInFlock = FlockControlClient.isFlockBundleIdentifier(frontBundleId) && flockControl.isAvailable
        let targetPaneId: String? = startedInFlock ? flockControl.focusedPaneId() : nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await AudioCaptureService.requestPermission()
            guard granted else {
                self.showHUD(phase: .error(
                    message: AudioCaptureError.permissionDenied.localizedDescription,
                    showMicrophoneSettings: true
                ))
                return
            }

            if startedInFlock {
                self.lockedFlockSession = true
                self.lockedFlockPaneId = targetPaneId
                self.sendFlockStatus(state: "recording", paneId: targetPaneId, message: "Recording voice…", timeoutSeconds: 600)
            }

            self.waveformLevels = Array(repeating: 0, count: 64)
            self.showHUD(phase: .recording(startedAt: Date()))

            do {
                try self.audioService.startRecording { [weak self] levels in
                    Task { @MainActor [weak self] in
                        guard let self, self.phase.isRecording else { return }
                        self.waveformLevels = levels
                    }
                }
                self.startLiveChunkLoop()
            } catch {
                self.releaseFlockLock()
                self.showHUD(phase: .error(
                    message: error.localizedDescription,
                    showMicrophoneSettings: false
                ))
            }
        }
    }

    func stopAndTranscribe() {
        guard case .recording = phase else { return }

        chunkLoopTask?.cancel()
        chunkLoopTask = nil

        let (tailSamples, duration) = audioService.stopRecording()
        waveformLevels = Array(repeating: 0, count: 64)

        let queuedTasks = pendingChunkTasks
        let alreadyCompleted = completedChunkCount
        let targetFlock = lockedFlockSession
        let targetPaneId = lockedFlockPaneId
        pendingChunkTasks = []
        completedChunkCount = 0

        if queuedTasks.isEmpty && tailSamples.count <= 1600 {
            releaseFlockLock()
            hideHUD()
            return
        }

        if targetFlock {
            sendFlockStatus(state: "transcribing", paneId: targetPaneId, message: "Transcribing voice…", timeoutSeconds: 180)
        }

        let variant = selectedModel.rawValue
        let language = selectedLanguage.languageCode
        let totalChunks = queuedTasks.count + (tailSamples.count > 1600 ? 1 : 0)
        let initialProgress = totalChunks > 1 ? min(0.88, Double(alreadyCompleted) / Double(totalChunks)) : 0.05
        let initialLabel = totalChunks > 1
            ? "Finishing \(totalChunks - alreadyCompleted) of \(totalChunks) chunk\(totalChunks - alreadyCompleted == 1 ? "" : "s")…"
            : "Analysing audio…"
        showHUD(phase: .transcribing(progress: initialProgress, statusText: initialLabel))

        transcriptionTask?.cancel()
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            do {
                var parts: [String] = []
                for (index, chunkTask) in queuedTasks.enumerated() {
                    try Task.checkCancellation()
                    let chunkText = try await chunkTask.value
                    if !chunkText.isEmpty {
                        parts.append(chunkText)
                    }
                    let doneCount = index + 1
                    let frac = min(0.92, Double(doneCount) / Double(max(1, totalChunks)))
                    self.phase = .transcribing(
                        progress: max(self.currentProcessingProgress, frac),
                        statusText: doneCount < totalChunks
                            ? "Transcribing chunk \(doneCount + 1) of \(totalChunks)…"
                            : "Finalising transcript…"
                    )
                }

                if tailSamples.count > 1600 {
                    try Task.checkCancellation()
                    let baseProgress = queuedTasks.isEmpty
                        ? 0.0
                        : Double(queuedTasks.count) / Double(max(1, totalChunks))
                    let span = 1.0 - baseProgress

                    let tailText: String
                    do {
                        tailText = try await self.whisperEngine.transcribe(
                            samples: tailSamples,
                            variant: variant,
                            language: language,
                            onStatus: { [weak self] status in
                                Task { @MainActor [weak self] in
                                    self?.modelStatus = status
                                }
                            },
                            onProgress: { [weak self] progress, statusText in
                                Task { @MainActor [weak self] in
                                    guard let self, self.phase.isProcessing else { return }
                                    let scaled = baseProgress + progress * span
                                    let next = max(self.currentProcessingProgress, scaled)
                                    let label = queuedTasks.isEmpty
                                        ? statusText
                                        : (progress >= 0.96 ? "Finalising transcript…" : "Finishing final chunk…")
                                    if case .downloading = self.modelStatus {
                                        self.phase = .downloadingModel(progress: next, statusText: statusText)
                                    } else {
                                        self.phase = .transcribing(progress: next, statusText: label)
                                    }
                                }
                            }
                        )
                    } catch WhisperEngineError.emptyAudio {
                        tailText = ""
                    }
                    if !tailText.isEmpty {
                        parts.append(tailText)
                    }
                }

                guard !Task.isCancelled else { return }
                let text = TranscriptTextCleaner.clean(parts.joined(separator: " "))

                if text.isEmpty {
                    self.releaseFlockLock()
                    self.hideHUD()
                    return
                }

                self.transcriptStore.copyToClipboard(text)
                self.transcriptStore.add(
                    text: text,
                    durationSeconds: duration,
                    modelVariant: variant
                )

                var didAutoPaste = false
                var needsAccessibility = false

                if targetFlock {
                    let control = self.flockControl
                    let delivered = await Task.detached(priority: .userInitiated) {
                        control.deliverDictation(
                            text: text,
                            paneId: targetPaneId,
                            focus: true,
                            singleLine: true,
                            leadingSpace: false,
                            settleMs: 180
                        )
                    }.value
                    if delivered {
                        self.lockedFlockSession = false
                        self.lockedFlockPaneId = nil
                        didAutoPaste = true
                    } else {
                        self.releaseFlockLock()
                    }
                } else if self.autoPasteEnabled {
                    let restoredFocus = self.restoreExternalFocusIfNeeded()
                    let settleDelay: Duration = restoredFocus ? .milliseconds(120) : .milliseconds(40)
                    let pasteResult = await self.autoPasteService.paste(
                        promptIfUntrusted: true,
                        settleDelay: settleDelay
                    )
                    guard !Task.isCancelled else { return }

                    self.accessibilityTrusted = self.autoPasteService.isAccessibilityTrusted
                    switch pasteResult {
                    case .pasted:
                        didAutoPaste = true
                    case .permissionRequired:
                        needsAccessibility = true
                    case .failed:
                        break
                    }
                }

                self.phase = .copied(
                    preview: text,
                    didAutoPaste: didAutoPaste,
                    needsAccessibility: needsAccessibility
                )
                let dismissDelay: Duration = needsAccessibility ? .milliseconds(2500) : .milliseconds(550)
                self.dismissTask?.cancel()
                self.dismissTask = Task { [weak self] in
                    try? await Task.sleep(for: dismissDelay)
                    guard !Task.isCancelled else { return }
                    self?.hideHUD()
                }
            } catch WhisperEngineError.cancelled {
                self.releaseFlockLock()
                self.hideHUD()
            } catch WhisperEngineError.emptyAudio {
                self.releaseFlockLock()
                self.hideHUD()
            } catch {
                self.releaseFlockLock()
                guard !Task.isCancelled else { return }
                self.showHUD(phase: .error(
                    message: error.localizedDescription,
                    showMicrophoneSettings: false
                ))
            }
        }
    }

    func cancelCurrentSession() {
        if mode == .control {
            exitControlMode()
            return
        }
        dismissTask?.cancel()
        dismissTask = nil
        resetLiveChunks()
        releaseFlockLock()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        audioService.cancelRecording()
        waveformLevels = Array(repeating: 0, count: 64)
        hideHUD()
    }

    func openMicrophonePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Private Helpers

    private var currentProcessingProgress: Double {
        switch phase {
        case .downloadingModel(let p, _), .transcribing(let p, _):
            return p
        default:
            return 0
        }
    }

    private func setupHotKeys() {
        hotKeyManager.onToggle = { [weak self] in
            self?.toggleFromHotKey()
        }
        hotKeyManager.onCancel = { [weak self] in
            self?.cancelCurrentSession()
        }
        _ = hotKeyManager.registerToggleHotKey()
    }

    private func preloadSelectedModel() {
        // Warm the tiny/base Control Mode model first so hands-free voice control is ready in ~1s
        // without blocking behind the 1.5 GB dictation model.
        preloadControlModel()

        let variant = selectedModel.rawValue
        preloadTask?.cancel()
        preloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.whisperEngine.preload(variant: variant) { [weak self] status in
                    Task { @MainActor [weak self] in
                        self?.modelStatus = status
                    }
                }
            } catch {
                // Error status already reflected via onStatus callback.
            }
        }
    }

    private func preloadControlModel() {
        let variant = selectedControlModel.rawValue
        controlPreloadTask?.cancel()
        controlPreloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.whisperEngine.preload(variant: variant, prewarm: true) { [weak self] status in
                    Task { @MainActor [weak self] in
                        self?.controlModelStatus = status
                    }
                }
            } catch {
                // Error status already reflected via onStatus callback.
            }
        }
    }

    private func startLiveChunkLoop() {
        chunkLoopTask?.cancel()
        chunkLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled, self.phase.isRecording else { return }
                guard let chunk = self.audioService.drainCompletedChunk() else { continue }
                let variant = self.selectedModel.rawValue
                let language = self.selectedLanguage.languageCode
                let engine = self.whisperEngine
                let previous = self.pendingChunkTasks.last
                let task = Task<String, Error> { [weak self] in
                    if let previous { _ = try? await previous.value }
                    try Task.checkCancellation()
                    let text: String
                    do {
                        text = try await engine.transcribe(
                            samples: chunk,
                            variant: variant,
                            language: language,
                            onStatus: { [weak self] status in
                                Task { @MainActor [weak self] in
                                    self?.modelStatus = status
                                }
                            },
                            onProgress: { _, _ in }
                        )
                    } catch WhisperEngineError.emptyAudio {
                        text = ""
                    }
                    await MainActor.run { [weak self] in
                        guard let self, self.phase.isRecording else { return }
                        self.completedChunkCount += 1
                    }
                    return text
                }
                self.pendingChunkTasks.append(task)
            }
        }
    }

    private func resetLiveChunks() {
        chunkLoopTask?.cancel()
        chunkLoopTask = nil
        for task in pendingChunkTasks {
            task.cancel()
        }
        pendingChunkTasks.removeAll()
        completedChunkCount = 0
    }

    private func sendFlockStatus(state: String, paneId: String?, message: String?, timeoutSeconds: Int) {
        let control = flockControl
        Task.detached(priority: .userInitiated) {
            control.setDictationStatus(
                state: state,
                paneId: paneId,
                message: message,
                timeoutSeconds: timeoutSeconds
            )
        }
    }

    private func releaseFlockLock() {
        guard lockedFlockSession else { return }
        lockedFlockSession = false
        lockedFlockPaneId = nil
        sendFlockStatus(state: "idle", paneId: nil, message: nil, timeoutSeconds: 10)
    }

    private func showHUD(phase: OverlayPhase) {
        self.phase = phase
        hotKeyManager.setEscapeHotKeyEnabled(mode == .dictation)
        panelController.show(placement: mode == .control ? .topCenter : .center, animated: true) {
            OverlayHUDView(controller: self)
        }
    }

    private func hideHUD() {
        phase = .hidden
        hotKeyManager.setEscapeHotKeyEnabled(false)
        panelController.hide()
    }

    private var isSelfFrontmost: Bool {
        NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    private func captureExternalFrontmostAppIfNeeded() {
        guard let frontmost = NSWorkspace.shared.frontmostApplication,
              frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            return
        }
        lastExternalApplication = frontmost
    }

    private func observeWorkspaceActivation() {
        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != ProcessInfo.processInfo.processIdentifier
            else {
                return
            }
            Task { @MainActor [weak self] in
                self?.lastExternalApplication = app
            }
        }
    }

    private func restoreExternalFocusIfNeeded() -> Bool {
        guard isSelfFrontmost || panelController.isKeyWindow else {
            return false
        }
        guard let target = lastExternalApplication, !target.isTerminated else {
            return false
        }
        return target.activate(options: [])
    }
}
