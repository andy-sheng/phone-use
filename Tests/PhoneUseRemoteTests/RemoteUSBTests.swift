import Network
import XCTest
@testable import PhoneUseRemote

/// Stands in for usbmuxd: one attached device whose port is the iPhone listener on loopback.
private final class LoopbackUSBSource: RemoteUSBDeviceSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _port: UInt16?
    private var continuations: [AsyncThrowingStream<RemoteUSBDeviceEvent, Error>.Continuation] = []
    private var attached = true

    /// The iPhone listener's port; nil refuses connections like a device without the app.
    var port: UInt16? {
        get { lock.withLock { _port } }
        set { lock.withLock { _port = newValue } }
    }

    func events() -> AsyncThrowingStream<RemoteUSBDeviceEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<RemoteUSBDeviceEvent, Error>.makeStream()
        lock.withLock {
            continuations.append(continuation)
            if attached { continuation.yield(.attached(id: 7, serial: "SERIAL-7")) }
        }
        return stream
    }

    func detach() {
        lock.withLock {
            attached = false
            for continuation in continuations { continuation.yield(.detached(id: 7)) }
        }
    }

    func connect(deviceID: Int, port _: UInt16) async throws -> NWConnection {
        guard deviceID == 7, let port, let value = NWEndpoint.Port(rawValue: port) else {
            throw RemoteError.connectionFailed("refused")
        }
        let connection = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: value), using: .tcp)
        try await RemoteSocket.start(connection)
        return connection
    }
}

@MainActor
final class RemoteUSBTests: XCTestCase {
    private var servers: [RemoteServer] = []
    private var listeners: [RemoteUSBListener] = []
    private let identity = RemoteClientIdentity(clientID: "client-\(UUID().uuidString.prefix(8))", clientName: "Test iPhone")

    override func tearDown() async throws {
        servers.forEach { $0.stop() }
        servers.removeAll()
        listeners.forEach { $0.stop() }
        listeners.removeAll()
        try await super.tearDown()
    }

    private func makeServer(source: LoopbackUSBSource, clients: [RemoteClientRecord] = []) async throws -> RemoteServer {
        let server = RemoteServer(hostID: "host-1", hostName: "Test Mac", clients: clients, advertise: false, usb: source,
                                  addresses: { ["127.0.0.1"] })
        server.usbRetryDelay = .milliseconds(50)
        servers.append(server)
        try await server.start()
        return server
    }

    private func makeListener(for source: LoopbackUSBSource) async throws -> RemoteUSBListener {
        let usb = RemoteUSBListener(port: 0)
        listeners.append(usb)
        usb.start()
        try await waitUntil { usb.port != nil }
        source.port = usb.port
        return usb
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, timeout: Duration = .seconds(5),
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAnIPhoneOnUSBPairsAndConnectsThroughTheCable() async throws {
        let source = LoopbackUSBSource()
        let server = try await makeServer(source: source)
        // The app opens after the device was attached: the Mac keeps trying until it listens.
        try await Task.sleep(for: .milliseconds(150))
        let usb = try await makeListener(for: source)
        try await waitUntil { usb.offers == [RemoteUSBOffer(hostID: "host-1", hostName: "Test Mac", pairing: false)] }
        XCTAssertEqual(server.usbDevices, ["SERIAL-7"])
        // The offer tells the iPhone how the Mac lists it, so the app can tell itself apart.
        XCTAssertEqual(usb.thisDeviceID, "SERIAL-7")

        let code = try await server.openPairingWindow()
        try await waitUntil { usb.offer(for: "host-1")?.pairing == true }
        let (host, key) = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity,
                                                      endpoints: [usb.tunnel(to: "host-1")])
        XCTAssertEqual(host.hostID, "host-1")
        XCTAssertEqual(server.clients.first?.key, key)
        // A claimed connection is replaced, and the closed window reaches the new one.
        try await waitUntil { usb.offer(for: "host-1")?.pairing == false }

        var accepted: RemoteServerConnection?
        server.onConnection = { accepted = $0 }
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: [usb.tunnel(to: "host-1")])
        defer { session.close() }
        let connection = try XCTUnwrap(accepted)
        XCTAssertTrue(connection.overUSB)
        XCTAssertEqual(server.connectedClients[identity.clientID], 1)
        XCTAssertEqual(server.usbConnectedClients[identity.clientID], 1)

