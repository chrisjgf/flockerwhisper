import FlockerwhisperCore
import SwiftUI

struct OverlayHUDView: View {
    let controller: AppController

    @State private var isHoveringCollapse = false

    var body: some View {
        Group {
            if controller.mode == .control {
                ControlBarHUDView(controller: controller)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
            } else if controller.isCompactHUD {
                compactHUD
                    .padding(24) // Room for floating shadow inside transparent NSPanel
            } else {
                standardHUD
                    .padding(24) // Room for floating shadow inside transparent NSPanel
            }
        }
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: controller.mode)
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: controller.isCompactHUD)
        .animation(.easeInOut(duration: 0.16), value: controller.phase)
        .onChange(of: controller.controlCoordinator.phase) { _, _ in
            controller.relayoutOverlayIfNeeded()
        }
        .onChange(of: controller.controlCoordinator.pairedPane?.id) { _, _ in
            controller.relayoutOverlayIfNeeded()
        }
    }

    // MARK: - Standard HUD (matches design reference)

    private var standardHUD: some View {
        ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                // Upper display area: live waveform dots, progress bar, copied state, or error
                upperContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
                    .padding(.bottom, 12)

                // Recessed bottom control pill
                bottomControlBar
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }

            // Top-right collapse icon
            Button {
                controller.toggleCompactHUD()
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(isHoveringCollapse ? 0.78 : 0.34))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringCollapse = $0 }
            .help("Compact view")
            .padding(.top, 10)
            .padding(.trailing, 12)
        }
        .frame(width: 580, height: 172)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 23 / 255, green: 23 / 255, blue: 24 / 255))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 22, x: 0, y: 12)
    }

    // MARK: - Compact Pill Mode

    private var compactHUD: some View {
        HStack(spacing: 12) {
            leadingStatusIcon

            switch controller.phase {
            case .recording:
                WaveformDotsView(levels: Array(controller.waveformLevels.suffix(24)), maxHeight: 24)
                    .frame(width: 150)
            case .downloadingModel(let progress, _), .transcribing(let progress, _):
                progressTrack(progress: progress)
                    .frame(width: 150)
            case .copied(_, let didAutoPaste, _):
                Text(didAutoPaste ? "Pasted" : "Copied to clipboard")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 150, alignment: .leading)
            case .error(let message, _):
                Text(message)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.red.opacity(0.9))
                    .lineLimit(1)
                    .frame(width: 150, alignment: .leading)
            case .hidden:
                EmptyView()
            }

            if controller.phase.isRecording {
                Button {
                    controller.stopAndTranscribe()
                } label: {
                    HStack(spacing: 5) {
                        KeycapView(label: "⌥")
                        KeycapView(label: "Space")
                    }
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            Button {
                controller.cancelCurrentSession()
            } label: {
                KeycapView(label: "esc")
            }
            .buttonStyle(.plain)
            .fixedSize()

            Button {
                controller.switchToControlMode()
            } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color(red: 0.42, green: 0.82, blue: 1.0))
                    .frame(width: 26, height: 26)
                    .background(
                        Circle()
                            .fill(Color(red: 0.35, green: 0.72, blue: 1.0).opacity(0.16))
                    )
            }
            .buttonStyle(.plain)
            .help("Switch to Control Mode")

            Button {
                controller.toggleCompactHUD()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Expand view")
        }
        .padding(.horizontal, 16)
        .frame(height: 54)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 20 / 255, green: 20 / 255, blue: 21 / 255))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.5), radius: 18, x: 0, y: 10)
    }

    // MARK: - Upper Content States

    @ViewBuilder
    private var upperContent: some View {
        switch controller.phase {
        case .recording:
            WaveformDotsView(levels: controller.waveformLevels, maxHeight: 46)

        case .downloadingModel(let progress, let statusText),
             .transcribing(let progress, let statusText):
            VStack(spacing: 12) {
                HStack {
                    Text(statusText)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.76))
                    Spacer()
                    Text("\(Int((max(0, min(1, progress)) * 100).rounded()))%")
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.56))
                }

                progressTrack(progress: progress)
            }

        case .copied(let preview, let didAutoPaste, let needsAccessibility):
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.32, green: 0.85, blue: 0.52))
                    Text(didAutoPaste ? "Pasted" : "Copied to clipboard")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.92))
                    Spacer()
                    if needsAccessibility {
                        Button("Enable Auto-Paste") {
                            controller.requestAccessibilityAndOpenSettings()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                if !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.56))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                progressTrack(progress: 1.0, tint: Color(red: 0.32, green: 0.85, blue: 0.52))
            }

        case .error(let message, let showMicrophoneSettings):
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.orange.opacity(0.9))

                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.84))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if showMicrophoneSettings {
                    Button("Open Settings") {
                        controller.openMicrophonePrivacySettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

        case .hidden:
            EmptyView()
        }
    }

    private func progressTrack(progress: Double, tint: Color = .white) -> some View {
        let clamped = max(0.03, min(1.0, progress))
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.11))

                Capsule(style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.75), tint.opacity(0.98)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(12, geo.size.width * clamped))
                    .animation(.easeOut(duration: 0.18), value: clamped)
            }
        }
        .frame(height: 6)
    }

    // MARK: - Bottom Recessed Pill Bar

    private var bottomControlBar: some View {
        HStack(spacing: 12) {
            // Left: Compact mode switcher (Voice | Control) with live status icon
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    leadingStatusIcon

                    Text(shortModeStatusTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.10))
                )

                Button {
                    controller.switchToControlMode()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Control")
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(Color(red: 0.54, green: 0.85, blue: 1.0))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color(red: 0.32, green: 0.68, blue: 1.0).opacity(0.16))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(Color(red: 0.45, green: 0.80, blue: 1.0).opacity(0.32), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Switch to hands-free Control Mode paired with a Herdr / Flock pane")
            }
            .fixedSize()

            Spacer(minLength: 8)

            // Right: Action hints with macOS keycaps
            HStack(spacing: 12) {
                if controller.phase.isRecording {
                    Button {
                        controller.stopAndTranscribe()
                    } label: {
                        HStack(spacing: 6) {
                            Text("Stop")
                                .font(.system(size: 13.5, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.56))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            KeycapView(label: "⌥")
                            KeycapView(label: "Space")
                        }
                        .fixedSize()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }

                Button {
                    controller.cancelCurrentSession()
                } label: {
                    HStack(spacing: 6) {
                        Text(cancelTitle)
                            .font(.system(size: 13.5, weight: .regular))
                            .foregroundStyle(Color.white.opacity(0.56))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        KeycapView(label: "esc")
                    }
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
            .fixedSize()
            .layoutPriority(2)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 15 / 255, green: 15 / 255, blue: 16 / 255))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.05), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var leadingStatusIcon: some View {
        switch controller.phase {
        case .recording:
            Image(systemName: "mic")
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.54))
        case .downloadingModel, .transcribing:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.8)
                .tint(.white.opacity(0.7))
        case .copied:
            Image(systemName: "checkmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(red: 0.32, green: 0.85, blue: 0.52))
        case .error:
            Image(systemName: "mic.slash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.orange.opacity(0.85))
        case .hidden:
            Image(systemName: "mic")
                .font(.system(size: 15.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.54))
        }
    }

    private var shortModeStatusTitle: String {
        switch controller.phase {
        case .downloadingModel:
            return "Downloading"
        case .transcribing:
            return "Transcribing"
        default:
            return "Dictate"
        }
    }

    private var cancelTitle: String {
        if case .error = controller.phase {
            return "Close"
        }
        return "Cancel"
    }
}
