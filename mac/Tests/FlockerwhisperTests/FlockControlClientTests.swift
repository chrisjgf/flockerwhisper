@testable import FlockerwhisperCore
import Darwin
import XCTest

final class FlockControlClientTests: XCTestCase {
    func testBundleIdDetection() {
        XCTAssertTrue(FlockControlClient.isFlockBundleIdentifier("dev.chrisjgf.flock.mac"))
        XCTAssertTrue(FlockControlClient.isFlockBundleIdentifier("com.alexscott.flock"))
        XCTAssertFalse(FlockControlClient.isFlockBundleIdentifier("com.flockerwhisper.app"))
        XCTAssertFalse(FlockControlClient.isFlockBundleIdentifier("com.google.Chrome"))
        XCTAssertFalse(FlockControlClient.isFlockBundleIdentifier(nil))
    }

    func testRoundTripWithLargePanesResponseAndDeliver() throws {
        let sockPath = "/tmp/fw-test-\(UUID().uuidString).sock"
        defer { unlink(sockPath) }

        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(serverFD, 0)
        defer { Darwin.close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in sockPath.utf8.enumerated() { buf[i] = b }
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(Darwin.listen(serverFD, 4), 0)

        let receivedMethods = LockedArray()
        let serverQueue = DispatchQueue(label: "fw-mock-flock-server")
        let exp = expectation(description: "handled 3 requests")
        exp.expectedFulfillmentCount = 3

        serverQueue.async {
            for _ in 0..<3 {
                let clientFD = Darwin.accept(serverFD, nil, nil)
                guard clientFD >= 0 else { break }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(clientFD, &buf, buf.count)
                if n > 0,
                   let req = try? JSONSerialization.jsonObject(with: Data(buf[0..<n])) as? [String: Any],
                   let method = req["method"] as? String {
                    receivedMethods.append(method)
                    let respObj: [String: Any]
                    if method == "panes.list" {
                        let pad = String(repeating: "x", count: 20_000)
                        respObj = ["id": req["id"] ?? 0, "result": ["focusedPaneId": "pane-abc", "pad": pad]]
                    } else {
                        respObj = ["id": req["id"] ?? 0, "result": ["ok": true]]
                    }
                    var data = try! JSONSerialization.data(withJSONObject: respObj)
                    data.append(0x0A)
                    data.withUnsafeBytes { raw in
                        _ = Darwin.write(clientFD, raw.baseAddress!, data.count)
                    }
                }
                Darwin.close(clientFD)
                exp.fulfill()
            }
        }

        let client = FlockControlClient(socketPath: sockPath)
        XCTAssertEqual(client.focusedPaneId(), "pane-abc")
        XCTAssertTrue(client.setDictationStatus(state: "recording", paneId: "pane-abc", message: "Recording…"))
        XCTAssertTrue(client.deliverDictation(text: "hello world", paneId: "pane-abc"))

        wait(for: [exp], timeout: 3.0)
        XCTAssertEqual(receivedMethods.items, ["panes.list", "dictation.status", "dictation.deliver"])
    }
}

private final class LockedArray: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var items: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
}
