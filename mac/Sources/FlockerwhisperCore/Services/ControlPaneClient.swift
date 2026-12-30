import Darwin
import Foundation

public struct ControlDiscoveryResult: Equatable, Sendable {
    public let focusedPaneId: String?
    public let panes: [ControlPaneTarget]
    public let flockConnected: Bool
    public let herdrConnected: Bool

    public init(
        focusedPaneId: String?,
        panes: [ControlPaneTarget],
        flockConnected: Bool,
        herdrConnected: Bool
    ) {
        self.focusedPaneId = focusedPaneId
        self.panes = panes
        self.flockConnected = flockConnected
        self.herdrConnected = herdrConnected
    }
}

public struct ControlPaneStatusSnapshot: Equatable, Sendable {
    public let alive: Bool
    public let pane: ControlPaneTarget?

    public init(alive: Bool, pane: ControlPaneTarget?) {
        self.alive = alive
        self.pane = pane
    }
}

public protocol ControlPaneTransport: Sendable {
    func listPanes() async -> ControlDiscoveryResult
    func paneStatus(for target: ControlPaneTarget) async -> ControlPaneStatusSnapshot
    func sendPrompt(_ text: String, to target: ControlPaneTarget) async throws
    func interrupt(_ target: ControlPaneTarget, hard: Bool) async throws
    func focus(_ target: ControlPaneTarget) async throws
    func performFlockAction(_ action: FlockWorkspaceAction) async throws -> String?
}

public extension ControlPaneTransport {
    func performFlockAction(_ action: FlockWorkspaceAction) async throws -> String? {
        nil
    }
}

public enum ControlTransportError: LocalizedError, Sendable {
    case socketPathTooLong(String)
    case socketCreateFailed(Int32)
    case connectFailed(String, Int32)
    case writeFailed(Int32)
    case timedOut
    case emptyResponse
    case invalidJSON(String)
    case rpcError(String)
    case unsupportedTarget(String)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "Socket path too long: \(path)"
        case .socketCreateFailed(let code):
            return "socket() failed: \(String(cString: strerror(code)))"
        case .connectFailed(let path, let code):
            return "Could not connect to \(path): \(String(cString: strerror(code)))"
        case .writeFailed(let code):
            return "write() failed: \(String(cString: strerror(code)))"
        case .timedOut:
            return "Control bridge request timed out"
        case .emptyResponse:
            return "Empty response from control bridge"
        case .invalidJSON(let detail):
            return "Invalid control JSON: \(detail)"
        case .rpcError(let message):
            return message
        case .unsupportedTarget(let id):
            return "Unsupported pane target: \(id)"
        }
    }
}

/// Pure-POSIX Unix domain socket client that connects to:
/// 1. Flock Mac's local control bridge (`~/.config/flock/control.sock`) — exposes both local macOS panes and connected remote Herdr panes.
/// 2. Direct local Herdr daemon (`$HERDR_SOCKET_PATH` or `~/.config/herdr/herdr.sock`) — fallback/supplement when Herdr runs locally on macOS.
public final class UnixSocketControlTransport: ControlPaneTransport, @unchecked Sendable {
    public let flockSocketPath: String
    public let herdrSocketPath: String
    private let counterLock = NSLock()
    private var requestCounter: UInt64 = 0

