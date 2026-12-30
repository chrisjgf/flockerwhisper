import FlockerwhisperCore
import SwiftUI

/// Compact top-of-screen bar displayed during continuous Control Mode.
struct ControlBarHUDView: View {
    let controller: AppController

    private var coordinator: ControlSessionCoordinator {
        controller.controlCoordinator
    }

    var body: some View {
        HStack(spacing: 11) {
            panePickerPill

            dividerPipe

            liveCenterContent

            dividerPipe

            trailingActionButtons
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 20 / 255, green: 20 / 255, blue: 22 / 255))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(borderAccentColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.48), radius: 16, x: 0, y: 8)
    }

    // MARK: - Pane Selector Pill

    private var panePickerPill: some View {
        Menu {
            if coordinator.availablePanes.isEmpty {
                Text("No Flock or Herdr panes detected")
            } else {
                let localPanes = coordinator.availablePanes.filter { $0.source == .flockLocal }
                let remotePanes = coordinator.availablePanes.filter { $0.source == .flockRemote }
                let herdrPanes = coordinator.availablePanes.filter { $0.source == .directHerdr }

                if !localPanes.isEmpty {
                    Section("Flock · Local") {
                        ForEach(localPanes) { pane in
                            paneMenuButton(pane)
                        }
                    }
                }
                if !remotePanes.isEmpty {
                    Section("Flock · Remote Herdr") {
                        ForEach(remotePanes) { pane in
                            paneMenuButton(pane)
                        }
                    }
                }
                if !herdrPanes.isEmpty {
                    Section("Local Herdr") {
                        ForEach(herdrPanes) { pane in
                            paneMenuButton(pane)
                        }
                    }
                }
            }

            Divider()

            if coordinator.pairedPane != nil {
                Button("Show Pane") {
                    coordinator.focusPairedPane()
                }
                Button("Re-send Mac Context on Next Command") {
                    coordinator.resetContextPrimingForPairedPane()
                }
            }

            Menu("Control Model (\(controller.selectedControlModel.displayName))") {
                ForEach(WhisperModelOption.fastControlOptions) { option in
                    Button {
                        controller.selectControlModel(option)
                    } label: {
                        HStack {
                            Text(option.displayName)
                            if controller.selectedControlModel == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Button("Refresh Panes") {
                Task {
                    await coordinator.refreshPanesAndAutoPair()
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(pairedStatusDotColor)
                    .frame(width: 7, height: 7)

                Text(pairedPaneLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .frame(maxWidth: 136, alignment: .leading)

                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.45))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Choose paired Herdr / Flock pane")
    }

    private func paneMenuButton(_ pane: ControlPaneTarget) -> some View {
        Button {
            coordinator.selectPane(pane)
        } label: {
            HStack {
                let agentTag = pane.isAgent ? "[\(pane.agentKind)] " : ""
                let statusTag = pane.status == .working ? " · working" : (pane.status == .blocked ? " · needs input" : "")
                Text("\(agentTag)\(pane.displayName) — \(pane.subtitle)\(statusTag)")
                if coordinator.pairedPane?.id == pane.id {
                    Image(systemName: "checkmark")
                }
            }
        }
    }

    // MARK: - Live Center Status + Waveform

    @ViewBuilder
    private var liveCenterContent: some View {
        switch coordinator.phase {
        case .pairing:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .tint(.white.opacity(0.75))
                Text("Pairing pane…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
            }
            .frame(minWidth: 190, alignment: .leading)

        case .listening(let isSpeaking, let queuedCount, let lastTranscript):
            HStack(spacing: 10) {
                WaveformDotsView(
                    levels: Array(controller.waveformLevels.suffix(22)),
                    maxHeight: 22,
                    tint: isSpeaking
                        ? Color(red: 0.34, green: 0.88, blue: 0.62)
                        : Color.white
                )
                .frame(width: 112)

                VStack(alignment: .leading, spacing: 1) {
                    Text(listeningTitle(isSpeaking: isSpeaking, queuedCount: queuedCount))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(listeningTitleColor(isSpeaking: isSpeaking))
                        .lineLimit(1)

                    if let subtitle = listeningSubtitle(isSpeaking: isSpeaking, lastTranscript: lastTranscript) {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.46))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(minWidth: 120, maxWidth: 210, alignment: .leading)
            }

        case .awaitingPaneSelection(let isSpeaking):
            HStack(spacing: 10) {
                WaveformDotsView(
                    levels: Array(controller.waveformLevels.suffix(22)),
                    maxHeight: 22,
                    tint: isSpeaking ? Color(red: 0.72, green: 0.56, blue: 1.0) : Color(red: 0.52, green: 0.84, blue: 1.0)
                )
                .frame(width: 112)

                VStack(alignment: .leading, spacing: 1) {
                    Text(isSpeaking ? "Hearing pane name…" : "Which pane?")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.76, green: 0.64, blue: 1.0))
                        .lineLimit(1)

                    Text("Say a pane name (or Cancel)")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .lineLimit(1)
                }
                .frame(minWidth: 150, maxWidth: 220, alignment: .leading)
            }

        case .actionFeedback(let message):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(red: 0.34, green: 0.88, blue: 0.62))
                Text(message)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 180, maxWidth: 260, alignment: .leading)

        case .muted(let lastTranscript):
            HStack(spacing: 8) {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.5))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Paused")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.72))
                    if let lastTranscript, !lastTranscript.isEmpty {
                        Text(lastTranscript)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.42))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(minWidth: 180, maxWidth: 240, alignment: .leading)

        case .transcribing(let queuedCount):
            HStack(spacing: 8) {
                if coordinator.isUserSpeaking {
                    WaveformDotsView(
                        levels: Array(controller.waveformLevels.suffix(14)),
                        maxHeight: 18,
                        tint: Color(red: 0.34, green: 0.88, blue: 0.62)
                    )
                    .frame(width: 68)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                        .tint(.white.opacity(0.8))
                }
                Text(transcribingLabel(queuedCount: queuedCount, isSpeaking: coordinator.isUserSpeaking))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(coordinator.isUserSpeaking ? Color(red: 0.42, green: 0.92, blue: 0.66) : Color.white.opacity(0.82))
                    .lineLimit(1)
            }
            .frame(minWidth: 190, alignment: .leading)

        case .sending(let prompt, let queuedCount):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .tint(Color(red: 0.38, green: 0.78, blue: 1.0))
                Text(queuedCount > 0 ? "\(prompt) (+\(queuedCount) queued)" : prompt)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 190, maxWidth: 260, alignment: .leading)

        case .waitingForPane(let prompt, let paneStatus, let isSpeaking, let queuedCount):
            HStack(spacing: 10) {
                // Live waveform stays green when hearing follow-up speech to queue into the active turn.
                WaveformDotsView(
                    levels: Array(controller.waveformLevels.suffix(14)),
                    maxHeight: 18,
                    tint: isSpeaking
                        ? Color(red: 0.34, green: 0.88, blue: 0.62)
                        : Color(red: 0.42, green: 0.76, blue: 1.0)
                )
                .frame(width: 72)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .tint(isSpeaking ? Color(red: 0.34, green: 0.88, blue: 0.62) : Color(red: 0.42, green: 0.76, blue: 1.0))
                        Text(waitingStatusTitle(paneStatus: paneStatus, isSpeaking: isSpeaking, queuedCount: queuedCount))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(waitingStatusColor(paneStatus: paneStatus, isSpeaking: isSpeaking))
                            .lineLimit(1)
                    }
                    Text(prompt)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(minWidth: 155, maxWidth: 230, alignment: .leading)
            }

        case .cancelled:
            HStack(spacing: 7) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.orange)
                Text("Cancelled")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.orange.opacity(0.95))
            }
            .frame(minWidth: 180, alignment: .leading)

        case .noPaneAvailable(let message):
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.orange.opacity(0.9))
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .lineLimit(1)
                Button("Retry") {
                    Task {
                        await coordinator.refreshPanesAndAutoPair()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .frame(minWidth: 200, alignment: .leading)

        case .error(let message):
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.red.opacity(0.9))
                Text(message)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.84))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 180, maxWidth: 260, alignment: .leading)
        }
    }

    // MARK: - Trailing Controls

    private var trailingActionButtons: some View {
        HStack(spacing: 6) {
            if coordinator.isUserSpeaking {
                barIconButton(
                    systemName: "arrow.up.circle.fill",
                    tint: Color(red: 0.34, green: 0.88, blue: 0.62),
                    help: "Send now"
                ) {
                    coordinator.flushCurrentSpeech()
                }
            }

            if coordinator.phase.isWaitingForPane {
                barIconButton(
                    systemName: "stop.circle.fill",
                    tint: Color.orange.opacity(0.92),
                    help: "Interrupt running command"
                ) {
                    coordinator.manualInterrupt(hard: false)
                }
            }

            barIconButton(
                systemName: coordinator.phase.isMuted ? "mic.slash.fill" : "mic.fill",
                tint: coordinator.phase.isMuted ? Color.orange.opacity(0.9) : Color.white.opacity(0.75),
                help: coordinator.phase.isMuted ? "Resume listening" : "Pause listening"
            ) {
                coordinator.toggleMute()
            }

            barIconButton(
                systemName: "text.bubble",
                tint: Color.white.opacity(0.62),
                help: "Switch back to Voice to Text"
            ) {
                controller.switchToDictationMode()
            }

            barIconButton(
                systemName: "xmark",
                tint: Color.white.opacity(0.55),
                help: "Exit Control Mode (⌥ Space)"
            ) {
                controller.exitControlMode()
            }
        }
    }

    private func barIconButton(
        systemName: String,
        tint: Color,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(
                    Circle()
                        .fill(Color.white.opacity(0.08))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var dividerPipe: some View {
        Rectangle()
            .fill(Color.white.opacity(0.11))
            .frame(width: 1, height: 22)
    }

    // MARK: - Derived Styling

    private var pairedPaneLabel: String {
        guard let pane = coordinator.pairedPane else {
            return "No pane"
        }
        return pane.displayName
    }

    private var pairedStatusDotColor: Color {
        guard let pane = coordinator.pairedPane else {
            return .orange
        }
        switch pane.status {
        case .working:
            return Color(red: 0.42, green: 0.76, blue: 1.0)
        case .blocked:
            return .orange
        case .idle, .done:
            return Color(red: 0.32, green: 0.85, blue: 0.52)
        case .unknown:
            return Color.white.opacity(0.45)
        }
    }

    private var borderAccentColor: Color {
        if coordinator.isUserSpeaking {
            return Color(red: 0.32, green: 0.85, blue: 0.52).opacity(0.55)
        }
        switch coordinator.phase {
        case .listening:
            if coordinator.pairedPane?.status == .blocked {
                return Color.orange.opacity(0.5)
            }
            return Color.white.opacity(0.14)
        case .awaitingPaneSelection:
            return Color(red: 0.72, green: 0.56, blue: 1.0).opacity(0.6)
        case .actionFeedback:
            return Color(red: 0.32, green: 0.85, blue: 0.52).opacity(0.55)
        case .waitingForPane:
            return Color(red: 0.42, green: 0.76, blue: 1.0).opacity(0.45)
        case .cancelled:
            return Color.orange.opacity(0.55)
        default:
            return Color.white.opacity(0.14)
        }
    }

    private func listeningTitle(isSpeaking: Bool, queuedCount: Int) -> String {
        if isSpeaking {
            return queuedCount > 0 ? "Hearing you · \(queuedCount) queued" : "Hearing you…"
        }
        if coordinator.pairedPane?.status == .blocked {
            return "Needs input"
        }
        return "Control ready"
    }

    private func listeningTitleColor(isSpeaking: Bool) -> Color {
        if isSpeaking {
            return Color(red: 0.42, green: 0.92, blue: 0.66)
        }
        if coordinator.pairedPane?.status == .blocked {
            return Color.orange
        }
        return Color.white.opacity(0.86)
    }

    private func waitingStatusTitle(paneStatus: ControlPaneStatus, isSpeaking: Bool, queuedCount: Int) -> String {
        if isSpeaking {
            return queuedCount > 0 ? "Hearing you · queuing (\(queuedCount + 1))" : "Hearing you · will queue"
        }
        if queuedCount > 0 {
            return "Working · \(queuedCount) queued"
        }
        if paneStatus == .blocked {
            return "Needs input · Speak to reply"
        }
        return "Working · Speak to queue"
    }

    private func waitingStatusColor(paneStatus: ControlPaneStatus, isSpeaking: Bool) -> Color {
        if isSpeaking {
            return Color(red: 0.42, green: 0.92, blue: 0.66)
        }
        if paneStatus == .blocked {
            return Color.orange
        }
        return Color(red: 0.56, green: 0.84, blue: 1.0)
    }

    private func listeningSubtitle(isSpeaking: Bool, lastTranscript: String?) -> String? {
        if isSpeaking {
            return "Pause to send"
        }
        switch controller.controlModelStatus {
        case .downloading(_, let progress):
            return "Downloading fast model (\(Int((progress * 100).rounded()))%)…"
        case .loading:
            return "Warming fast model…"
        default:
            break
        }
        if let lastTranscript, !lastTranscript.isEmpty {
            return lastTranscript
        }
        return "Just speak a command"
    }

    private func transcribingLabel(queuedCount: Int, isSpeaking: Bool) -> String {
        if isSpeaking {
            return queuedCount > 0 ? "Hearing you · \(queuedCount + 1) queued" : "Hearing you · queuing…"
        }
        switch controller.controlModelStatus {
        case .downloading(_, let progress):
            return "Downloading fast model (\(Int((progress * 100).rounded()))%)…"
        case .loading:
            return "Loading fast model…"
        default:
            return queuedCount > 0 ? "Transcribing… (+\(queuedCount) queued)" : "Transcribing…"
        }
    }
}
