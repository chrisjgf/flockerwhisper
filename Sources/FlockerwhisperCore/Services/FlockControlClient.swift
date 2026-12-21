import AppKit
import Darwin
import Foundation

public enum FlockDictationState: String, Sendable {
    case recording
    case transcribing
    case inserting
    case idle
    case cancelled
    case error
}

public struct FlockControlPingResult: Equatable, Sendable {
    public let app: String
    public let version: String
    public let protocolVersion: Int
    public let capabilities: Set<String>

    public init(app: String, version: String, protocolVersion: Int, capabilities: Set<String>) {
        self.app = app
        self.version = version
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }

    public var supportsInlineDictation: Bool {
        capabilities.contains("dictation.deliver") || capabilities.contains("pane.insert")
    }
}

public struct FlockInlineDeliveryResult: Equatable, Sendable {
    public let target: String
    public let submitted: Bool

    public init(target: String, submitted: Bool) {
        self.target = target
        self.submitted = submitted
    }
}

public enum FlockControlClientError: LocalizedError, Equatable, Sendable {
    case invalidSocketPath(String)
    case socketUnavailable(String)
    case connectionFailed(String)
    case writeFailed(String)
    case invalidResponse
    case remoteError(String)
    case unsupportedByServer

    public var errorDescription: String? {
        switch self {
        case .invalidSocketPath(let path):
            return "Invalid Flock control socket path: \(path)"
        case .socketUnavailable(let path):
            return "Flock control socket not available at \(path)"
        case .connectionFailed(let detail):
            return "Could not connect to Flock control socket: \(detail)"
        case .writeFailed(let detail):
            return "Failed to write to Flock control socket: \(detail)"
        case .invalidResponse:
            return "Invalid JSON-RPC response from Flock"
        case .remoteError(let message):
            return message
        case .unsupportedByServer:
            return "Running Flock version does not support inline dictation insertion"
        }
    }
}