    public static var defaultFlockSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("flock", isDirectory: true)
            .appendingPathComponent("control.sock", isDirectory: false)
            .path
    }

    public static var defaultHerdrSocketPath: String {
        if let envPath = ProcessInfo.processInfo.environment["HERDR_SOCKET_PATH"],
           !envPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return envPath
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("herdr", isDirectory: true)
            .appendingPathComponent("herdr.sock", isDirectory: false)
            .path
    }

    public init(
        flockSocketPath: String = UnixSocketControlTransport.defaultFlockSocketPath,
        herdrSocketPath: String = UnixSocketControlTransport.defaultHerdrSocketPath
    ) {
        self.flockSocketPath = flockSocketPath
        self.herdrSocketPath = herdrSocketPath
    }

    // MARK: - Discovery

    public func listPanes() async -> ControlDiscoveryResult {
        var panes: [ControlPaneTarget] = []
        var focusedId: String?
        var flockConnected = false
        var herdrConnected = false

        // 1. Query Flock Mac local control bridge (covers both Flock local tabs & remote Herdr hosts).
        if FileManager.default.fileExists(atPath: flockSocketPath),
           let flockResult = try? await callJSON(socketPath: flockSocketPath, method: "panes.list", params: [:]) {
            flockConnected = true
            if let rawFocused = flockResult["focusedPaneId"] as? String, !rawFocused.isEmpty {
                focusedId = Self.namespacedFlockId(rawFocused)
            }
            if let rawPanes = flockResult["panes"] as? [[String: Any]] {
                for item in rawPanes {
                    if let parsed = Self.parseFlockPane(item) {
                        panes.append(parsed)
                    }
                }
            }
        }

        // 2. Query direct local Herdr daemon as fallback / companion.
        if FileManager.default.fileExists(atPath: herdrSocketPath),
           let herdrResult = try? await callJSON(socketPath: herdrSocketPath, method: "session.snapshot", params: [:]) {
            herdrConnected = true
            let parsed = Self.parseDirectHerdrSnapshot(herdrResult)
            if focusedId == nil, let herdrFocused = parsed.focusedPaneId {
                focusedId = herdrFocused
            }
            panes.append(contentsOf: parsed.panes)
        }

        return ControlDiscoveryResult(
            focusedPaneId: focusedId,
            panes: panes,
            flockConnected: flockConnected,
            herdrConnected: herdrConnected
        )
    }

    // MARK: - Status

    public func paneStatus(for target: ControlPaneTarget) async -> ControlPaneStatusSnapshot {
        switch target.source {
        case .flockLocal, .flockRemote:
            guard let res = try? await callJSON(
                socketPath: flockSocketPath,
                method: "pane.status",
                params: ["paneId": target.backendPaneId]
            ) else {
                return ControlPaneStatusSnapshot(alive: false, pane: nil)
            }
            let alive = (res["alive"] as? Bool) ?? false
            if alive, let paneDict = res["pane"] as? [String: Any], let parsed = Self.parseFlockPane(paneDict) {
                return ControlPaneStatusSnapshot(alive: true, pane: parsed)
            }
            return ControlPaneStatusSnapshot(alive: false, pane: nil)

        case .directHerdr:
            guard let res = try? await callJSON(
                socketPath: herdrSocketPath,
                method: "session.snapshot",
                params: [:]
            ) else {
                return ControlPaneStatusSnapshot(alive: false, pane: nil)
            }
            let parsed = Self.parseDirectHerdrSnapshot(res)
            if let match = parsed.panes.first(where: { $0.id == target.id }) {
                return ControlPaneStatusSnapshot(alive: true, pane: match)
            }
            return ControlPaneStatusSnapshot(alive: false, pane: nil)
        }
    }

    // MARK: - Prompt & Interrupt

    public func sendPrompt(_ text: String, to target: ControlPaneTarget) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch target.source {
        case .flockLocal, .flockRemote:
            _ = try await callJSON(
                socketPath: flockSocketPath,
                method: "pane.prompt",
                params: [
                    "paneId": target.backendPaneId,
                    "text": trimmed,
                ],
                timeoutSec: 10
            )

        case .directHerdr:
            if target.isAgent && target.status != .blocked {
                do {
                    _ = try await callJSON(
                        socketPath: herdrSocketPath,
                        method: "agent.prompt",
                        params: [
                            "target": target.backendPaneId,
                            "text": trimmed,
                        ],
                        timeoutSec: 10
                    )
                    return
                } catch {
                    // Fall back to direct pane.send_input when agent.prompt gate declines.
                }
            }
            _ = try await callJSON(
                socketPath: herdrSocketPath,
                method: "pane.send_input",
                params: [
                    "pane_id": target.backendPaneId,
                    "text": trimmed,
                    "keys": ["enter"],
                ],
                timeoutSec: 10
            )
        }
    }

    public func interrupt(_ target: ControlPaneTarget, hard: Bool = false) async throws {
        switch target.source {
        case .flockLocal, .flockRemote:
            _ = try await callJSON(
                socketPath: flockSocketPath,
                method: "pane.interrupt",
                params: [
                    "paneId": target.backendPaneId,
                    "hard": hard,
                ]
            )

        case .directHerdr:
            let keys = (target.isAgent && !hard) ? ["esc"] : ["ctrl+c"]
            if target.isAgent {
                do {
                    _ = try await callJSON(
                        socketPath: herdrSocketPath,
                        method: "agent.send_keys",
                        params: [
                            "target": target.backendPaneId,
                            "keys": keys,
                        ]
                    )
                    return
                } catch {
                    // Fall back to raw pane key delivery.
                }
            }
            _ = try await callJSON(
                socketPath: herdrSocketPath,
                method: "pane.send_keys",
                params: [
                    "pane_id": target.backendPaneId,
                    "keys": keys,
                ]
            )
        }
    }

    public func focus(_ target: ControlPaneTarget) async throws {
        switch target.source {
        case .flockLocal, .flockRemote:
            _ = try await callJSON(
                socketPath: flockSocketPath,
                method: "pane.focus",
                params: ["paneId": target.backendPaneId]
            )

        case .directHerdr:
            _ = try await callJSON(
                socketPath: herdrSocketPath,
                method: "pane.focus",
                params: ["pane_id": target.backendPaneId]
            )
        }
    }

    public func performFlockAction(_ action: FlockWorkspaceAction) async throws -> String? {
        guard FileManager.default.fileExists(atPath: flockSocketPath) else {
            throw ControlTransportError.rpcError("Flock Mac is not running")
        }
        let result = try await callJSON(
            socketPath: flockSocketPath,
            method: "flock.action",
            params: [
                "action": action.rawValue,
                "activate": true,
            ],
            timeoutSec: 5
        )
        if let rawFocused = result["focusedPaneId"] as? String, !rawFocused.isEmpty {
            return Self.namespacedFlockId(rawFocused)
        }
        return nil
    }

    // MARK: - Parsing Helpers

    public static func namespacedFlockId(_ backendId: String) -> String {
        "flock::\(backendId)"
    }

    public static func namespacedHerdrId(_ paneId: String) -> String {
        "herdr::\(paneId)"
    }

    public static func parseFlockPane(_ dict: [String: Any]) -> ControlPaneTarget? {
        guard let backendId = dict["id"] as? String, !backendId.isEmpty else { return nil }
        let rawSource = (dict["source"] as? String) ?? "flock-local"
        let source = ControlPaneSource(rawValue: rawSource) ?? ((dict["isLocal"] as? Bool) == true ? .flockLocal : .flockRemote)
        let title = (dict["title"] as? String) ?? backendId
        let subtitle = (dict["subtitle"] as? String) ?? source.badgeLabel
        let agentKind = (dict["agentKind"] as? String) ?? "shell"
        let status = ControlPaneStatus(rawStatus: dict["status"] as? String)
        let isFocused = (dict["isFocused"] as? Bool) ?? false
        let isLocal = (dict["isLocal"] as? Bool) ?? (source == .flockLocal)
        let cwd = dict["cwd"] as? String
        let fingerprint = dict["outputFingerprint"] as? String
        let lastLine = dict["lastLine"] as? String

        return ControlPaneTarget(
            id: namespacedFlockId(backendId),
            backendPaneId: backendId,
            source: source,
            title: title,
            subtitle: subtitle,
            agentKind: agentKind,
            status: status,
            isFocused: isFocused,
            isLocal: isLocal,
            cwd: cwd,
            outputFingerprint: fingerprint,
            lastLine: lastLine
        )
    }

    public static func parseDirectHerdrSnapshot(_ result: [String: Any]) -> (focusedPaneId: String?, panes: [ControlPaneTarget]) {
        guard let snapshot = result["snapshot"] as? [String: Any] else {
            return (nil, [])
        }
        let focusedRaw = snapshot["focused_pane_id"] as? String
        let workspacesRaw = (snapshot["workspaces"] as? [[String: Any]]) ?? []
        let tabsRaw = (snapshot["tabs"] as? [[String: Any]]) ?? []
        let panesRaw = (snapshot["panes"] as? [[String: Any]]) ?? []
        let agentsRaw = (snapshot["agents"] as? [[String: Any]]) ?? []

        var workspaceLabels: [String: String] = [:]
        for ws in workspacesRaw {
            if let id = ws["workspace_id"] as? String {
                workspaceLabels[id] = (ws["label"] as? String) ?? id
            }
        }

        var tabLabels: [String: String] = [:]
        for tab in tabsRaw {
            if let id = tab["tab_id"] as? String {
                tabLabels[id] = (tab["label"] as? String) ?? id
            }
        }

        var agentsByPane: [String: [String: Any]] = [:]
        for agent in agentsRaw {
            if let pid = agent["pane_id"] as? String {
                agentsByPane[pid] = agent
            }
        }

        var parsed: [ControlPaneTarget] = []
        for pane in panesRaw {
            guard let paneId = pane["pane_id"] as? String, !paneId.isEmpty else { continue }
            let tabId = (pane["tab_id"] as? String) ?? ""
            let wsId = (pane["workspace_id"] as? String) ?? ""
            let agent = agentsByPane[paneId]

            let agentName = (agent?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let paneLabel = (pane["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tabLabel = tabLabels[tabId]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = [agentName, paneLabel, tabLabel, paneId]
                .compactMap { $0 }
                .first(where: { !$0.isEmpty }) ?? paneId

            let wsLabel = workspaceLabels[wsId] ?? wsId
            let subtitle = wsLabel.isEmpty ? "Local Herdr" : "Herdr · \(wsLabel)"

            let agentKind = ((agent?["agent"] as? String) ?? (pane["agent"] as? String) ?? "shell").lowercased()
            let rawStatus = (agent?["agent_status"] as? String) ?? (pane["agent_status"] as? String)
            let status = ControlPaneStatus(rawStatus: rawStatus)
            let isFocused = (focusedRaw == paneId) || ((pane["focused"] as? Bool) == true)
            let cwd = (pane["foreground_cwd"] as? String) ?? (pane["cwd"] as? String)
            let termTitle = (agent?["terminal_title"] as? String) ?? (pane["terminal_title"] as? String)

            parsed.append(ControlPaneTarget(
                id: namespacedHerdrId(paneId),
                backendPaneId: paneId,
                source: .directHerdr,
                title: title,
                subtitle: subtitle,
                agentKind: agentKind,
                status: status,
                isFocused: isFocused,
                isLocal: true,
                cwd: cwd,
                outputFingerprint: termTitle,
                lastLine: nil
            ))
        }

        let focusedNamespaced = focusedRaw.map(namespacedHerdrId)
        return (focusedNamespaced, parsed)
    }

    // MARK: - Low-Level POSIX JSON-RPC

    private func nextRequestId() -> String {
        counterLock.lock()
        requestCounter += 1
        let n = requestCounter
        counterLock.unlock()
        return "flockerwhisper:\(n)"
    }

    private func callJSON(
        socketPath: String,
        method: String,
        params: [String: Any],
        timeoutSec: Int = 3
    ) async throws -> [String: Any] {
        let reqId = nextRequestId()
        let payload: [String: Any] = [
            "id": reqId,
            "method": method,
            "params": params,
        ]
        let encoded = try JSONSerialization.data(withJSONObject: payload)

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fd = try Self.connectUnixSocket(path: socketPath, timeoutSec: timeoutSec)
                    defer { Darwin.close(fd) }

                    var line = encoded
                    line.append(0x0A)
                    try Self.writeAll(fd: fd, data: line)

                    let responseLine = try Self.readSingleLine(fd: fd)
                    guard let obj = try JSONSerialization.jsonObject(with: responseLine) as? [String: Any] else {
                        throw ControlTransportError.invalidJSON("Top-level response was not an object")
                    }
                    if let err = obj["error"] as? [String: Any] {
                        let msg = (err["message"] as? String) ?? "Unknown control RPC error"
                        throw ControlTransportError.rpcError(msg)
                    }
                    continuation.resume(returning: (obj["result"] as? [String: Any]) ?? [:])
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func connectUnixSocket(path: String, timeoutSec: Int) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlTransportError.socketCreateFailed(errno)
        }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        if timeoutSec > 0 {
            var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else {
            Darwin.close(fd)
            throw ControlTransportError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, b) in bytes.enumerated() {
                buf[idx] = b
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ControlTransportError.connectFailed(path, err)
        }
        return fd
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw ControlTransportError.writeFailed(errno)
                }
                offset += written
            }
        }
    }

    private static func readSingleLine(fd: Int32) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
                if let nl = buffer.firstIndex(of: 0x0A) {
                    return Data(buffer[buffer.startIndex..<nl])
                }
            } else if count == 0 {
                if !buffer.isEmpty { return buffer }
                throw ControlTransportError.emptyResponse
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw ControlTransportError.timedOut
                }
                throw ControlTransportError.emptyResponse
            }
        }
    }
}
