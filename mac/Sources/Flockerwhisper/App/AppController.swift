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
    private static let autoPasteDefaultsKey = "Flockerwhisper.autoPasteEnabled"

    let transcriptStore: TranscriptStore
    let controlCoordinator: ControlSessionCoordinator
    private let audioService: AudioCaptureService
    private let whisperEngine: WhisperEngine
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
    var launchAtLogin: Bool = false
    var autoPasteEnabled: Bool = true
    var accessibilityTrusted: Bool = false

    private var transcriptionTask: Task<Void, Never>?
    private var progressAnimationTask: Task<Void, Never>?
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
        progressAnimationTask?.cancel()
        progressAnimationTask = nil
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
        progressAnimationTask?.cancel()
        progressAnimationTask = nil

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

            self.waveformLevels = Array(repeating: 0, count: 64)
            self.showHUD(phase: .recording(startedAt: Date()))

            do {
                try self.audioService.startRecording { [weak self] levels in
                    Task { @MainActor [weak self] in
                        guard let self, self.phase.isRecording else { return }
                        self.waveformLevels = levels
                    }
                }
            } catch {
                self.showHUD(phase: .error(
                    message: error.localizedDescription,
                    showMicrophoneSettings: false
                ))
            }
        }
    }

    func stopAndTranscribe() {
        guard case .recording = phase else { return }

        let (samples, duration) = audioService.stopRecording()
        waveformLevels = Array(repeating: 0, count: 64)

        guard samples.count > 1600 else {
            hideHUD()
            return
        }

        let variant = selectedModel.rawValue
        showHUD(phase: .transcribing(progress: 0.08, statusText: "Analysing audio…"))
        startSmoothProgressTicker()

        transcriptionTask?.cancel()
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let text = try await self.whisperEngine.transcribe(
                    samples: samples,
                    variant: variant,
                    onStatus: { [weak self] status in
                        Task { @MainActor [weak self] in
                            self?.modelStatus = status
                        }
                    },
                    onProgress: { [weak self] progress, statusText in
                        Task { @MainActor [weak self] in
                            guard let self, self.phase.isProcessing else { return }
                            let current = self.currentProcessingProgress
                            let next = max(current, progress)
                            if case .downloading = self.modelStatus {
                                self.phase = .downloadingModel(progress: next, statusText: statusText)
                            } else {
                                self.phase = .transcribing(progress: next, statusText: statusText)
                            }
                        }
                    }
                )

                self.progressAnimationTask?.cancel()
                self.progressAnimationTask = nil

                guard !Task.isCancelled else { return }

                if text.isEmpty {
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

                if self.autoPasteEnabled {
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
                self.progressAnimationTask?.cancel()
                self.hideHUD()
            } catch WhisperEngineError.emptyAudio {
                self.progressAnimationTask?.cancel()
                self.hideHUD()
            } catch {
                self.progressAnimationTask?.cancel()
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
        progressAnimationTask?.cancel()
        progressAnimationTask = nil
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

    private func startSmoothProgressTicker() {
        progressAnimationTask?.cancel()
        progressAnimationTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(90))
                guard let self, !Task.isCancelled else { return }
                switch self.phase {
                case .transcribing(let progress, let status):
                    if progress < 0.88 {
                        let step = max(0.015, (0.88 - progress) * 0.14)
                        self.phase = .transcribing(progress: min(0.88, progress + step), statusText: status)
                    }
                default:
                    break
                }
            }
        }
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
