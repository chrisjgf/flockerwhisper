import FlockerwhisperCore
import XCTest

private final class MockControlTransport: ControlPaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    var panes: [ControlPaneTarget]
    var focusedPaneId: String?
    var statusByPaneId: [String: ControlPaneStatus] = [:]
    var fingerprintByPaneId: [String: String] = [:]
    var sentPrompts: [(paneId: String, text: String)] = []
    var interrupts: [(paneId: String, hard: Bool)] = []
    var focusedRequests: [String] = []

    init(panes: [ControlPaneTarget], focusedPaneId: String? = nil) {
        self.panes = panes
        self.focusedPaneId = focusedPaneId
        for pane in panes {
            statusByPaneId[pane.id] = pane.status
            if let fp = pane.outputFingerprint {
                fingerprintByPaneId[pane.id] = fp
            }
        }
    }

    func setStatus(_ status: ControlPaneStatus, for paneId: String) {
        lock.lock()
        statusByPaneId[paneId] = status
        lock.unlock()
    }

    func listPanes() async -> ControlDiscoveryResult {
        lock.withLock {
            let currentPanes = panes.map { pane in
                ControlPaneTarget(
                    id: pane.id,
                    backendPaneId: pane.backendPaneId,
                    source: pane.source,
                    title: pane.title,
                    subtitle: pane.subtitle,
                    agentKind: pane.agentKind,
                    status: statusByPaneId[pane.id] ?? pane.status,
                    isFocused: pane.isFocused,
                    isLocal: pane.isLocal,
                    cwd: pane.cwd,
                    outputFingerprint: fingerprintByPaneId[pane.id] ?? pane.outputFingerprint,
                    lastLine: pane.lastLine
                )
            }
            return ControlDiscoveryResult(
                focusedPaneId: focusedPaneId,
                panes: currentPanes,
                flockConnected: true,
                herdrConnected: false
            )
        }
    }

    func paneStatus(for target: ControlPaneTarget) async -> ControlPaneStatusSnapshot {
        let discovery = await listPanes()
        if let match = discovery.panes.first(where: { $0.id == target.id }) {
            return ControlPaneStatusSnapshot(alive: true, pane: match)
        }
        return ControlPaneStatusSnapshot(alive: false, pane: nil)
    }

    func sendPrompt(_ text: String, to target: ControlPaneTarget) async throws {
        lock.withLock {
            sentPrompts.append((target.id, text))
            statusByPaneId[target.id] = .working
        }
    }

    func interrupt(_ target: ControlPaneTarget, hard: Bool) async throws {
        lock.withLock {
            interrupts.append((target.id, hard))
            statusByPaneId[target.id] = .idle
        }
    }

    func focus(_ target: ControlPaneTarget) async throws {
        lock.withLock {
            focusedRequests.append(target.id)
        }
    }
}

final class ControlModeTests: XCTestCase {
    private func makePane(
        id: String,
        source: ControlPaneSource = .flockLocal,
        title: String = "mac-agent",
        agentKind: String = "pi",
        status: ControlPaneStatus = .idle,
        isFocused: Bool = false,
        isLocal: Bool = true
    ) -> ControlPaneTarget {
        ControlPaneTarget(
            id: id,
            backendPaneId: id,
            source: source,
            title: title,
            subtitle: isLocal ? "Local" : "Remote",
            agentKind: agentKind,
            status: status,
            isFocused: isFocused,
            isLocal: isLocal
        )
    }

    private func speechFrame(milliseconds: Int = 50) -> [Float] {
        Array(repeating: Float(0.10), count: Int(16_000 * Double(milliseconds) / 1000.0))
    }

    private func silenceFrame(milliseconds: Int = 50) -> [Float] {
        Array(repeating: Float(0.001), count: Int(16_000 * Double(milliseconds) / 1000.0))
    }

    func testAutoPairerPrefersLastPairedThenFocusedThenLocalAgent() {
        let p1 = makePane(id: "flock::local::1", title: "shell", agentKind: "shell", isFocused: false, isLocal: true)
        let p2 = makePane(id: "flock::remote::h::p1", source: .flockRemote, title: "remote", agentKind: "claude", isFocused: true, isLocal: false)
        let p3 = makePane(id: "flock::local::2", title: "local-llm", agentKind: "pi", isFocused: false, isLocal: true)

        XCTAssertEqual(
            ControlPaneAutoPairer.selectPane(from: [p1, p2, p3], lastPairedId: p3.id, focusedId: p2.id)?.id,
            p3.id
        )
        XCTAssertEqual(
            ControlPaneAutoPairer.selectPane(from: [p1, p2, p3], lastPairedId: "stale-id", focusedId: p2.id)?.id,
            p2.id
        )
        XCTAssertEqual(
            ControlPaneAutoPairer.selectPane(from: [p1, p3], lastPairedId: nil, focusedId: nil)?.id,
            p3.id
        )
    }

