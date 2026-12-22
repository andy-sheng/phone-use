import Darwin
import Foundation
import Network
import XCTest
@testable import PhoneUseKit

final class RemoteXPCConnectionTests: XCTestCase {
    /// A peer that completes the HTTP/2 handshake, reads everything, and never grants more
    /// flow-control window, like a device HID service that stopped consuming input.
    private final class StalledPeer: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "remotexpc.test.peer")
        private var accepted: [NWConnection] = []

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.accepted.append(connection)
                connection.start(queue: self.queue)
                connection.send(content: HTTP2Frame.settings([]).serialized(), completion: .idempotent)
                self.drain(connection)
            }
        }

        private func drain(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, done, error in
                if !done, error == nil { self?.drain(connection) }
            }
        }

        func start() async throws -> UInt16 {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
                let resumed = Resumed()
                listener.stateUpdateHandler = { [listener] state in
                    switch state {
                    case .ready:
                        if resumed.claim() { continuation.resume(returning: listener.port!.rawValue) }
                    case .failed(let error):
                        if resumed.claim() { continuation.resume(throwing: error) }
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() {
            queue.sync { accepted.forEach { $0.cancel() } }
            listener.cancel()
        }
    }

    func testSendFailsInsteadOfWaitingForeverWhenThePeerStopsGrantingWindow() async throws {
        let peer = try StalledPeer()
        let port = try await peer.start()
        addTeardownBlock { peer.stop() }
        let connection = RemoteXPCConnection(port: port)
        try await connection.connect()

        // The handshake used part of the default 65,535-byte connection window. Messages larger
        // than what is left exhaust it, so a later send can only wait for a WINDOW_UPDATE.
        let message: PhoneUseKit.XPCDictionary = ["payload": .string(String(repeating: "x", count: 20_000))]
        let started = ContinuousClock.now
        var failure: Error?
        do {
            for _ in 0..<8 { try await connection.send(message, timeout: .milliseconds(300)) }
        } catch {
            failure = error
        }

        guard case DeviceHubError.timeout = try XCTUnwrap(failure) else {
            return XCTFail("Expected a send timeout, got \(String(describing: failure))")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        let isOpen = await connection.isOpen
        XCTAssertFalse(isOpen, "A stalled channel must be reported closed so the caller reopens it")
    }

    func testConnectFailsWhenTheDeviceBehindTheRelayNeverAnswers() async throws {
        let device = try FakeDeviceService()
        addTeardownBlock { device.stop() }
        device.acceptsHandshakes = false
        let connection = RemoteXPCConnection(port: try await device.start())
        do {
            try await connection.connect(timeout: .milliseconds(300))
            XCTFail("a handshake nobody answers must not leave the caller waiting")
        } catch DeviceHubError.timeout {}
    }

    func testAnIdleConnectionTheDeviceStillServesIsKept() async throws {
        let device = try FakeDeviceService()
        let daemon = try FakeServiceDaemon(port: try await device.start())
        addTeardownBlock { daemon.stop(); device.stop() }
        let channels = ServiceChannels(udid: "test", daemon: try await DaemonClient.connect(socket: daemon.path),
                                       idleCheck: .milliseconds(50))

        try await tap(channels)
        try await Task.sleep(for: .milliseconds(100))
        try await tap(channels)

        try await device.waitForTouches(4)
        XCTAssertEqual(device.connectionCount, 1)
        XCTAssertGreaterThan(device.pings, 0)
        await channels.closeAll()
    }

    /// While the Mac slept the iPhone dropped its idle connections. The daemon's relay kept taking
    /// touches and MCP reported each one as sent, but none reached the phone for two minutes.
    func testTouchesReachTheDeviceAfterItDroppedTheIdleConnection() async throws {
        let device = try FakeDeviceService()
        let daemon = try FakeServiceDaemon(port: try await device.start())
        addTeardownBlock { daemon.stop(); device.stop() }
        let channels = ServiceChannels(udid: "test", daemon: try await DaemonClient.connect(socket: daemon.path),
                                       idleCheck: .milliseconds(50))
        try await tap(channels)
        try await device.waitForTouches(2)

        device.dropConnections()
        try await Task.sleep(for: .milliseconds(100))
        try await tap(channels)

        try await device.waitForTouches(4)
        XCTAssertEqual(device.connectionCount, 2)
        await channels.closeAll()
    }

    private func tap(_ channels: ServiceChannels) async throws {
        try await channels.sendTouch(.began, x: 0.5, y: 0.5)
        try await channels.sendTouch(.ended, x: 0.5, y: 0.5)
    }
}

/// A send-only device service behind the daemon's relay. A dropped connection still accepts every
/// byte, as the relay does, but nothing reaches the service and nothing comes back.
private final class FakeDeviceService: @unchecked Sendable {
    private final class Client {
        let connection: NWConnection
        var buffer = Data()
        var dropped = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "remotexpc.test.device")
    private var clients: [Client] = []
    private var touchCount = 0
    private var pingCount = 0
    var acceptsHandshakes = true

    var connectionCount: Int { queue.sync { clients.count } }
    var pings: Int { queue.sync { pingCount } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let client = Client(connection)
            client.dropped = !self.acceptsHandshakes
            self.clients.append(client)
            connection.start(queue: self.queue)
            if !client.dropped { self.send(.settings([]), to: client) }
            self.receive(client)
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let resumed = Resumed()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: if resumed.claim() { continuation.resume(returning: listener.port!.rawValue) }
                case .failed(let error): if resumed.claim() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func dropConnections() { queue.sync { clients.forEach { $0.dropped = true } } }

    func waitForTouches(_ expected: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<100 where queue.sync(execute: { touchCount }) < expected {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(queue.sync { touchCount }, expected, "touches that reached the device", file: file, line: line)
    }

    func stop() {
        queue.sync { clients.forEach { $0.connection.cancel() } }
        listener.cancel()
    }

    private func send(_ frame: HTTP2Frame, to client: Client) {
        client.connection.send(content: frame.serialized(), completion: .idempotent)
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self else { return }
            if let data, !client.dropped {
                client.buffer.append(data)
                self.parse(client)
            }
            if !done, error == nil { self.receive(client) }
        }
    }

    private func parse(_ client: Client) {
        if client.buffer.starts(with: HTTP2Frame.preface) {
            client.buffer = Data(client.buffer.dropFirst(HTTP2Frame.preface.count))
        }
        while client.buffer.count >= HTTP2Frame.headerSize {
            let header = Data(client.buffer.prefix(HTTP2Frame.headerSize))
            let length = HTTP2Frame.headerSize + HTTP2Frame.payloadLength(header: header)
            guard client.buffer.count >= length else { return }
            let frame = HTTP2Frame.parse(header: header, payload: Data(client.buffer.prefix(length).dropFirst(HTTP2Frame.headerSize)))
            client.buffer = Data(client.buffer.dropFirst(length))
            if frame.kind == .ping {
                pingCount += 1
                send(HTTP2Frame(.ping, flags: HTTP2Frame.ack, stream: 0, payload: frame.payload), to: client)
            } else if frame.kind == .data, let (wrapper, _) = try? XPCCodec.decodeWrapper(frame.payload),
                      case .dictionary(let message) = wrapper.payload, message["payload"]?["send"] != nil {
                touchCount += 1
            }
        }
    }
}

/// Answers the daemon's `openService` with one forwarded port.
private final class FakeServiceDaemon: @unchecked Sendable {
    let path = NSTemporaryDirectory() + "hub-\(UUID().uuidString.prefix(8)).sock"
    private let listener: Int32
    private let port: UInt16

    init(port: UInt16) throws {
        self.port = port
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            path.utf8CString.withUnsafeBytes { buffer.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 4) == 0 else { throw POSIXError(.EADDRINUSE) }
        Thread { [listener, port] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                Thread { Self.serve(client, port: port) }.start()
            }
        }.start()
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
        unlink(path)
    }

    private static func serve(_ client: Int32, port: UInt16) {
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
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = message["id"],
                      var reply = try? JSONSerialization.data(withJSONObject: ["id": id, "result": ["port": Int(port)]]) else { continue }
                reply.append(0x0A)
                _ = reply.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            }
        }
    }
}
