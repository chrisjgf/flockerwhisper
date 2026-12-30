import Foundation

public enum AppMode: String, Equatable, Sendable {
    case dictation
    case control
}

public enum ControlPaneSource: String, Codable, Equatable, Sendable {
    case flockLocal = "flock-local"
    case flockRemote = "flock-remote"
    case directHerdr = "direct-herdr"

    public var badgeLabel: String {
        switch self {
        case .flockLocal:
            return "Flock Local"
        case .flockRemote:
            return "Flock Remote"
        case .directHerdr:
            return "Local Herdr"
        }
    }
}

public enum ControlPaneStatus: String, Codable, Equatable, Sendable {
    case idle
    case working
    case blocked
    case done
    case unknown

    public init(rawStatus: String?) {
        let normalized = (rawStatus ?? "unknown").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = ControlPaneStatus(rawValue: normalized) ?? .unknown
    }

    public var isWorking: Bool {
        self == .working
    }

    public var isSettled: Bool {
        switch self {
        case .idle, .done, .blocked:
            return true
        case .working, .unknown:
            return false
        }
    }
}

public struct ControlPaneTarget: Identifiable, Equatable, Hashable, Sendable {
    /// Namespaced unique identifier across bridges (`flock::...` or `herdr::...`).
    public let id: String
    /// Raw pane ID understood by the owning bridge (`local::<uuid>`, `remote::<host>::<pane>`, or `w1:p1`).
    public let backendPaneId: String
    public let source: ControlPaneSource
    public let title: String
    public let subtitle: String
    public let agentKind: String
    public let status: ControlPaneStatus
    public let isFocused: Bool
    public let isLocal: Bool
    public let cwd: String?
    public let outputFingerprint: String?
    public let lastLine: String?

    public init(
        id: String,
        backendPaneId: String,
        source: ControlPaneSource,
        title: String,
        subtitle: String,
        agentKind: String,
        status: ControlPaneStatus,
        isFocused: Bool,
        isLocal: Bool,
        cwd: String? = nil,
        outputFingerprint: String? = nil,
        lastLine: String? = nil
    ) {
        self.id = id
        self.backendPaneId = backendPaneId
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.agentKind = agentKind
        self.status = status
        self.isFocused = isFocused
        self.isLocal = isLocal
        self.cwd = cwd
        self.outputFingerprint = outputFingerprint
        self.lastLine = lastLine
    }

    public var isAgent: Bool {
        let k = agentKind.lowercased()
        return !k.isEmpty && k != "shell"
    }

    public var displayName: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? backendPaneId : trimmed
    }
}

public enum ControlPhase: Equatable, Sendable {
    case pairing
    case listening(isSpeaking: Bool, queuedCount: Int, lastTranscript: String?)
    case awaitingPaneSelection(isSpeaking: Bool)
    case actionFeedback(message: String)
    case muted(lastTranscript: String?)
    case transcribing(queuedCount: Int)
    case sending(prompt: String, queuedCount: Int)
    case waitingForPane(prompt: String, paneStatus: ControlPaneStatus, isSpeaking: Bool, queuedCount: Int)
    case cancelled
    case noPaneAvailable(message: String)
    case error(message: String)

    public var isListening: Bool {
        if case .listening = self { return true }
        return false
    }

    public var isAwaitingPaneSelection: Bool {
        if case .awaitingPaneSelection = self { return true }
        return false
    }

    public var isWaitingForPane: Bool {
        if case .waitingForPane = self { return true }
        return false
    }

    public var isMuted: Bool {
        if case .muted = self { return true }
        return false
    }
}

public enum ControlPaneAutoPairer {
    /// Auto-pair selection rule:
    /// 1. Last paired pane ID if still live.
    /// 2. Currently focused pane (explicit `focusedId` or `isFocused == true`).
    /// 3. First active agent pane (preferring local panes).
    /// 4. First available pane.
    public static func selectPane(
        from panes: [ControlPaneTarget],
        lastPairedId: String?,
        focusedId: String?
    ) -> ControlPaneTarget? {
        guard !panes.isEmpty else { return nil }

        if let lastPairedId,
           let remembered = panes.first(where: { $0.id == lastPairedId }) {
            return remembered
        }

        if let focusedId,
           let focused = panes.first(where: { $0.id == focusedId }) {
            return focused
        }

        if let focused = panes.first(where: \.isFocused) {
            return focused
        }

        if let localAgent = panes.first(where: { $0.isLocal && $0.isAgent }) {
            return localAgent
        }

        if let anyAgent = panes.first(where: \.isAgent) {
            return anyAgent
        }

        return panes.first
    }
}

public enum ControlCancelPhraseDetector {
    private static let cancelPhrases: Set<String> = [
        "stop",
        "cancel",
        "abort",
        "halt",
        "never mind",
        "nevermind",
        "stop that",
        "cancel that",
        "abort that",
        "never mind that",
        "stop it",
        "stop please",
        "cancel please",
        "cancel action",
        "stop action",
        "cancel the action",
        "stop the action",
        "cancel current action",
        "stop current action",
    ]

    /// Returns `true` when an utterance is an explicit stop/cancel command meant to interrupt
    /// the active pane action rather than queue a new prompt.
    public static func isPureCancelCommand(_ text: String) -> Bool {
        let normalized = text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !normalized.isEmpty else { return true }
        return cancelPhrases.contains(normalized)
    }
}

public enum ControlPromptFormatter {
    /// Compact priming header prepended once per paired agent pane per Control Mode session
    /// so the agent knows it is driving this MacBook over a live continuous voice loop and acts snappily.
    public static let macControlContextPreamble = """
    [Voice Control Mode: You are paired with a continuous hands-free voice controller driving Chris's MacBook. Execute macOS actions directly in a single fast command (locally with open -a / open <url> / osascript / shell, or via ssh macbook if running on a remote host) without exploratory loops or unnecessary follow-ups. Keep replies to one brief confirmation line so the turn finishes immediately; for irreversible external sends (messages/emails) or destructive actions, draft or open first and confirm briefly unless explicitly told to send now. Inputs come from fast local speech-to-text, so infer obvious intent cleanly from minor homophones.]
    """

    public static func formatPrompt(
        _ spokenCommand: String,
        target: ControlPaneTarget,
        needsContextPreamble: Bool
    ) -> String {
        let trimmed = spokenCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needsContextPreamble, target.isAgent, !trimmed.isEmpty else {
            return trimmed
        }
        return "\(macControlContextPreamble)\n\n\(trimmed)"
    }
}