    func testCancelPhraseDetector() {
        XCTAssertTrue(ControlCancelPhraseDetector.isPureCancelCommand("Stop."))
        XCTAssertTrue(ControlCancelPhraseDetector.isPureCancelCommand("  cancel that! "))
        XCTAssertTrue(ControlCancelPhraseDetector.isPureCancelCommand("Never mind"))
        XCTAssertFalse(ControlCancelPhraseDetector.isPureCancelCommand("Open Telegram and stop the music"))
        XCTAssertFalse(ControlCancelPhraseDetector.isPureCancelCommand("Go to github.com"))
    }

    func testDirectHerdrSnapshotParsing() {
        let snapshotPayload: [String: Any] = [
            "snapshot": [
                "focused_pane_id": "w1:p2",
                "workspaces": [
                    ["workspace_id": "w1", "label": "local-mac"]
                ],
                "tabs": [
                    ["tab_id": "w1:t1", "label": "assistant"]
                ],
                "panes": [
                    [
                        "pane_id": "w1:p2",
                        "tab_id": "w1:t1",
                        "workspace_id": "w1",
                        "focused": true,
                        "agent": "pi",
                        "agent_status": "idle",
                        "cwd": "/Users/test"
                    ]
                ],
                "agents": [
                    [
                        "pane_id": "w1:p2",
                        "name": "mac-pilot",
                        "agent": "pi",
                        "agent_status": "working"
                    ]
                ]
            ]
        ]

        let parsed = UnixSocketControlTransport.parseDirectHerdrSnapshot(snapshotPayload)
        XCTAssertEqual(parsed.focusedPaneId, "herdr::w1:p2")
        XCTAssertEqual(parsed.panes.count, 1)
        XCTAssertEqual(parsed.panes[0].title, "mac-pilot")
        XCTAssertEqual(parsed.panes[0].status, .working)
        XCTAssertEqual(parsed.panes[0].agentKind, "pi")
        XCTAssertEqual(parsed.panes[0].source, .directHerdr)
    }

    @MainActor
    func testCoordinatorSendsPromptAndWaitsForPaneToSettle() async throws {
        let pane = makePane(id: "flock::local::1", title: "local-llm", agentKind: "pi", status: .idle, isFocused: true)
        let transport = MockControlTransport(panes: [pane], focusedPaneId: pane.id)
        let suiteName = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(
                calibrationSeconds: 0,
                preRollSeconds: 0.05,
                onsetHoldSeconds: 0.10,
                endOfSpeechSilenceSeconds: 0.20,
                minUtteranceSeconds: 0.15
            ),
            userDefaults: defaults,
            pollInterval: .milliseconds(30),
            quickSettleTimeout: 0.5,
            outputQuiescenceInterval: 0.15
        )

        await coordinator.start(transcribe: { _ in "Open Telegram" })
        XCTAssertEqual(coordinator.pairedPane?.id, pane.id)

        // Speak a full command then pause.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }

        // Wait for prompt submission (first command to an agent pane includes Mac control context preamble).
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(transport.sentPrompts.count, 1)
        let firstSent = try XCTUnwrap(transport.sentPrompts.first?.text)
        XCTAssertTrue(firstSent.contains("[Voice Control Mode:"))
        XCTAssertTrue(firstSent.hasSuffix("Open Telegram"))
        XCTAssertTrue(coordinator.phase.isWaitingForPane)

