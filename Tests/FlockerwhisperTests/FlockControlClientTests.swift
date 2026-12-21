import Darwin
import FlockerwhisperCore
import Foundation
import XCTest

final class FlockControlClientTests: XCTestCase {
    private var tempDir: URL!
    private var socketPath: String!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("flkw-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        socketPath = tempDir.appendingPathComponent("control.sock").path
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testMatchesFlockAppAndExcludesFlockerwhisper() {
        XCTAssertTrue(FlockControlClient.matchesFlockApp(
            localizedName: "Flock",
            bundleIdentifier: "com.mitchellh.ghostty",
            bundleFileName: "Flock.app"
        ))
        XCTAssertTrue(FlockControlClient.matchesFlockApp(
            localizedName: "Ghostty[DEBUG]",
            bundleIdentifier: "com.mitchellh.ghostty.debug",
            bundleFileName: "Ghostty.app"
        ))
        XCTAssertFalse(FlockControlClient.matchesFlockApp(
            localizedName: "Flockerwhisper",
            bundleIdentifier: "com.flockerwhisper.app",
            bundleFileName: "Flockerwhisper.app"
        ))
        XCTAssertFalse(FlockControlClient.matchesFlockApp(
            localizedName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            bundleFileName: "Safari.app"
        ))
    }

    func testPingAndDictationLifecycleOverUnixSocket() async throws {
        let server = try MockFlockControlServer(socketPath: socketPath) { method, params in
            switch method {
            case "ping":
                return [
                    "result": [
                        "app": "flock-mac",
                        "version": "0.10.1",
                        "protocol": 2,
                        "capabilities": ["pane.insert", "dictation.status", "dictation.deliver"],
                    ]
                ]
            case "dictation.status":
                return [
                    "result": [
                        "ok": true,
                        "state": (params["state"] as? String) ?? "idle",
                        "locked": (params["state"] as? String) != "idle",
                    ]
                ]
            case "dictation.deliver":
                return [
                    "result": [
                        "ok": true,
                        "target": "focused-surface",
                        "submitted": false,
                    ]
                ]
            default:
                return ["error": ["message": "Unknown method: \(method)"]]
            }
        }
        defer { server.stop() }

        let client = FlockControlClient(socketPath: socketPath)
        XCTAssertTrue(client.isSocketAvailable())

        let ping = try await client.ping()
        XCTAssertEqual(ping.app, "flock-mac")
        XCTAssertEqual(ping.protocolVersion, 2)
        XCTAssertTrue(ping.supportsInlineDictation)

        let locked = await client.setDictationStatus(.recording, message: "Recording voice…")
        XCTAssertTrue(locked)

        let delivered = try await client.deliverInlineText("hello world")
        XCTAssertEqual(delivered.target, "focused-surface")
        XCTAssertFalse(delivered.submitted)

        XCTAssertEqual(server.recordedMethods, ["ping", "dictation.status", "dictation.deliver"])
    }

    func testDeliverInlineTextFallsBackToPaneInsert() async throws {
        let server = try MockFlockControlServer(socketPath: socketPath) { method, _ in
            switch method {
            case "pane.insert":
                return [
                    "result": [
                        "ok": true,
                        "target": "local::pane-1",
                        "submitted": false,
                    ]
                ]
            default:
                return ["error": ["message": "Unknown method: \(method)"]]
            }
        }
        defer { server.stop() }

        let client = FlockControlClient(socketPath: socketPath)
        let result = try await client.deliverInlineText("fallback inline text")
        XCTAssertEqual(result.target, "local::pane-1")
        XCTAssertFalse(result.submitted)
        XCTAssertEqual(server.recordedMethods, ["dictation.deliver", "pane.insert"])
    }

    func testDeliverInlineTextReportsUnsupportedOnOlderFlockServer() async throws {
        let server = try MockFlockControlServer(socketPath: socketPath) { method, _ in
            ["error": ["message": "Unknown method: \(method)"]]
        }
        defer { server.stop() }

        let client = FlockControlClient(socketPath: socketPath)
        do {
            _ = try await client.deliverInlineText("should fall back to clipboard")
            XCTFail("Expected unsupportedByServer error")
        } catch let error as FlockControlClientError {
            XCTAssertEqual(error, .unsupportedByServer)
        }
        XCTAssertEqual(server.recordedMethods, ["dictation.deliver", "pane.insert"])
    }
}

// MARK: - Minimal POSIX Unix Socket Mock Server

private final class MockFlockControlServer: @unchecked Sendable {
    private let listenFD: Int32
    private let socketPath: String
    private let lock = NSLock()
    private var _recordedMethods: [String] = []
    private var stopped = false

    var recordedMethods: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedMethods
    }

    init(
        socketPath: String,
        handler: @escaping @Sendable (_ method: String, _ params: [String: Any]) -> [String: Any]
    ) throws {
        self.socketPath = socketPath
        Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "MockFlockControlServer", code: Int(errno))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { cPtr in
                for (idx, b) in bytes.enumerated() {
                    cPtr[idx] = CChar(bitPattern: b)
                }
                cPtr[bytes.count] = 0
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockFlockControlServer", code: Int(errno))
        }

        self.listenFD = fd

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let self {
                let clientFD = Darwin.accept(fd, nil, nil)
                if clientFD < 0 {
                    if self.isStopped { break }
                    continue
                }
                defer { Darwin.close(clientFD) }

                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = Darwin.read(clientFD, &chunk, chunk.count)
                    if n <= 0 { break }
                    buffer.append(chunk, count: n)
                    if let nl = buffer.firstIndex(of: 0x0A) {
                        buffer = Data(buffer[..<nl])
                        break
                    }
                }

                guard let req = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any],
                      let method = req["method"] as? String
                else {
                    continue
                }

                self.lock.lock()
                self._recordedMethods.append(method)
                self.lock.unlock()

                let params = (req["params"] as? [String: Any]) ?? [:]
                var response = handler(method, params)
                if let reqID = req["id"] {
                    response["id"] = reqID
                }

                if var responseData = try? JSONSerialization.data(withJSONObject: response) {
                    responseData.append(0x0A)
                    responseData.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var offset = 0
                        while offset < responseData.count {
                            let written = Darwin.write(clientFD, base.advanced(by: offset), responseData.count - offset)
                            if written <= 0 { break }
                            offset += written
                        }
                    }
                }
            }
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        Darwin.unlink(socketPath)
    }
}
