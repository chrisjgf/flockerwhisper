import Foundation

public enum FlockWorkspaceAction: String, Equatable, Sendable {
    case splitRight = "split_right"
    case splitDown = "split_down"
    case toggleZoom = "toggle_zoom"
    case toggleFloat = "toggle_float"
    case newTab = "new_tab"
    case nextTab = "next_tab"
    case previousTab = "prev_tab"
    case focusLeft = "focus_left"
    case focusRight = "focus_right"
    case focusUp = "focus_up"
    case focusDown = "focus_down"
    case toggleBrowser = "toggle_browser"
    case toggleSidebar = "toggle_sidebar"
    case showFlock = "show_flock"

    public var feedbackLabel: String {
        switch self {
        case .splitRight: return "Split screen"
        case .splitDown: return "Split down"
        case .toggleZoom: return "Toggled zoom"
        case .toggleFloat: return "Toggled float"
        case .newTab: return "New tab"
        case .nextTab: return "Next tab"
        case .previousTab: return "Previous tab"
        case .focusLeft: return "Pane left"
        case .focusRight: return "Pane right"
        case .focusUp: return "Pane up"
        case .focusDown: return "Pane down"
        case .toggleBrowser: return "Toggled browser"
        case .toggleSidebar: return "Toggled sidebar"
        case .showFlock: return "Flock"
        }
    }

    /// Actions that may change which pane is focused in Flock Mac so Control Mode should re-sync pairing.
    public var syncsFocusedPaneAfterAction: Bool {
        switch self {
        case .splitRight, .splitDown, .newTab, .nextTab, .previousTab,
             .focusLeft, .focusRight, .focusUp, .focusDown:
            return true
        case .toggleZoom, .toggleFloat, .toggleBrowser, .toggleSidebar, .showFlock:
            return false
        }
    }
}

public enum FlockVoiceCommand: Equatable, Sendable {
    /// Immediate Flock Mac workspace/layout action (split, zoom, next tab, toggle browser, etc.).
    case workspaceAction(FlockWorkspaceAction)
    /// Two-step pane switch: Flockerwhisper asks for the pane name on the next utterance.
    case promptForPaneSelection
    /// Single-shot pane switch by spoken name (e.g. "go to Security" or "switch to the security pane").
    case switchToPane(query: String, explicitPaneKeyword: Bool)
}

public enum FlockVoiceCommandParser {
    private static let exactActionMap: [String: FlockWorkspaceAction] = [
        // Split screen / split pane
        "split screen": .splitRight,
        "split the screen": .splitRight,
        "split pane": .splitRight,
        "split the pane": .splitRight,
        "split right": .splitRight,
        "split pane right": .splitRight,
        "split screen right": .splitRight,
        "split vertically": .splitRight,
        "vertical split": .splitRight,
        "split down": .splitDown,
        "split pane down": .splitDown,
        "split screen down": .splitDown,
        "split horizontally": .splitDown,
        "horizontal split": .splitDown,
        "split bottom": .splitDown,

        // Zoom & float
        "zoom pane": .toggleZoom,
        "unzoom pane": .toggleZoom,
        "toggle zoom": .toggleZoom,
        "zoom in": .toggleZoom,
        "zoom out": .toggleZoom,
        "maximize pane": .toggleZoom,
        "fullscreen pane": .toggleZoom,
        "full screen pane": .toggleZoom,
        "float pane": .toggleFloat,
        "unfloat pane": .toggleFloat,
        "dock pane": .toggleFloat,
        "toggle float": .toggleFloat,

        // Tabs
        "new tab": .newTab,
        "open new tab": .newTab,
        "open a new tab": .newTab,
        "create new tab": .newTab,
        "create a new tab": .newTab,
        "next tab": .nextTab,
        "go to next tab": .nextTab,
        "switch to next tab": .nextTab,
        "previous tab": .previousTab,
        "prev tab": .previousTab,
        "go to previous tab": .previousTab,
        "switch to previous tab": .previousTab,

        // Directional split focus
        "pane left": .focusLeft,
        "focus left": .focusLeft,
        "focus left pane": .focusLeft,
        "go to left pane": .focusLeft,
        "switch to left pane": .focusLeft,
        "left pane": .focusLeft,
        "pane right": .focusRight,
        "focus right": .focusRight,
        "focus right pane": .focusRight,
        "go to right pane": .focusRight,
        "switch to right pane": .focusRight,
        "right pane": .focusRight,
        "pane up": .focusUp,
        "focus up": .focusUp,
        "top pane": .focusUp,
        "upper pane": .focusUp,
        "pane down": .focusDown,
        "focus down": .focusDown,
        "bottom pane": .focusDown,
        "lower pane": .focusDown,

        // Flock UI panels
        "toggle browser": .toggleBrowser,
        "toggle browser pane": .toggleBrowser,
        "open browser pane": .toggleBrowser,
        "show browser pane": .toggleBrowser,
        "hide browser pane": .toggleBrowser,
        "split browser": .toggleBrowser,
        "toggle sidebar": .toggleSidebar,
        "show sidebar": .toggleSidebar,
        "hide sidebar": .toggleSidebar,
        "show flock": .showFlock,
        "focus flock": .showFlock,
        "open flock": .showFlock,
        "bring up flock": .showFlock,
        "switch to flock": .showFlock,
    ]

