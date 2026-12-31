import Darwin
import Foundation

/// Lightweight Unix-domain JSON-RPC client for Flock.app's local control bridge (`~/.config/flock/control.sock`).
/// Lets Flockerwhisper lock the exact Flock chat where dictation started, keep Enter/Return blocked
/// while recording/transcribing, and auto-insert the final transcript inline into that chat.
public struct FlockControlClient: Sendable {
    public static var defaultSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/flock/control.sock")
            .path
    }

    public let socketPath: String

    public init(socketPath: String = Self.defaultSocketPath) {
        self.socketPath = socketPath
    }

    public var isAvailable: Bool {
        FileManager.default.fileExists(atPath: socketPath)
    }

    public static func isFlockBundleIdentifier(_ bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased(), !id.isEmpty else { return false }
        if id == "com.flockerwhisper.app" { return false }
        return id.contains(".flock") || id == "dev.chrisjgf.flock.mac"
    }

    /// Returns the currently focused pane ID in Flock, or `nil` if unavailable / native editor focused.
    public func focusedPaneId() -> String? {
        guard let resp = send(method: "panes.list", params: [:]),
              let result = resp["result"] as? [String: Any] else {
            return nil
        }
        let id = (result["focusedPaneId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (id?.isEmpty == false) ? id : nil
    }

    /// Updates Flock's dictation guard lock (`recording`, `transcribing`, `inserting`, or `idle`).
    @discardableResult
    public func setDictationStatus(
        state: String,
        paneId: String? = nil,
        message: String? = nil,
        timeoutSeconds: Int = 180
    ) -> Bool {
        var params: [String: Any] = [
            "state": state,
            "timeoutSeconds": timeoutSeconds,
        ]
        if let paneId, !paneId.isEmpty {
            params["paneId"] = paneId
        }
        if let message, !message.isEmpty {
            params["message"] = message
        }
        guard let resp = send(method: "dictation.status", params: params),
              let result = resp["result"] as? [String: Any] else {
            return false
        }
        return (result["ok"] as? Bool) ?? false
    }

    /// Focuses the exact target pane (if provided) and inserts the transcript inline without submitting.
    @discardableResult
    public func deliverDictation(
        text: String,
        paneId: String? = nil,
        focus: Bool = true,
        singleLine: Bool = true,
        leadingSpace: Bool = false,
        settleMs: Int = 180
    ) -> Bool {
        var params: [String: Any] = [
            "text": text,
            "focus": focus,
            "singleLine": singleLine,
            "leadingSpace": leadingSpace,
            "settleMs": settleMs,
        ]
        if let paneId, !paneId.isEmpty {
            params["paneId"] = paneId
        }
        guard let resp = send(method: "dictation.deliver", params: params),
              let result = resp["result"] as? [String: Any] else {
            return false
        }
        return (result["ok"] as? Bool) ?? false
    }

    // MARK: - Unix Socket Plumbing

    private func send(method: String, params: [String: Any]) -> [String: Any]? {
        guard isAvailable else { return nil }

        let request: [String: Any] = [
            "id": Int(Date().timeIntervalSince1970 * 1000) & 0x7FFF_FFFF,
            "method": method,
            "params": params,
        ]
        guard var payload = try? JSONSerialization.data(withJSONObject: request) else {
            return nil
        }
        payload.append(0x0A)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else { return nil }

        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, b) in bytes.enumerated() {
                buf[idx] = b
            }
        }

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        guard Self.writeAll(fd: fd, data: payload),
              let responseData = Self.readSingleLine(fd: fd, maxBytes: 4 * 1024 * 1024),
              let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += written
            }
            return true
        }
    }

    private static func readSingleLine(fd: Int32, maxBytes: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while buffer.count < maxBytes {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                buffer.append(chunk, count: count)
                if let nl = buffer.firstIndex(of: 0x0A) {
                    return Data(buffer[buffer.startIndex..<nl])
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