        // Both directions, with a payload larger than one splice chunk.
        try await session.send(.open(deviceID: "ios:DEVICE"))
        guard case .json(let request) = try await connection.connection.receive(timeout: .seconds(5)) else { return XCTFail() }
        XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: request), .open(deviceID: "ios:DEVICE"))
        let nalUnits = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let packet = RemoteVideoPacket(key: true, width: 10, height: 20, timestamp: 5, parameterSets: [Data([1, 2])], nalUnits: nalUnits)
        try await connection.connection.send(.binary(packet.encoded()))
        var iterator = session.events.makeAsyncIterator()
        guard case .video(let received) = try await iterator.next() else { return XCTFail("expected video") }
        XCTAssertEqual(received, packet)

        server.sessionEnded(clientID: identity.clientID, overUSB: true)
        XCTAssertNil(server.usbConnectedClients[identity.clientID])
        XCTAssertNil(server.connectedClients[identity.clientID])
    }

    func testUSBRelayStreamsHighThroughputVideoFrames() async throws {
        let key = RemoteTransport.randomKey()
        let source = LoopbackUSBSource()
        let server = try await makeServer(source: source, clients: [RemoteClientRecord(id: identity.clientID, name: "iPhone", key: key)])
        let usb = try await makeListener(for: source)
        try await waitUntil { usb.offer(for: "host-1") != nil }

        var accepted: RemoteServerConnection?
        server.onConnection = { accepted = $0 }
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: 1, addresses: [])
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: [usb.tunnel(to: "host-1")])
        defer { session.close() }
        let connection = try XCTUnwrap(accepted)
        XCTAssertTrue(connection.overUSB)

        let frameCount = 120
        let frameSize = 80_000
        let nal = Data((0..<frameSize).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        final class Tally: @unchecked Sendable {
            private let lock = NSLock()
            private let target: Int
            private var count = 0
            private var totalBytes = 0
            private var continuation: CheckedContinuation<Void, Never>?

            init(target: Int) { self.target = target }

            func record(bytes: Int) {
                let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                    count += 1
                    totalBytes += bytes
                    guard count == target else { return nil }
                    let c = continuation
                    continuation = nil
                    return c
                }
                pending?.resume()
            }

            func wait() async -> Int {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    let already = lock.withLock { () -> Bool in
                        if count >= target { return true }
                        continuation = c
                        return false
                    }
                    if already { c.resume() }
                }
                return lock.withLock { totalBytes }
            }
        }
        let tally = Tally(target: frameCount)
        session.setVideoHandler { packet in tally.record(bytes: packet.nalUnits.count) }

        let started = ContinuousClock.now
        let waitDone = Task { await tally.wait() }
        let outbox = RemoteOutbox(connection: connection.connection)
        for index in 0..<frameCount {
            let packet = RemoteVideoPacket(key: index == 0, width: 944, height: 2048, timestamp: UInt64(index * 16_666),
                                           parameterSets: index == 0 ? [Data([0x67, 1, 2]), Data([0x68, 3])] : [],
                                           nalUnits: nal)
            try await outbox.send(.binary(packet.encoded()))
        }
        let receivedBytes = await waitDone.value
        let elapsed = ContinuousClock.now - started
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let mbps = (Double(receivedBytes) * 8.0 / 1_000_000.0) / max(seconds, 0.0001)
        print(String(format: "[Bench] USB splice + TLS-PSK: %d frames (%.1f MB) in %.3fs -> %.1f Mbps (%.0f fps)",
                     frameCount, Double(receivedBytes) / 1_000_000.0, seconds, mbps, Double(frameCount) / max(seconds, 0.0001)))
        XCTAssertEqual(receivedBytes, frameCount * frameSize)
        XCTAssertLessThan(seconds, 3.0, "Pipelined USB splice should sustain high frame rate")
    }

    /// A test build without local network access lost its network listener at once (Bonjour
    /// refused) and USB went down with it. USB has its own loopback listener now.
    func testUSBWorksWithoutTheNetworkListener() async throws {
        let source = LoopbackUSBSource()
        let server = try await makeServer(source: source)
        let networkPort = try XCTUnwrap(server.port)
        XCTAssertNotNil(server.loopbackPort)
        XCTAssertNotEqual(server.loopbackPort, networkPort)
        server.dropNetworkListenerForTesting()
        let usb = try await makeListener(for: source)
        try await waitUntil { usb.offer(for: "host-1") != nil }

        let code = try await server.openPairingWindow()
        server.dropNetworkListenerForTesting()
        let (host, key) = try await RemoteClient.pair(code: code, hostID: "host-1", identity: identity,
                                                      endpoints: [usb.tunnel(to: "host-1")])
        server.dropNetworkListenerForTesting()
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: [usb.tunnel(to: "host-1")])
        session.close()
        do {
            let viaNetwork = try await RemoteClient.connect(to: host, key: key, identity: identity,
                                                            endpoints: RemoteClient.endpoints(port: networkPort, addresses: ["127.0.0.1"]))
            viaNetwork.close()
            XCTFail("The network listener is gone")
        } catch {}
    }

    func testARefusedBonjourAdvertisementKeepsTheMacReachable() async throws {
        let key = RemoteTransport.randomKey()
        let server = RemoteServer(hostID: "host-1", hostName: "PhoneUse Test \(UUID().uuidString.prefix(8))",
                                  clients: [RemoteClientRecord(id: identity.clientID, name: "iPhone", key: key)],
                                  advertise: true, addresses: { ["127.0.0.1"] })
        servers.append(server)
        try await server.start()
        let port = try XCTUnwrap(server.port)
        server.listenerFailed(.dns(-65555), advertising: true)
        XCTAssertTrue(server.localNetworkDenied)

        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: port, addresses: ["127.0.0.1"])
        var session: RemoteSession?
        let deadline = ContinuousClock.now + .seconds(5)
        while session == nil, ContinuousClock.now < deadline {
            session = try? await RemoteClient.connect(to: host, key: key, identity: identity,
                                                      endpoints: RemoteClient.endpoints(port: port, addresses: ["127.0.0.1"]))
            if session == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        XCTAssertNotNil(session, "The listener comes back on its port without Bonjour")
        session?.close()
        XCTAssertEqual(server.port, port)

        await server.retryLocalNetwork()
        try await waitUntil({ !server.localNetworkDenied }, timeout: .seconds(4))
    }

    func testNetworkSessionsAreNotCountedAsUSB() async throws {
        let key = RemoteTransport.randomKey()
        let source = LoopbackUSBSource()
        let server = try await makeServer(source: source, clients: [RemoteClientRecord(id: identity.clientID, name: "iPhone", key: key)])
        var accepted: RemoteServerConnection?
        server.onConnection = { accepted = $0 }
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: try XCTUnwrap(server.port), addresses: ["127.0.0.1"])
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity,
                                                     endpoints: RemoteClient.endpoints(port: host.port, addresses: host.addresses))
        defer { session.close() }
        XCTAssertEqual(accepted?.overUSB, false)
        XCTAssertEqual(server.connectedClients[identity.clientID], 1)
        XCTAssertTrue(server.usbConnectedClients.isEmpty)
    }

    func testAForgottenIPhoneOnUSBIsToldSo() async throws {
        let source = LoopbackUSBSource()
        _ = try await makeServer(source: source)
        let usb = try await makeListener(for: source)
        try await waitUntil { usb.offer(for: "host-1") != nil }
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: 1, addresses: [])
        do {
            let session = try await RemoteClient.connect(to: host, key: RemoteTransport.randomKey(), identity: identity,
                                                         endpoints: [usb.tunnel(to: "host-1")])
            session.close()
            XCTFail("An unknown key must be refused")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .rejected(RemoteClient.forgottenMessage))
        }
    }

    func testOffersEndWhenTheCableOrTheMacGoes() async throws {
        let source = LoopbackUSBSource()
        let server = try await makeServer(source: source)
        let usb = try await makeListener(for: source)
        try await waitUntil { !usb.offers.isEmpty }

        source.detach()
        try await waitUntil { usb.offers.isEmpty }
        XCTAssertTrue(server.usbDevices.isEmpty)
        do {
            _ = try await usb.tunnel(to: "host-1")
            XCTFail("No offer, no tunnel")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .connectionFailed("this Mac is not connected over USB"))
        }

        let other = LoopbackUSBSource()
        let second = try await makeServer(source: other)
        other.port = usb.port
        try await waitUntil { !usb.offers.isEmpty }
        second.stop()
        try await waitUntil { usb.offers.isEmpty }
    }

    func testAnUnansweredClaimTimesOut() async throws {
        // A peer that offers once and then never answers `use`.
        let usb = RemoteUSBListener(port: 0)
        listeners.append(usb)
        usb.start()
        try await waitUntil { usb.port != nil }
        let peer = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: try XCTUnwrap(usb.port))!), using: .tcp)
        let connection = RemoteMessageConnection(peer)
        try await connection.start()
        defer { connection.cancel() }
        try await connection.send(json: RemoteUSBMessage.offer(RemoteUSBOffer(hostID: "host-9", hostName: "Silent", pairing: false)))
        try await waitUntil { usb.offer(for: "host-9") != nil }
        let started = ContinuousClock.now
        do {
            _ = try await usb.tunnel(to: "host-9", timeout: .milliseconds(300))
            XCTFail("A silent Mac must not hold the client up")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        XCTAssertNil(usb.offer(for: "host-9"))
    }

    // MARK: usbmuxd

    func testAnIPhoneKnowsItselfByEitherSpellingOfItsUDID() throws {
        XCTAssertTrue(RemoteUSB.isSameDevice("00008140-001A2B3C4D5E801E", "00008140001a2b3c4d5e801e"))
        XCTAssertTrue(RemoteUSB.isSameDevice("abcdef0123456789abcdef0123456789abcdef01", "ABCDEF0123456789ABCDEF0123456789ABCDEF01"))
        XCTAssertFalse(RemoteUSB.isSameDevice("00008140-001A2B3C4D5E801E", "00008140-001A2B3C4D5E801F"))
        XCTAssertFalse(RemoteUSB.isSameDevice("", ""))

        XCTAssertEqual(RemoteUSB.cleanDeviceID("00008140-001A2B3C4D5E801E"), "00008140-001A2B3C4D5E801E")
        XCTAssertNil(RemoteUSB.cleanDeviceID(""))
        XCTAssertNil(RemoteUSB.cleanDeviceID("../../etc"))
        XCTAssertNil(RemoteUSB.cleanDeviceID(String(repeating: "A", count: 65)))

        // Offers from Macs that do not name the device still read.
        let older = try RemoteCoding.decode(RemoteUSBMessage.self, from: Data(
            #"{"type":"offer","offer":{"hostID":"host-1","hostName":"Mac","pairing":false,"protocolVersion":1}}"#.utf8))
        XCTAssertEqual(older, .offer(RemoteUSBOffer(hostID: "host-1", hostName: "Mac", pairing: false)))
    }

    func testUSBMuxPacketsUseLittleEndianHeadersAndNetworkOrderPorts() throws {
        let data = try USBMuxPacket.encode(USBMuxPacket.request("Listen"), tag: 3)
        let header = data.prefix(USBMuxPacket.headerLength)
        XCTAssertEqual([UInt8](header.dropFirst(4)), [1, 0, 0, 0, 8, 0, 0, 0, 3, 0, 0, 0])
        XCTAssertEqual(try USBMuxPacket.payloadLength(header: Data(header)), data.count - USBMuxPacket.headerLength)
        let body = try USBMuxPacket.decode(payload: data.dropFirst(USBMuxPacket.headerLength))
        XCTAssertEqual(body["MessageType"] as? String, "Listen")
        XCTAssertEqual(body["kLibUSBMuxVersion"] as? Int, 3)

        XCTAssertEqual(USBMuxPacket.portNumber(62078), 0x7EF2)
        XCTAssertEqual(USBMuxPacket.portNumber(RemoteUSB.devicePort), 0x2F6A)
        XCTAssertThrowsError(try USBMuxPacket.payloadLength(header: Data([4, 0, 0, 0] + [UInt8](repeating: 0, count: 12))))
    }

    func testUSBMuxEventsKeepOnlyCableAttachments() {
        let usb: [String: Any] = ["MessageType": "Attached", "DeviceID": 46,
                                  "Properties": ["ConnectionType": "USB", "SerialNumber": "00008140-ABC"]]
        let wifi: [String: Any] = ["MessageType": "Attached", "DeviceID": 47,
                                   "Properties": ["ConnectionType": "Network", "SerialNumber": "00008140-ABC"]]
        XCTAssertEqual(USBMuxPacket.event(usb), .attached(id: 46, serial: "00008140-ABC"))
        XCTAssertNil(USBMuxPacket.event(wifi))
        XCTAssertEqual(USBMuxPacket.event(["MessageType": "Detached", "DeviceID": 46]), .detached(id: 46))
        XCTAssertNil(USBMuxPacket.event(["MessageType": "Paired", "DeviceID": 46]))
        XCTAssertEqual(USBMuxPacket.result(["MessageType": "Result", "Number": 3]), USBMuxPacket.resultConnectionRefused)
        XCTAssertNil(USBMuxPacket.result(usb))
    }

    /// Talks to the real usbmuxd. Needs an iPhone attached by cable that trusts this Mac:
    /// `PHONEUSE_USBMUX_TESTS=1 swift test --filter RemoteUSBTests`.
    func testTheSystemUSBMuxListsCableDevicesAndConnectsToTheirPorts() async throws {
        guard ProcessInfo.processInfo.environment["PHONEUSE_USBMUX_TESTS"] == "1" else {
            throw XCTSkip("Set PHONEUSE_USBMUX_TESTS=1 with an iPhone attached by cable")
        }
        let source = USBMuxDeviceSource()
        var deviceID: Int?
        for try await event in source.events() {
            if case .attached(let id, _) = event { deviceID = id; break }
        }
        let id = try XCTUnwrap(deviceID)
        // lockdownd always listens; the app's port refuses unless PhoneUse is open on the device.
        let lockdown = try await source.connect(deviceID: id, port: 62078)
        lockdown.cancel()
        do {
            let unused = try await source.connect(deviceID: id, port: 1)
            unused.cancel()
            XCTFail("Port 1 has no listener")
        } catch let error as RemoteError {
            XCTAssertEqual(error, .connectionFailed("PhoneUse is not open on the iPhone or iPad"))
        }
    }
}
