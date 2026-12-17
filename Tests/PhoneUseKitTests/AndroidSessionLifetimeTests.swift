import Darwin
import Foundation
import XCTest
@testable import PhoneUseKit

/// An Android session's screenshots and coordinates carry a geometry token from the daemon worker
/// that opened it. When that worker exits and a new one starts, reusing the cached session made
/// every screenshot and tap fail as a "rotation", and reconnecting handed the same session back.
final class AndroidSessionLifetimeTests: XCTestCase {
    private let udid = "android:324661955063"
    private var daemon: FakeAndroidDaemon!
    private var hub: DeviceHub!

    override func setUp() async throws {
        daemon = try FakeAndroidDaemon(udid: udid)
        hub = DeviceHub(daemon: try await DaemonClient.connect(socket: daemon.path))
    }

    override func tearDown() {
        daemon.stop()
    }

    func testRunningWorkerKeepsTheCachedSession() async throws {
        let first = try await hub.session(for: udid)
        let again = try await hub.session(for: udid)
        XCTAssertTrue(first === again)
        try await again.tap(x: 0.5, y: 0.5)
        XCTAssertEqual(daemon.workersStarted, 1)
    }

    func testSessionIsOpenedAgainAfterItsWorkerExits() async throws {
        let first = try await hub.session(for: udid)
        try await first.tap(x: 0.5, y: 0.5)
        // The phone dropped off ADB for a moment; the daemon stopped its worker.
        daemon.stopWorker()

        let reconnected = try await hub.session(for: udid)
        XCTAssertFalse(first === reconnected)
        try await reconnected.tap(x: 0.5, y: 0.5)
        XCTAssertEqual(daemon.taps.last, daemon.currentGeometryID)
    }

    func testSessionRejectedByAReplacementWorkerIsOpenedAgain() async throws {
        let first = try await hub.session(for: udid)
        // Another client started a new worker before this process noticed the old one was gone.
        daemon.replaceWorker()
        do {
            try await first.tap(x: 0.5, y: 0.5)
            XCTFail("a replacement worker must reject the old session's coordinates")
        } catch DeviceHubError.daemon(let code, _) {
            XCTAssertEqual(code, "sessionExpired")
        }

        let reconnected = try await hub.session(for: udid)
        XCTAssertFalse(first === reconnected)
        try await reconnected.tap(x: 0.5, y: 0.5)
        XCTAssertEqual(daemon.taps.last, daemon.currentGeometryID)
    }
}

/// Speaks the daemon's line protocol for one Android phone. Like the supervisor, a command for a
/// phone without a running worker starts one, and each worker issues its own geometry token.
private final class FakeAndroidDaemon: @unchecked Sendable {
    let path = NSTemporaryDirectory() + "hub-\(UUID().uuidString.prefix(8)).sock"
    private let udid: String
    private let listener: Int32
    private let lock = NSLock()
    private var generation = 0
    private var running = false
    private var tapTokens: [String] = []

    init(udid: String) throws {
        self.udid = udid
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            _ = path.utf8CString.withUnsafeBytes { buffer.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        let listener = listener
        Thread { [weak self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread { self?.serve(client) }.start()
            }
        }.start()
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(path)
    }

    var workersStarted: Int { lock.withLock { generation } }
    var currentGeometryID: String { lock.withLock { "geometry-\(generation)" } }
    var taps: [String] { lock.withLock { tapTokens } }

    func stopWorker() { lock.withLock { running = false } }

    func replaceWorker() {
        lock.withLock {
            generation += 1
            running = true
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(client, &chunk, chunk.count)
            guard count > 0 else { return }
            pending.append(contentsOf: chunk[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = message["id"] else { continue }
                var reply = handle(message["method"] as? String ?? "", message["params"] as? [String: Any] ?? [:])
                reply["id"] = id
                guard var data = try? JSONSerialization.data(withJSONObject: reply) else { return }
                data.append(0x0A)
                let written = data.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                guard written == data.count else { return }
            }
        }
    }

    private func handle(_ method: String, _ params: [String: Any]) -> [String: Any] {
        lock.withLock {
            switch method {
            case "listDevices":
                return ["result": ["devices": [["udid": udid, "platform": "android", "connection": "usb",
                                                 "name": "NX732J", "productVersion": "15", "state": "ready",
                                                 "session": running ? "open" : "closed"]]]]
            case "openDevice":
                startWorkerIfNeeded()
                return ["result": ["udid": udid, "productVersion": "15", "services": [String](),
                                   "display": ["pixelWidth": 1188, "pixelHeight": 2790, "pointScale": 1,
                                               "androidRotation": 0, "geometryID": "geometry-\(generation)"]]]
            case "androidCommand":
                startWorkerIfNeeded()
                let action = params["action"] as? String
                if action == "release" { return ["result": [String: Any]()] }
                let token = params["geometryID"] as? String
                guard token == "geometry-\(generation)" else {
                    return ["error": ["code": "sessionExpired", "message": "opened before the device reconnected"]]
                }
                if action == "tap", let token { tapTokens.append(token) }
                return ["result": [String: Any]()]
            default:
                return ["error": ["code": "unknownMethod", "message": method]]
            }
        }
    }

    private func startWorkerIfNeeded() {
        guard !running else { return }
        generation += 1
        running = true
    }
}
