import FlockerwhisperCore
import XCTest

private final class VoiceCommandMockTransport: ControlPaneTransport, @unchecked Sendable {
    private let lock = NSLock()
    var panes: [ControlPaneTarget]
    var focusedPaneId: String?
    var sentPrompts: [(paneId: String, text: String)] = []
    var focusedRequests: [String] = []
    var flockActions: [FlockWorkspaceAction] = []
    var nextActionFocusedPaneId: String?

    init(panes: [ControlPaneTarget], focusedPaneId: String? = nil) {
        self.panes = panes
        self.focusedPaneId = focusedPaneId
    }

    func listPanes() async -> ControlDiscoveryResult {
        lock.withLock {
            ControlDiscoveryResult(
                focusedPaneId: focusedPaneId,
                panes: panes,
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
        }
    }

    func interrupt(_ target: ControlPaneTarget, hard: Bool) async throws {}

    func focus(_ target: ControlPaneTarget) async throws {
        lock.withLock {
            focusedRequests.append(target.id)
            focusedPaneId = target.id
        }
    }

    func performFlockAction(_ action: FlockWorkspaceAction) async throws -> String? {
        lock.withLock {
            flockActions.append(action)
            if let next = nextActionFocusedPaneId {
                focusedPaneId = next
                return next
            }
            return focusedPaneId
        }
    }
}

final class FlockVoiceCommandsTests: XCTestCase {
    private func makePane(
        id: String,
        title: String,
        subtitle: String = "Local",
        agentKind: String = "pi",
        isFocused: Bool = false
    ) -> ControlPaneTarget {
        ControlPaneTarget(
            id: id,
            backendPaneId: id,
            source: .flockLocal,
            title: title,
            subtitle: subtitle,
            agentKind: agentKind,
            status: .idle,
            isFocused: isFocused,
            isLocal: true
        )
    }

    private func speechFrame(milliseconds: Int = 50) -> [Float] {
        Array(repeating: Float(0.10), count: Int(16_000 * Double(milliseconds) / 1000.0))
    }

    private func silenceFrame(milliseconds: Int = 50) -> [Float] {
        Array(repeating: Float(0.001), count: Int(16_000 * Double(milliseconds) / 1000.0))
    }

    func testParserRecognizesWorkspaceAndPaneCommands() {
        XCTAssertEqual(FlockVoiceCommandParser.parse("Split screen."), .workspaceAction(.splitRight))
        XCTAssertEqual(FlockVoiceCommandParser.parse("please split down"), .workspaceAction(.splitDown))
        XCTAssertEqual(FlockVoiceCommandParser.parse("Next tab"), .workspaceAction(.nextTab))
        XCTAssertEqual(FlockVoiceCommandParser.parse("Toggle browser"), .workspaceAction(.toggleBrowser))
        XCTAssertEqual(FlockVoiceCommandParser.parse("Go to a different pane"), .promptForPaneSelection)
        XCTAssertEqual(FlockVoiceCommandParser.parse("Switch pane"), .promptForPaneSelection)
        XCTAssertEqual(
            FlockVoiceCommandParser.parse("Go to the Security pane"),
            .switchToPane(query: "security", explicitPaneKeyword: true)
        )
        XCTAssertEqual(
            FlockVoiceCommandParser.parse("Go to Security"),
            .switchToPane(query: "security", explicitPaneKeyword: false)
        )
        // URLs and normal MacBook commands must not be intercepted as Flock commands.
        XCTAssertNil(FlockVoiceCommandParser.parse("Go to github.com"))
        XCTAssertNil(FlockVoiceCommandParser.parse("Open Telegram and message Alex"))
    }

