import Network
import XCTest
@testable import PhoneUseRemote

final class RemoteTransportTests: XCTestCase {
    private var listeners: [NWListener] = []

    override func tearDown() {
        listeners.forEach { $0.cancel() }
        listeners.removeAll()
        super.tearDown()
    }

    /// A loopback listener that echoes every message it receives.
    private func echoListener(keys: [RemotePreSharedKey]) async throws -> UInt16 {
        let listener = try NWListener(using: RemoteTransport.parameters(keys: keys), on: .any)
        listeners.append(listener)
        listener.newConnectionHandler = { connection in
            let messages = RemoteMessageConnection(connection)
            Task {
                do {
                    try await messages.start()
                    while true { try await messages.send(messages.receive()) }
                } catch { messages.cancel() }
            }
        }
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return try XCTUnwrap(listener.port?.rawValue)
    }

    private func connect(port: UInt16, key: RemotePreSharedKey) async throws -> RemoteMessageConnection {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                      using: RemoteTransport.parameters(keys: [key]))
        let messages = RemoteMessageConnection(connection)
        try await messages.start(timeout: .seconds(5))
        return messages
    }

    func testOutboxDeliversPostedMessagesInOrder() async throws {
        let key = RemotePreSharedKey(identity: "client-a", key: RemoteTransport.randomKey())
        let client = try await connect(port: try await echoListener(keys: [key]), key: key)
        defer { client.cancel() }
        // Read while sending: the echo server stops reading once its replies back up.
        let reader = Task { () throws -> [RemoteMessageConnection.Message] in
            var received: [RemoteMessageConnection.Message] = []
            for _ in 0..<201 { received.append(try await client.receive(timeout: .seconds(10))) }
            return received
        }
        let outbox = RemoteOutbox(connection: client)
        // Large and small messages mixed: each send takes a different time to hand over.
        for index in 0..<200 {
            if index % 10 == 0 { outbox.post(.binary(Data(repeating: UInt8(index % 256), count: 200_000))) }
            else { outbox.post(json: ClientMessage.touch(.moved, x: Double(index) / 200, y: 0)) }
        }
        try await outbox.send(json: ClientMessage.close)
        let received = try await reader.value
        for (index, message) in received.prefix(200).enumerated() {
            if index % 10 == 0 {
                XCTAssertEqual(message, .binary(Data(repeating: UInt8(index % 256), count: 200_000)))
            } else {
                guard case .json(let data) = message else { return XCTFail("expected JSON at \(index)") }
                XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: data), .touch(.moved, x: Double(index) / 200, y: 0))
            }
        }
        guard case .json(let last) = received.last else { return XCTFail() }
        XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: last), .close)
    }

    func testAReadyConnectionOutlivesItsStartTimeout() async throws {
        let key = RemotePreSharedKey(identity: "client-a", key: RemoteTransport.randomKey())
        let port = try await echoListener(keys: [key])
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!,
                                      using: RemoteTransport.parameters(keys: [key]))
        let client = RemoteMessageConnection(connection)
        defer { client.cancel() }
        try await client.start(timeout: .milliseconds(300))
        try await Task.sleep(for: .milliseconds(600))
        try await client.send(.binary(Data([7])))
        let echoed = try await client.receive(timeout: .seconds(5))
        XCTAssertEqual(echoed, .binary(Data([7])))
    }

    func testListenerAcceptsEachClientKeyAndRejectsUnknownOnes() async throws {
        let first = RemotePreSharedKey(identity: "client-a", key: RemoteTransport.randomKey())
        let second = RemotePreSharedKey(identity: "client-b", key: RemoteTransport.randomKey())
        let pairing = RemotePreSharedKey(identity: "pair:1234", key: RemoteTransport.randomKey())
        let port = try await echoListener(keys: [first, second, pairing])

        for key in [first, second, pairing] {
            let client = try await connect(port: port, key: key)
            let payload = Data("hello \(key.identity)".utf8)
            try await client.send(.binary(payload))
            let echoed = try await client.receive()
            XCTAssertEqual(echoed, .binary(payload), key.identity)
            try await client.send(.json(Data("{}".utf8)))
            let json = try await client.receive()
            XCTAssertEqual(json, .json(Data("{}".utf8)))
            client.cancel()
        }

        let forged = [
            RemotePreSharedKey(identity: "client-a", key: RemoteTransport.randomKey()),
            RemotePreSharedKey(identity: "client-c", key: first.key),
        ]
        for key in forged {
            do {
                let client = try await connect(port: port, key: key)
                // Some failures surface only once data flows.
                try await client.send(.json(Data("{}".utf8)))
                _ = try await client.receive()
                XCTFail("\(key.identity) should be rejected")
            } catch {}
        }
    }

    func testLargeBinaryMessagesSurviveFraming() async throws {
        let key = RemotePreSharedKey(identity: "client", key: RemoteTransport.randomKey())
        let port = try await echoListener(keys: [key])
        let client = try await connect(port: port, key: key)
        defer { client.cancel() }
        let payload = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try await client.send(.binary(payload))
        let echoed = try await client.receive()
        XCTAssertEqual(echoed, .binary(payload))
    }

    func testOutboxCoalescesPendingTouchMovesWithoutReorderingBoundaries() async throws {
        let key = RemotePreSharedKey(identity: "client-a", key: RemoteTransport.randomKey())
        let client = try await connect(port: try await echoListener(keys: [key]), key: key)
        defer { client.cancel() }
        let outbox = RemoteOutbox(connection: client)
        // Queue a large frame ahead of a burst of touch moves so the moves queue up and coalesce.
        outbox.post(.binary(Data(repeating: 0xAA, count: 512_000)))
        outbox.post(json: ClientMessage.touch(.began, x: 0.1, y: 0.1))
        for step in 1...40 {
            outbox.post(json: ClientMessage.touch(.moved, x: Double(step) / 40.0, y: 0.5), coalesceKey: "touch.moved")
        }
        outbox.post(json: ClientMessage.touch(.ended, x: 1.0, y: 0.5))
        try await outbox.send(json: ClientMessage.close)

        var decoded: [ClientMessage] = []
        while true {
            let message = try await client.receive(timeout: .seconds(5))
            guard case .json(let data) = message else { continue }
            let item = try RemoteCoding.decode(ClientMessage.self, from: data)
            decoded.append(item)
            if item == .close { break }
        }
        XCTAssertEqual(decoded.first, .touch(.began, x: 0.1, y: 0.1))
        XCTAssertEqual(decoded.dropLast().last, .touch(.ended, x: 1.0, y: 0.5))
        let moves = decoded.compactMap { msg -> Double? in
            if case .touch(.moved, let x, _) = msg { return x } else { return nil }
        }
        XCTAssertFalse(moves.isEmpty)
        XCTAssertEqual(moves.last, 1.0, "the latest move position is never lost")
        XCTAssertLessThan(moves.count, 40, "burst moves coalesce while earlier traffic is sending")
    }
}
