import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

public enum AutoPasteResult: Equatable, Sendable {
    case pasted
    case permissionRequired
    case failed
}

/// Synthesizes a system-wide `⌘V` keystroke to paste the current clipboard text
/// into the focused text input of the active macOS application.
@MainActor
public final class AutoPasteService {
    public typealias TrustCheck = @MainActor () -> Bool
    public typealias KeyEventPoster = @MainActor () async -> Bool

    private let checkAccessibilityTrust: TrustCheck
    private let promptAccessibilityTrust: TrustCheck
    private let postPasteShortcut: KeyEventPoster
    private var hasPromptedForAccessibility = false

    public init(
        checkAccessibilityTrust: TrustCheck? = nil,
        promptAccessibilityTrust: TrustCheck? = nil,
        postPasteShortcut: KeyEventPoster? = nil
    ) {
        self.checkAccessibilityTrust = checkAccessibilityTrust ?? {
            AXIsProcessTrusted()
        }
        self.promptAccessibilityTrust = promptAccessibilityTrust ?? {
            let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptKey: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        self.postPasteShortcut = postPasteShortcut ?? {
            await Self.synthesizeCommandV()
        }
    }

    public var isAccessibilityTrusted: Bool {
        checkAccessibilityTrust()
    }

    @discardableResult
    public func requestAccessibilityPermission() -> Bool {
        hasPromptedForAccessibility = true
        return promptAccessibilityTrust()
    }

    public func openAccessibilityPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Attempts to paste into the currently focused input via `⌘V`.
    /// Callers should write the desired text to `NSPasteboard.general` first.
    public func paste(
        promptIfUntrusted: Bool = true,
        settleDelay: Duration = .milliseconds(40)
    ) async -> AutoPasteResult {
        guard isAccessibilityTrusted else {
            if promptIfUntrusted && !hasPromptedForAccessibility {
                hasPromptedForAccessibility = true
                if promptAccessibilityTrust() {
                    return await performPaste(settleDelay: settleDelay)
                }
            }
            return .permissionRequired
        }

        return await performPaste(settleDelay: settleDelay)
    }

    private func performPaste(settleDelay: Duration) async -> AutoPasteResult {
        if settleDelay > .zero {
            try? await Task.sleep(for: settleDelay)
        }
        guard !Task.isCancelled else { return .failed }
        return await postPasteShortcut() ? .pasted : .failed
    }

    private static func synthesizeCommandV() async -> Bool {
        // Use a private event source so physically held modifiers (e.g. Option from ⌥ Space)
        // cannot bleed into the synthetic ⌘V chord.
        guard let source = CGEventSource(stateID: .privateState),
              let keyDown = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_V),
                  keyDown: true
              ),
              let keyUp = CGEvent(
                  keyboardEventSource: source,
                  virtualKey: CGKeyCode(kVK_ANSI_V),
                  keyDown: false
              )
        else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(10))
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}