    func testFuzzyPaneMatcherMatchesExactTokenAndMinorTypos() {
        let panes = [
            makePane(id: "flock::local::1", title: "Local Assistant"),
            makePane(id: "flock::remote::workstation::w1:p2", title: "Security", subtitle: "workstation · work"),
            makePane(id: "flock::remote::workstation::w1:p3", title: "payments-api", subtitle: "workstation · work"),
        ]

        XCTAssertEqual(ControlPaneMatcher.bestMatch(for: "Security", in: panes)?.id, "flock::remote::workstation::w1:p2")
        XCTAssertEqual(ControlPaneMatcher.bestMatch(for: "the security pane", in: panes)?.id, "flock::remote::workstation::w1:p2")
        XCTAssertEqual(ControlPaneMatcher.bestMatch(for: "securty", in: panes)?.id, "flock::remote::workstation::w1:p2")
        XCTAssertEqual(ControlPaneMatcher.bestMatch(for: "payments", in: panes)?.id, "flock::remote::workstation::w1:p3")
        XCTAssertNil(ControlPaneMatcher.bestMatch(for: "youtube", in: panes))
    }

    @MainActor
    func testCoordinatorExecutesSplitScreenWithoutRelayingToLLM() async throws {
        let p1 = makePane(id: "flock::local::1", title: "Main", isFocused: true)
        let p2 = makePane(id: "flock::local::2", title: "Split")
        let transport = VoiceCommandMockTransport(panes: [p1, p2], focusedPaneId: p1.id)
        transport.nextActionFocusedPaneId = p2.id

        let suite = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(calibrationSeconds: 0, preRollSeconds: 0.05, onsetHoldSeconds: 0.10, endOfSpeechSilenceSeconds: 0.20, minUtteranceSeconds: 0.15),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in "Split screen." })
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(260))

        XCTAssertEqual(transport.flockActions, [.splitRight])
        XCTAssertTrue(transport.sentPrompts.isEmpty)
        XCTAssertEqual(coordinator.pairedPane?.id, p2.id)
        coordinator.stop()
    }

    @MainActor
    func testCoordinatorTwoStepSwitchPaneFlowAndNonPaneFallthrough() async throws {
        let mainPane = makePane(id: "flock::local::1", title: "Main", isFocused: true)
        let securityPane = makePane(id: "flock::remote::h::p2", title: "Security", subtitle: "workstation · work")
        let transport = VoiceCommandMockTransport(panes: [mainPane, securityPane], focusedPaneId: mainPane.id)

        let suite = "FlockerwhisperTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let queue = TestReplyQueue(["Go to a different pane", "Security", "Go to YouTube"])
        let coordinator = ControlSessionCoordinator(
            transport: transport,
            vadConfig: .init(calibrationSeconds: 0, preRollSeconds: 0.05, onsetHoldSeconds: 0.10, endOfSpeechSilenceSeconds: 0.20, minUtteranceSeconds: 0.15),
            userDefaults: defaults,
            pollInterval: .milliseconds(30)
        )

        await coordinator.start(transcribe: { _ in queue.pop() ?? "" })

        // Step 1: "Go to a different pane" -> awaits pane name.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(coordinator.phase.isAwaitingPaneSelection)
        XCTAssertTrue(transport.sentPrompts.isEmpty)

        // Step 2: "Security" -> focuses and re-pairs to Security pane without relaying to LLM.
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(transport.focusedRequests, [securityPane.id])
        XCTAssertEqual(coordinator.pairedPane?.id, securityPane.id)
        XCTAssertTrue(transport.sentPrompts.isEmpty)

        // Step 3: "Go to YouTube" does NOT match any Flock pane -> relays straight to newly paired Security pane!
        for _ in 0..<5 { coordinator.ingestAudioSamples(speechFrame()) }
        for _ in 0..<5 { coordinator.ingestAudioSamples(silenceFrame()) }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(transport.sentPrompts.count, 1)
        XCTAssertEqual(transport.sentPrompts[0].paneId, securityPane.id)
        XCTAssertTrue(transport.sentPrompts[0].text.hasSuffix("Go to YouTube"))
        coordinator.stop()
    }
}

private final class TestReplyQueue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T]

    init(_ items: [T]) {
        self.items = items
    }

    func pop() -> T? {
        lock.withLock {
            guard !items.isEmpty else { return nil }
            return items.removeFirst()
        }
    }
}