    private static let twoStepPaneTriggers: Set<String> = [
        "go to a different pane",
        "go to different pane",
        "go to another pane",
        "switch to a different pane",
        "switch to different pane",
        "switch to another pane",
        "switch pane",
        "switch panes",
        "change pane",
        "change panes",
        "different pane",
        "another pane",
        "pick a pane",
        "select a pane",
        "choose a pane",
        "go to a different tab",
        "go to another tab",
        "switch to a different tab",
        "switch to another tab",
        "switch tab",
        "change tab",
        "different tab",
    ]

    private static let explicitSwitchPrefixes: [String] = [
        "go to the pane ",
        "go to pane ",
        "switch to the pane ",
        "switch to pane ",
        "switch pane to ",
        "change pane to ",
        "focus pane ",
        "focus the pane ",
        "open pane ",
        "open the pane ",
        "pair with ",
        "pair to ",
        "pair with pane ",
        "go to the tab ",
        "go to tab ",
        "switch to the tab ",
        "switch to tab ",
        "jump to pane ",
        "jump to tab ",
    ]

    private static let generalSwitchPrefixes: [String] = [
        "go to ",
        "switch to ",
        "jump to ",
        "focus ",
        "focus on ",
    ]

    /// Parses a spoken utterance into a native Flock voice command when applicable.
    /// Returns `nil` for general MacBook / agent prompts so they relay straight to the paired pane.
    public static func parse(_ rawText: String) -> FlockVoiceCommand? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Keep raw check for URL-like strings ("go to github.com") before stripping punctuation.
        let lowerRaw = trimmed.lowercased()
        let looksLikeURL = lowerRaw.contains("http://")
            || lowerRaw.contains("https://")
            || lowerRaw.contains("www.")
            || lowerRaw.contains(".com")
            || lowerRaw.contains(".io")
            || lowerRaw.contains(".org")
            || lowerRaw.contains(".net")
            || lowerRaw.contains(".dev")
            || lowerRaw.contains(".co")
            || lowerRaw.contains(" dot com")
            || lowerRaw.contains(" dot io")
            || lowerRaw.contains(" dot org")

        let normalized = normalize(trimmed)
        guard !normalized.isEmpty else { return nil }

        // Strip optional polite / leading wake fillers ("flock split screen", "hey flock ...", "please ...")
        let stripped = stripLeadingFillers(normalized)

        if let action = exactActionMap[stripped] {
            return .workspaceAction(action)
        }

        if twoStepPaneTriggers.contains(stripped) {
            return .promptForPaneSelection
        }

        // Explicit pane/tab switch prefixes ("switch pane to security", "pair with swap")
        for prefix in explicitSwitchPrefixes {
            if stripped.hasPrefix(prefix) {
                let query = cleanPaneQuery(String(stripped.dropFirst(prefix.count)))
                if !query.isEmpty {
                    return .switchToPane(query: query, explicitPaneKeyword: true)
                }
            }
        }

        // Trailing explicit pane/tab keyword ("go to the security pane", "switch to swap tab", "open security pane")
        for suffix in [" pane", " tab", " workspace", " space"] {
            if stripped.hasSuffix(suffix) {
                var body = String(stripped.dropLast(suffix.count))
                for prefix in ["go to ", "switch to ", "jump to ", "focus ", "focus on ", "open ", "show "] {
                    if body.hasPrefix(prefix) {
                        body = String(body.dropFirst(prefix.count))
                        break
                    }
                }
                let query = cleanPaneQuery(body)
                if !query.isEmpty && !["a different", "different", "another", "other", "new"].contains(query) {
                    return .switchToPane(query: query, explicitPaneKeyword: true)
                }
            }
        }

