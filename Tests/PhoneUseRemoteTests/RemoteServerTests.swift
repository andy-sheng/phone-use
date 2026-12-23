import Network
import XCTest
@testable import PhoneUseRemote

@MainActor
final class RemoteServerTests: XCTestCase {
    private var servers: [RemoteServer] = []
    private let identity = RemoteClientIdentity(clientID: "client-\(UUID().uuidString.prefix(8))", clientName: "Test iPhone")

    override func tearDown() async throws {
        servers.forEach { $0.stop() }
        servers.removeAll()
        try await super.tearDown()
    }

    private func makeServer(clients: [RemoteClientRecord] = [], hostModel: String? = nil) async throws -> RemoteServer {
        let server = RemoteServer(hostID: "host-1", hostName: "Test Mac", hostModel: hostModel, clients: clients, advertise: false,
                                  addresses: { ["127.0.0.1", "100.64.0.5"] })
        servers.append(server)
        try await server.start()
        return server
    }

    private func endpoints(_ server: RemoteServer) throws -> [NWEndpoint] {
        RemoteClient.endpoints(port: try XCTUnwrap(server.port), addresses: ["127.0.0.1"])
    }

    /// The client can see the TLS rejection before the server's main-actor task
    /// records it. Wait for that task without assuming which callback runs first.
    private func waitForRejectedCode(_ server: RemoteServer, previousFailures: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while server.pairing?.failures == previousFailures, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testPairingWithTheShownCodeYieldsMatchingKeysAndClosesTheWindow() async throws {
        let server = try await makeServer()
        var persisted: [RemoteClientRecord] = []
        server.onClientsChange = { persisted = $0 }
        let code = try await server.openPairingWindow()
        XCTAssertTrue(RemotePairing.isValidCode(code))

        let (host, key) = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: endpoints(server))
        XCTAssertEqual(host.hostID, "host-1")
        XCTAssertEqual(host.hostName, "Test Mac")
        XCTAssertEqual(host.port, server.port)
        XCTAssertEqual(host.addresses, ["127.0.0.1", "100.64.0.5"])
        XCTAssertEqual(key.count, RemoteTransport.keyLength)
        XCTAssertEqual(server.clients.map(\.id), [identity.clientID])
        XCTAssertEqual(server.clients.first?.key, key)
        XCTAssertEqual(server.clients.first?.name, "Test iPhone")
        XCTAssertEqual(persisted, server.clients)
        XCTAssertEqual(server.lastPaired?.id, identity.clientID)
        XCTAssertNil(server.pairing)

        // The code works once: the window closed with the first pairing.
        do {
            _ = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: endpoints(server))
            XCTFail("A closed window must refuse the code")
        } catch {}
    }

    func testPairingAtAnEnteredAddressLearnsWhichMacAnsweredAndConnectsAfterwards() async throws {
        let server = try await makeServer()
        let code = try await server.openPairingWindow()
        let wrong = String(format: "%04d", (Int(code)! + 1) % 10_000)
        let entered = try XCTUnwrap(RemoteClient.endpoint(RemoteAddress(host: "127.0.0.1", port: try XCTUnwrap(server.port))))
        do {
            _ = try await RemoteClient.pair(code: wrong, hostID: nil, identity: identity, endpoints: [entered])
            XCTFail("A wrong code must not pair")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("The pairing code is wrong, or pairing on the Mac has ended"))
        }
        try await waitForRejectedCode(server, previousFailures: 0)
        XCTAssertEqual(server.pairing?.failures, 1, "A wrong code at an address counts like one over Bonjour")

        // Without the Mac's ID the client still pairs, and learns the ID from the Mac.
        let (host, key) = try await RemoteClient.pair(code: code, hostID: nil, identity: identity, endpoints: [entered])
        XCTAssertEqual(host.hostID, "host-1")
        XCTAssertEqual(host.hostName, "Test Mac")
        XCTAssertEqual(host.port, server.port)
        XCTAssertEqual(server.clients.first?.key, key)
        XCTAssertNil(server.pairing)

        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: [entered])
        XCTAssertEqual(session.host.hostID, "host-1")
        session.close()
    }

    func testPairingAndConnectingTellTheIPhoneWhichMacItIs() async throws {
        let server = try await makeServer(hostModel: "Mac Studio (2025)")
        let code = try await server.openPairingWindow()
        let (host, key) = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: endpoints(server))
        XCTAssertEqual(host.hostModel, "Mac Studio (2025)")
        XCTAssertEqual(host.macKind, .macStudio)
        XCTAssertEqual(server.usbOffer.hostModel, "Mac Studio (2025)")

        // A host paired with an older Mac learns the model on its next connection.
        var saved = host
        saved.hostModel = nil
        let session = try await RemoteClient.connect(to: saved, key: key, identity: identity, endpoints: endpoints(server))
        XCTAssertEqual(session.host.hostModel, "Mac Studio (2025)")
        session.close()
    }

    func testPairedClientConnectsAndExchangesMessages() async throws {
        let key = RemoteTransport.randomKey()
        let server = try await makeServer(clients: [RemoteClientRecord(id: identity.clientID, name: "Old name", key: key)])
        var accepted: RemoteServerConnection?
        server.onConnection = { accepted = $0 }
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: try XCTUnwrap(server.port), addresses: ["127.0.0.1"])

        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: endpoints(server))
        defer { session.close() }
        XCTAssertEqual(session.hostName, "Test Mac")
        let connection = try XCTUnwrap(accepted)
        XCTAssertEqual(connection.client.id, identity.clientID)
        XCTAssertEqual(server.clients.first?.name, "Test iPhone")
        XCTAssertNotNil(server.clients.first?.lastSeen)
        XCTAssertEqual(server.connectedClients[identity.clientID], 1)

        try await session.send(.open(deviceID: "android:SERIAL"))
        guard case .json(let request) = try await connection.connection.receive(timeout: .seconds(5)) else { return XCTFail() }
        XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: request), .open(deviceID: "android:SERIAL"))

        let packet = RemoteVideoPacket(key: true, width: 10, height: 20, timestamp: 5, parameterSets: [Data([1, 2])], nalUnits: Data([0, 0, 0, 1, 9]))
        try await connection.connection.send(json: ServerMessage.notice("hi"))
        try await connection.connection.send(.binary(packet.encoded()))
        var iterator = session.events.makeAsyncIterator()
        guard case .message(.notice("hi")) = try await iterator.next() else { return XCTFail("expected notice") }
        guard case .video(let received) = try await iterator.next() else { return XCTFail("expected video") }
        XCTAssertEqual(received, packet)

        server.sessionEnded(clientID: identity.clientID)
        XCTAssertNil(server.connectedClients[identity.clientID])
    }

    func testWrongCodesAreRefusedAndEndTheWindowAfterTheLimit() async throws {
        let server = try await makeServer()
        let code = try await server.openPairingWindow()
        let wrong = String(format: "%04d", (Int(code)! + 1) % 10_000)
        do {
            _ = try await RemoteClient.pair(code: wrong, hostID: "host-1", identity: identity, endpoints: endpoints(server))
            XCTFail("A wrong code must not pair")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("The pairing code is wrong, or pairing on the Mac has ended"))
        }
        try await waitForRejectedCode(server, previousFailures: 0)
        XCTAssertEqual(server.pairing?.failures, 1)
        XCTAssertTrue(server.clients.isEmpty)

        for previous in 1..<RemoteServer.maximumPairingFailures {
            _ = try? await RemoteClient.pair(code: wrong, hostID: "host-1", identity: identity, endpoints: endpoints(server))
            try await waitForRejectedCode(server, previousFailures: previous)
            if previous + 1 < RemoteServer.maximumPairingFailures {
                XCTAssertEqual(server.pairing?.failures, previous + 1)
            }
        }
        XCTAssertNil(server.pairing, "Too many failures end the window")
        do {
            _ = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: endpoints(server))
            XCTFail("The right code no longer works once the window ended")
        } catch {}
    }

    func testAWrongCodeOverBonjourIsRefusedPromptlyAndCountsOnce() async throws {
        let name = "PhoneUse Test \(UUID().uuidString.prefix(8))"
        let server = RemoteServer(hostID: "host-1", hostName: name, clients: [], advertise: true, addresses: { ["127.0.0.1"] })
        servers.append(server)
        try await server.start()
        let code = try await server.openPairingWindow()
        let wrong = String(format: "%04d", (Int(code)! + 1) % 10_000)
        let service = NWEndpoint.service(name: name, type: RemoteTransport.serviceType, domain: "local.", interface: nil)

        let started = ContinuousClock.now
        do {
            _ = try await RemoteClient.pair(code: wrong, hostID: "host-1", identity: identity, endpoints: [service])
            XCTFail("A wrong code must not pair")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("The pairing code is wrong, or pairing on the Mac has ended"), "Not a timeout")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.pairing?.failures, 1, "The address lookup is not a guess, and the guess is not retried")

        let (host, _) = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: [service])
        XCTAssertEqual(host.hostName, name)
    }

    func testPairingTheWrongMacOrWithAMalformedCodeFailsBeforePairing() async throws {
        let server = try await makeServer()
        let code = try await server.openPairingWindow()
        // A different host ID derives a different key, so the TLS handshake fails.
        do {
            _ = try await RemoteClient.pair(code: code, hostID: "other-host", identity: identity, endpoints: endpoints(server))
            XCTFail("Another Mac's code must not pair")
        } catch {}
        do {
            _ = try await RemoteClient.pair(code: "12a4", hostID: "host-1", identity: identity, endpoints: endpoints(server))
            XCTFail("Malformed codes are refused locally")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("Enter the 4 digits shown on the Mac"))
        }
        XCTAssertTrue(server.clients.isEmpty)
    }

    func testRemovedClientsCanNoLongerConnect() async throws {
        let key = RemoteTransport.randomKey()
        let server = try await makeServer(clients: [RemoteClientRecord(id: identity.clientID, name: "iPhone", key: key)])
        var removed: [String] = []
        server.onClientRemoved = { removed.append($0) }
        server.removeClient(identity.clientID)
        XCTAssertEqual(removed, [identity.clientID])
        try await Task.sleep(for: .milliseconds(300))
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: try XCTUnwrap(server.port), addresses: ["127.0.0.1"])
        // An address that never answers does not hold up the Mac's refusal.
        let silent = NWEndpoint.hostPort(host: "192.0.2.1", port: 9)
        let started = ContinuousClock.now
        do {
            let session = try await RemoteClient.connect(to: host, key: key, identity: identity,
                                                         endpoints: endpoints(server) + [silent])
            session.close()
            XCTFail("A removed client must be refused")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected(RemoteClient.forgottenMessage))
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
    }

    func testAClientCannotClaimAnotherClientsIdentity() async throws {
        let mine = RemoteTransport.randomKey()
        let server = try await makeServer(clients: [
            RemoteClientRecord(id: identity.clientID, name: "Mine", key: mine),
            RemoteClientRecord(id: "victim", name: "Victim", key: RemoteTransport.randomKey()),
        ])
        // TLS accepts this client's own key, but the hello names another client.
        let connection = try await RemoteClient.connectFirst(try endpoints(server),
                                                             key: RemotePreSharedKey(identity: identity.clientID, key: mine))
        defer { connection.cancel() }
        guard case .json(let data) = try await connection.receive(timeout: .seconds(5)),
              case .challenge(let nonce, _, _, _) = try RemoteCoding.decode(ServerMessage.self, from: data) else { return XCTFail() }
        try await connection.send(json: ClientMessage.hello(clientID: "victim", proof: RemoteProof.make(key: mine, nonce: nonce, clientID: "victim"),
                                                            clientName: "x"))
        guard case .json(let reply) = try await connection.receive(timeout: .seconds(5)),
              case .error(_, fatal: true) = try RemoteCoding.decode(ServerMessage.self, from: reply) else { return XCTFail("expected refusal") }
        XCTAssertTrue(server.connectedClients.isEmpty)
    }

    /// A plain listener holding a port, as another app would.
    private func occupiedPort() async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { $0.cancel() }
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: .main)
        }
        return (listener, try XCTUnwrap(listener.port?.rawValue))
    }

    private func freePort() async throws -> UInt16 {
        let (listener, port) = try await occupiedPort()
        listener.cancel()
        try await Task.sleep(for: .milliseconds(100))
        return port
    }

    func testAChosenPortMovesTheListenerWithoutDroppingSessions() async throws {
        let key = RemoteTransport.randomKey()
        let server = try await makeServer(clients: [RemoteClientRecord(id: identity.clientID, name: "iPhone", key: key)])
        var accepted: RemoteServerConnection?
        server.onConnection = { accepted = $0 }
        let oldPort = try XCTUnwrap(server.port)
        let saved = RemoteHost(hostID: "host-1", hostName: "Old name", port: oldPort, addresses: ["127.0.0.1"])
        let session = try await RemoteClient.connect(to: saved, key: key, identity: identity, endpoints: endpoints(server))
        defer { session.close() }
        // The Mac describes itself as it is now; the client saves that for next time.
        XCTAssertEqual(session.host, RemoteHost(hostID: "host-1", hostName: "Test Mac", port: oldPort,
                                                addresses: ["127.0.0.1", "100.64.0.5"], pairedAt: saved.pairedAt))

        let newPort = try await freePort()
        try await server.setFixedPort(newPort)
        XCTAssertEqual(server.port, newPort)
        XCTAssertEqual(server.fixedPort, newPort)

        // The session opened on the old port carries on.
        try await XCTUnwrap(accepted).connection.send(json: ServerMessage.notice("still here"))
        var iterator = session.events.makeAsyncIterator()
        guard case .message(.notice("still here")) = try await iterator.next() else { return XCTFail("expected notice") }

        let moved = try await RemoteClient.connect(to: session.host, key: key, identity: identity,
                                                   endpoints: RemoteClient.endpoints(port: newPort, addresses: ["127.0.0.1"]))
        moved.close()
        XCTAssertEqual(moved.host.port, newPort)
        do {
            let stale = try await RemoteClient.connect(to: saved, key: key, identity: identity,
                                                       endpoints: RemoteClient.endpoints(port: oldPort, addresses: ["127.0.0.1"]))
            stale.close()
            XCTFail("The old port must no longer listen")
        } catch {}

        // Key changes stay on the chosen port; going back to automatic keeps it too.
        _ = try await server.openPairingWindow()
        XCTAssertEqual(server.port, newPort)
        try await server.setFixedPort(nil)
        XCTAssertNil(server.fixedPort)
        XCTAssertEqual(server.port, newPort)
    }

    func testABusyPortIsRefusedAndTheListenerStaysWhereItWas() async throws {
        let server = try await makeServer()
        let port = server.port
        let (occupant, busy) = try await occupiedPort()
        defer { occupant.cancel() }
        do {
            try await server.setFixedPort(busy)
            XCTFail("A busy port must be refused")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("Port \(busy) is used by another program. Choose a different port"))
        }
        do {
            try await server.setFixedPort(80)
            XCTFail("A privileged port must be refused")
        } catch {}
        XCTAssertEqual(server.port, port)
        XCTAssertNil(server.fixedPort)

        // The listener still works, including after a key change.
        let code = try await server.openPairingWindow()
        XCTAssertEqual(server.port, port)
        _ = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity, endpoints: endpoints(server))
    }

    func testStartingOnABusyChosenPortFailsButABusyRememberedPortIsReplaced() async throws {
        let (occupant, busy) = try await occupiedPort()
        defer { occupant.cancel() }
        let fixed = RemoteServer(hostID: "host-1", hostName: "Test Mac", clients: [], fixedPort: busy, advertise: false)
        servers.append(fixed)
        do {
            try await fixed.start()
            XCTFail("A busy chosen port must not be swapped for another")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected("Port \(busy) is used by another program. Choose a different port"))
        }
        XCTAssertFalse(fixed.isRunning)
        XCTAssertNil(fixed.port)

        let remembered = RemoteServer(hostID: "host-1", hostName: "Test Mac", clients: [], preferredPort: busy, advertise: false)
        servers.append(remembered)
        try await remembered.start()
        XCTAssertNotNil(remembered.port)
        XCTAssertNotEqual(remembered.port, busy)
    }

    func testTwoServersCannotShareAChosenPort() async throws {
        let port = try await freePort()
        let first = RemoteServer(hostID: "host-1", hostName: "Test Mac", clients: [], fixedPort: port, advertise: false)
        servers.append(first)
        try await first.start()
        XCTAssertEqual(first.port, port)
        let second = RemoteServer(hostID: "host-2", hostName: "Other Mac", clients: [], fixedPort: port, advertise: false)
        servers.append(second)
        do {
            try await second.start()
            XCTFail("A port in use by another PhoneUse must be refused")
        } catch {}
    }

    func testListenerKeepsItsPortAcrossKeyChanges() async throws {
        let server = try await makeServer()
        let port = server.port
        _ = try await server.openPairingWindow()
        XCTAssertEqual(server.port, port)
        server.closePairingWindow()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.port, port)
    }
}