        // Pane finishes working -> coordinator returns to listening.
        transport.setStatus(.idle, for: pane.id)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(coordinator.phase.isListening)
        coordinator.stop()
    }

    @MainActor
    func testShellPaneDoesNotReceiveAgentContextPreamble() async throws {
        let pane = makePane(id: "flock::local::shell", title: "zsh", agentKind: "shell", status: .idle, isFocused: true)
        let transport = MockControlTransport(panes: [pane], focusedPaneId: pane.id)
        let suiteName = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(
                calibrationSeconds: 0,
                preRollSeconds: 0.05,
                onsetHoldSeconds: 0.10,
                endOfSpeechSilenceSeconds: 0.20,
                minUtteranceSeconds: 0.15
            ),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in "open -a Safari" })
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(transport.sentPrompts.map(\.text), ["open -a Safari"])
        coordinator.stop()
    }

    @MainActor
    func testSpeakingWhileWorkingQueuesIntoActiveActionWithoutInterrupting() async throws {
        let pane = makePane(id: "flock::local::1", title: "local-llm", agentKind: "pi", status: .idle, isFocused: true)
        let transport = MockControlTransport(panes: [pane], focusedPaneId: pane.id)
        let suiteName = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let responses = LockedQueue(["Open Safari", "Open Chrome too"])
        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(
                calibrationSeconds: 0,
                preRollSeconds: 0.05,
                onsetHoldSeconds: 0.10,
                endOfSpeechSilenceSeconds: 0.20,
                minUtteranceSeconds: 0.15
            ),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in responses.pop() ?? "" })

        // First command -> primed with Mac control context; pane stays .working.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.sentPrompts.count, 1)
        XCTAssertTrue(transport.sentPrompts[0].text.contains("[Voice Control Mode:"))
        XCTAssertTrue(transport.sentPrompts[0].text.hasSuffix("Open Safari"))
        XCTAssertTrue(coordinator.phase.isWaitingForPane)

        // Start speaking again while pane is still working -> must NOT interrupt!
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.interrupts.count, 0)
        XCTAssertTrue(coordinator.isUserSpeaking)

        // Finish speaking -> queues directly into the active action WITHOUT interrupting or repeating preamble.
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(transport.interrupts.count, 0)
        XCTAssertEqual(transport.sentPrompts.count, 2)
        XCTAssertEqual(transport.sentPrompts[1].text, "Open Chrome too")
        coordinator.stop()
    }

    @MainActor
    func testOverlappingSpeechDuringTranscriptionNeverDropsPreviousMessage() async throws {
        let pane = makePane(id: "flock::local::1", title: "local-llm", agentKind: "pi", status: .idle, isFocused: true)
        let transport = MockControlTransport(panes: [pane], focusedPaneId: pane.id)
        let suiteName = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let responses = LockedQueue(["First command", "Second follow up"])
        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(
                calibrationSeconds: 0,
                preRollSeconds: 0.05,
                onsetHoldSeconds: 0.10,
                endOfSpeechSilenceSeconds: 0.20,
                minUtteranceSeconds: 0.15
            ),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in
            try await Task.sleep(for: .milliseconds(120))
            return responses.pop() ?? ""
        })

        // Utterance 1 completes and begins slow transcription.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(30))

        // Utterance 2 starts AND completes while utterance 1 is STILL transcribing.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }

        // Wait for both FIFO items to transcribe and relay.
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertEqual(transport.interrupts.count, 0)
        XCTAssertEqual(transport.sentPrompts.count, 2)
        XCTAssertTrue(transport.sentPrompts[0].text.hasSuffix("First command"))
        XCTAssertEqual(transport.sentPrompts[1].text, "Second follow up")
        coordinator.stop()
    }

    @MainActor
    func testExplicitVoiceCancelInterruptsWorkingPaneAndDoesNotSubmitCancelText() async throws {
        let pane = makePane(id: "flock::local::1", title: "local-llm", agentKind: "pi", status: .idle, isFocused: true)
        let transport = MockControlTransport(panes: [pane], focusedPaneId: pane.id)
        let suiteName = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let responses = LockedQueue(["Open Safari", "Cancel that."])
        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(
                calibrationSeconds: 0,
                preRollSeconds: 0.05,
                onsetHoldSeconds: 0.10,
                endOfSpeechSilenceSeconds: 0.20,
                minUtteranceSeconds: 0.15
            ),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in responses.pop() ?? "" })

        // First command.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.sentPrompts.count, 1)
        XCTAssertTrue(transport.sentPrompts[0].text.hasSuffix("Open Safari"))

        // Explicit cancel ("Cancel that.") -> interrupts pane, does NOT submit "Cancel that." as a prompt.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(transport.interrupts.count, 1)
        XCTAssertEqual(transport.sentPrompts.count, 1)
        XCTAssertEqual(coordinator.phase, .cancelled)
        coordinator.stop()
    }
}

private final class LockedQueue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T]

    init(_ items: [T]) {
        self.items = items
    }

    func pop() -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }
}