        // General single-shot navigation ("go to security", "switch to swap"):
        // Only dispatched if the target matches a live Flock pane and does not look like a URL.
        if !looksLikeURL {
            for prefix in generalSwitchPrefixes {
                if stripped.hasPrefix(prefix) {
                    let query = cleanPaneQuery(String(stripped.dropFirst(prefix.count)))
                    // Keep short pane-like queries (1-4 words) eligible for live-pane matching.
                    let wordCount = query.split(separator: " ").count
                    if !query.isEmpty && wordCount <= 4 {
                        return .switchToPane(query: query, explicitPaneKeyword: false)
                    }
                }
            }
        }

        return nil
    }

    public static func cleanPaneQuery(_ raw: String) -> String {
        let stopWords: Set<String> = ["the", "a", "an", "my", "pane", "tab", "space", "workspace", "called", "named"]
        let tokens = normalize(raw)
            .split(separator: " ")
            .map(String.init)
            .filter { !stopWords.contains($0) }
        return tokens.joined(separator: " ")
    }

    public static func normalize(_ text: String) -> String {
        text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func stripLeadingFillers(_ normalized: String) -> String {
        var current = normalized
        let prefixes = ["hey flock ", "flock ", "please ", "can you ", "could you "]
        var changed = true
        while changed {
            changed = false
            for p in prefixes where current.hasPrefix(p) {
                current = String(current.dropFirst(p.count))
                changed = true
            }
        }
        return current
    }
}

public enum ControlPaneMatcher {
    /// Fuzzy-matches a spoken pane query (e.g. "Security") against all discovered Flock / Herdr panes.
    /// Returns `nil` when no candidate meets the confidence threshold so non-pane commands fall through cleanly.
    public static func bestMatch(
        for rawQuery: String,
        in panes: [ControlPaneTarget],
        minimumScore: Int = 55
    ) -> ControlPaneTarget? {
        let query = FlockVoiceCommandParser.cleanPaneQuery(rawQuery)
        guard !query.isEmpty, !panes.isEmpty else { return nil }

        let queryTokens = query.split(separator: " ").map(String.init)
        var bestPane: ControlPaneTarget?
        var bestScore = 0

        for pane in panes {
            let score = matchScore(query: query, queryTokens: queryTokens, pane: pane)
            if score > bestScore {
                bestScore = score
                bestPane = pane
            }
        }

        guard bestScore >= minimumScore else { return nil }
        return bestPane
    }

    private static func matchScore(
        query: String,
        queryTokens: [String],
        pane: ControlPaneTarget
    ) -> Int {
        let title = FlockVoiceCommandParser.normalize(pane.displayName)
        let subtitle = FlockVoiceCommandParser.normalize(pane.subtitle)
        let agent = FlockVoiceCommandParser.normalize(pane.agentKind)
        let combined = [title, subtitle, agent].filter { !$0.isEmpty }.joined(separator: " ")

        let titleTokens = title.split(separator: " ").map(String.init)
        let subtitleTokens = subtitle.split(separator: " ").map(String.init)

        // 1. Exact title match
        if title == query {
            return 100
        }

        // 2. Title starts with query or contains query as a whole token (e.g. "security" in "tgbp security")
        if title.hasPrefix(query) {
            return 92
        }
        if titleTokens.contains(query) {
            return 90
        }

        // 3. All query tokens match title tokens (exact or prefix)
        if !queryTokens.isEmpty && queryTokens.allSatisfy({ qt in
            titleTokens.contains(where: { $0 == qt || $0.hasPrefix(qt) })
        }) {
            return 84
        }

        // 4. Exact/token match against subtitle (workspace / host name) or agent kind
        if subtitle == query || subtitleTokens.contains(query) {
            return 74
        }
        if !queryTokens.isEmpty && queryTokens.allSatisfy({ qt in
            combined.split(separator: " ").map(String.init).contains(where: { $0 == qt || $0.hasPrefix(qt) })
        }) {
            return 70
        }

        // 5. Substring match on title
        if query.count >= 3 && title.contains(query) {
            return 66
        }

        // 6. Mild typo / STT homophone tolerance (Levenshtein distance <= 1 for 5+ char words, <= 2 for 8+ char words)
        if queryTokens.count == 1 && query.count >= 5 {
            let maxDist = query.count >= 8 ? 2 : 1
            for token in titleTokens where abs(token.count - query.count) <= maxDist {
                if levenshteinDistance(query, token) <= maxDist {
                    return 60
                }
            }
            for token in subtitleTokens where abs(token.count - query.count) <= maxDist {
                if levenshteinDistance(query, token) <= maxDist {
                    return 56
                }
            }
        }

        return 0
    }

    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }

        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)

        for i in 1...aChars.count {
            curr[0] = i
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }
}