/// Lightweight client for Flock Mac's local Unix domain JSON-RPC socket (`~/.config/flock/control.sock`).
/// Enables inline text insertion (without touching the clipboard or pressing Return) and
/// coordinates Flock's Return-submit guard while voice dictation is active.
public final class FlockControlClient: @unchecked Sendable {
    public static var defaultSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("flock", isDirectory: true)
            .appendingPathComponent("control.sock", isDirectory: false)
            .path
    }

    public let socketPath: String
    private let idLock = NSLock()
    private var nextRequestID: Int = 1

    public init(socketPath: String = FlockControlClient.defaultSocketPath) {
        self.socketPath = socketPath
    }

    public func isSocketAvailable() -> Bool {
        FileManager.default.fileExists(atPath: socketPath)
    }

    /// Returns true when Flock Mac is currently the active frontmost application.
    @MainActor
    public static func isFlockFrontmostApp(
        _ app: NSRunningApplication? = NSWorkspace.shared.frontmostApplication
    ) -> Bool {
        guard let app else { return false }
        return matchesFlockApp(
            localizedName: app.localizedName,
            bundleIdentifier: app.bundleIdentifier,
            bundleFileName: app.bundleURL?.lastPathComponent
        )
    }

    public static func matchesFlockApp(
        localizedName: String?,
        bundleIdentifier: String?,
        bundleFileName: String?
    ) -> Bool {
        let name = (localizedName ?? "").lowercased()
        let bundleId = (bundleIdentifier ?? "").lowercased()
        let fileName = (bundleFileName ?? "").lowercased()

        // Never match Flockerwhisper itself.
        if name.contains("flockerwhisper")
            || bundleId.contains("flockerwhisper")
            || fileName.contains("flockerwhisper")
        {
            return false
        }

        if name.contains("flock") || bundleId.contains("flock") || fileName.contains("flock") {
            return true
        }

        // Flock Mac inherits Ghostty's bundle identifier in local/Xcode builds.
        if bundleId == "com.mitchellh.ghostty" || bundleId == "com.mitchellh.ghostty.debug" {
            return true
        }

        return false
    }

    public func ping(timeoutSeconds: TimeInterval = 1.0) async throws -> FlockControlPingResult {
        let result = try await call(method: "ping", params: [:], timeoutSeconds: timeoutSeconds)
        let app = (result["app"] as? String) ?? ""
        let version = (result["version"] as? String) ?? ""
        let proto = (result["protocol"] as? Int) ?? 1
        let caps = Set((result["capabilities"] as? [String]) ?? [])
        return FlockControlPingResult(
            app: app,
            version: version,
            protocolVersion: proto,
            capabilities: caps
        )
    }

    /// Notifies Flock of the current dictation lifecycle state so Flock can hold Return/Enter
    /// until dictated text has finished inserting inline. Returns false quietly if Flock isn't
    /// running or doesn't support `dictation.status`.
    @discardableResult
    public func setDictationStatus(
        _ state: FlockDictationState,
        paneId: String? = nil,
        message: String? = nil,
        timeoutSeconds: Int = 60
    ) async -> Bool {
        guard isSocketAvailable() else { return false }
        var params: [String: Any] = [
            "state": state.rawValue,
            "timeoutSeconds": timeoutSeconds,
        ]
        if let paneId, !paneId.isEmpty {
            params["paneId"] = paneId
        }
        if let message, !message.isEmpty {
            params["message"] = message
        }
        do {
            _ = try await call(method: "dictation.status", params: params, timeoutSeconds: 1.0)
            return true
        } catch {
            return false
        }
    }

    /// Best-effort synchronous status update intended only for `applicationWillTerminate` cleanup.
    public func setDictationStatusSync(_ state: FlockDictationState, timeoutSeconds: TimeInterval = 0.25) {
        guard isSocketAvailable() else { return }
        let params: [String: Any] = ["state": state.rawValue]
        guard let payload = try? encodeRequest(method: "dictation.status", params: params) else {
            return
        }
        _ = try? Self.sendAndReceive(
            socketPath: socketPath,
            requestLine: payload,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Inserts transcribed text directly inline at the active cursor in Flock without modifying
    /// the clipboard and without pressing Return/Enter.
    public func deliverInlineText(
        _ text: String,
        paneId: String? = nil,
        focus: Bool = false,
        singleLine: Bool = true,
        settleMs: Int = 180
    ) async throws -> FlockInlineDeliveryResult {
        guard isSocketAvailable() else {
            throw FlockControlClientError.socketUnavailable(socketPath)
        }

        var deliverParams: [String: Any] = [
            "text": text,
            "focus": focus,
            "singleLine": singleLine,
            "settleMs": settleMs,
        ]
        if let paneId, !paneId.isEmpty {
            deliverParams["paneId"] = paneId
        }

        do {
            let result = try await call(
                method: "dictation.deliver",
                params: deliverParams,
                timeoutSeconds: 3.0
            )
            return FlockInlineDeliveryResult(
                target: (result["target"] as? String) ?? "focused",
                submitted: (result["submitted"] as? Bool) ?? false
            )
        } catch FlockControlClientError.remoteError(let message) where Self.isUnknownMethodError(message) {
            // Fall back to `pane.insert` if the server supports it without `dictation.deliver`.
            var insertParams: [String: Any] = [
                "text": text,
                "focus": focus,
                "singleLine": singleLine,
            ]
            if let paneId, !paneId.isEmpty {
                insertParams["paneId"] = paneId
            }
            do {
                let result = try await call(
                    method: "pane.insert",
                    params: insertParams,
                    timeoutSeconds: 3.0
                )
                return FlockInlineDeliveryResult(
                    target: (result["target"] as? String) ?? "focused",
                    submitted: (result["submitted"] as? Bool) ?? false
                )
            } catch FlockControlClientError.remoteError(let fallbackMessage)
                where Self.isUnknownMethodError(fallbackMessage)
            {
                throw FlockControlClientError.unsupportedByServer
            }
        }
    }

    // MARK: - JSON-RPC Transport

    private func call(
        method: String,
        params: [String: Any],
        timeoutSeconds: TimeInterval
    ) async throws -> [String: Any] {
        guard isSocketAvailable() else {
            throw FlockControlClientError.socketUnavailable(socketPath)
        }

        let requestLine = try encodeRequest(method: method, params: params)
        let path = socketPath

        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let data = try Self.sendAndReceive(
                        socketPath: path,
                        requestLine: requestLine,
                        timeoutSeconds: timeoutSeconds
                    )
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        guard let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw FlockControlClientError.invalidResponse
        }

        if let errorObj = json["error"] as? [String: Any] {
            let message = (errorObj["message"] as? String) ?? "Unknown Flock control error"
            throw FlockControlClientError.remoteError(message)
        }

        guard let result = json["result"] as? [String: Any] else {
            throw FlockControlClientError.invalidResponse
        }
        return result
    }

    private func encodeRequest(method: String, params: [String: Any]) throws -> Data {
        idLock.lock()
        let reqID = nextRequestID
        nextRequestID &+= 1
        idLock.unlock()

        let envelope: [String: Any] = [
            "id": reqID,
            "method": method,
            "params": params,
        ]
        var data = try JSONSerialization.data(withJSONObject: envelope)
        data.append(0x0A)
        return data
    }

    private static func isUnknownMethodError(_ message: String) -> Bool {
        message.lowercased().contains("unknown method")
    }

    private static func sendAndReceive(
        socketPath: String,
        requestLine: Data,
        timeoutSeconds: TimeInterval
    ) throws -> Data {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw FlockControlClientError.connectionFailed(String(cString: strerror(errno)))
        }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(
            fd,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &noSigPipe,
            socklen_t(MemoryLayout<Int32>.size)
        )

        let clampedTimeout = max(0.1, timeoutSeconds)
        let wholeSeconds = Int(clampedTimeout.rounded(.down))
        let micros = __darwin_suseconds_t(((clampedTimeout - Double(wholeSeconds)) * 1_000_000).rounded())
        var tv = timeval(tv_sec: wholeSeconds, tv_usec: micros)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < maxPathLen else {
            throw FlockControlClientError.invalidSocketPath(socketPath)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxPathLen) { cPtr in
                for (index, byte) in pathBytes.enumerated() {
                    cPtr[index] = CChar(bitPattern: byte)
                }
                cPtr[pathBytes.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectStatus = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectStatus == 0 else {
            throw FlockControlClientError.connectionFailed(String(cString: strerror(errno)))
        }

        try writeAll(fd: fd, data: requestLine)

        guard let response = readSingleLine(fd: fd, maxBytes: 256 * 1024), !response.isEmpty else {
            throw FlockControlClientError.invalidResponse
        }
        return response
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        var writeError: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    writeError = errno
                    return
                }
                offset += written
            }
        }
        if writeError != 0 {
            throw FlockControlClientError.writeFailed(String(cString: strerror(writeError)))
        }
    }

    private static func readSingleLine(fd: Int32, maxBytes: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxBytes {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
                if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                    return Data(buffer[buffer.startIndex..<newlineIndex])
                }
            } else if count == 0 {
                return buffer.isEmpty ? nil : buffer
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        return nil
    }
}
