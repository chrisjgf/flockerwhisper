import AppKit
import SwiftUI

enum OverlayPlacement: Equatable {
    case center
    case topCenter
}

private final class FloatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayPanelController {
    private var panel: FloatingHUDPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var currentPlacement: OverlayPlacement = .center

    func show<Content: View>(
        placement: OverlayPlacement = .center,
        animated: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        let wrapped = AnyView(content())
        let placementChanged = (currentPlacement != placement)
        currentPlacement = placement

        if let existingPanel = panel, let existingHosting = hostingView {
            existingHosting.rootView = wrapped
            positionPanel(
                existingPanel,
                hostingView: existingHosting,
                placement: placement,
                animateFrame: animated && existingPanel.isVisible && placementChanged
            )
            // Re-measure on the next run-loop pass so SwiftUI layout updates (e.g. mode switches)
            // never leave the panel clamped to a narrower previous width.
            DispatchQueue.main.async { [weak self] in
                guard let self, let panel = self.panel, let hosting = self.hostingView, panel.isVisible else { return }
                self.positionPanel(panel, hostingView: hosting, placement: self.currentPlacement, animateFrame: false)
            }
            if !existingPanel.isVisible {
                existingPanel.alphaValue = 0
                existingPanel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.14
                    existingPanel.animator().alphaValue = 1
                }
            }
            return
        }

        let hosting = NSHostingView(rootView: wrapped)
        hosting.sizingOptions = [.intrinsicContentSize]
        let size = hosting.fittingSize

        let panel = FloatingHUDPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // Shadow rendered inside SwiftUI so rounded corners stay crisp
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.contentView = hosting
        panel.alphaValue = 0

        self.panel = panel
        self.hostingView = hosting

        positionPanel(panel, hostingView: hosting, placement: placement, animateFrame: false)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
    }

    var isKeyWindow: Bool {
        panel?.isKeyWindow ?? false
    }

    func updateLayout(placement: OverlayPlacement? = nil, animated: Bool = false) {
        guard let panel, let hostingView else { return }
        if let placement {
            currentPlacement = placement
        }
        positionPanel(panel, hostingView: hostingView, placement: currentPlacement, animateFrame: animated)
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak panel] in
            Task { @MainActor in
                panel?.orderOut(nil)
            }
        })
    }

    private func positionPanel(
        _ panel: NSPanel,
        hostingView: NSHostingView<AnyView>,
        placement: OverlayPlacement,
        animateFrame: Bool
    ) {
        hostingView.layoutSubtreeIfNeeded()
        let targetSize = hostingView.fittingSize
        let screen = Self.activeScreen()
        let visibleFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let origin: NSPoint
        switch placement {
        case .center:
            origin = NSPoint(
                x: round(visibleFrame.midX - targetSize.width / 2),
                y: round(visibleFrame.midY - targetSize.height / 2)
            )
        case .topCenter:
            // Pin cleanly just under the menu bar at the top center of the active screen.
            origin = NSPoint(
                x: round(visibleFrame.midX - targetSize.width / 2),
                y: round(visibleFrame.maxY - targetSize.height - 2)
            )
        }

        let targetFrame = NSRect(origin: origin, size: targetSize)
        if animateFrame {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private static func activeScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) } ?? NSScreen.main
    }
}
