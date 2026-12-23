import Combine
import CryptoKit
import Foundation
import Network

/// A client the Mac has paired with. Stored by the host, never shown to other clients.
public struct RemoteClientRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var key: Data
    public let pairedAt: Date
    public var lastSeen: Date?

    public init(id: String, name: String, key: Data, pairedAt: Date = Date(), lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.key = key
        self.pairedAt = pairedAt
        self.lastSeen = lastSeen
    }
}

/// An authenticated client connection, handed to whoever serves the session.
public struct RemoteServerConnection: Sendable {
    public let client: RemoteClientRecord
    public let connection: RemoteMessageConnection
    /// Whether the session came over a USB cable rather than the network.
    public let overUSB: Bool
}

/// The Mac side of the transport: listener, Bonjour advertisement, the pre-shared key set,
/// the pairing window and the authentication handshake. Device work happens elsewhere.
@MainActor
public final class RemoteServer: ObservableObject {
    public struct PairingWindow: Equatable, Sendable {
        public let code: String
        public let expires: Date
        public fileprivate(set) var failures = 0
    }

    public nonisolated static let pairingDuration: Duration = .seconds(180)
    public nonisolated static let maximumPairingFailures = 10
    static let handshakeTimeout: Duration = .seconds(10)

    @Published public private(set) var clients: [RemoteClientRecord] = []
    @Published public private(set) var pairing: PairingWindow? {
        didSet { usbRelay?.offer = usbOffer }
    }
    /// The port the listener is on.
    @Published public private(set) var port: UInt16?
    /// The port the user chose; nil lets the system pick one, which is kept while it stays free.
    @Published public private(set) var fixedPort: UInt16?
    @Published public private(set) var isRunning = false
    @Published public private(set) var connectedClients: [String: Int] = [:]
    /// The part of `connectedClients` that came over USB.
    @Published public private(set) var usbConnectedClients: [String: Int] = [:]
    /// USB-attached devices (usbmuxd serial numbers) whose PhoneUse app can reach this Mac now.
    @Published public private(set) var usbDevices: Set<String> = []
    /// macOS refused this app local network access, so Bonjour cannot advertise the Mac and
    /// iPhones on the network do not find it. The server keeps listening without Bonjour; USB,
    /// VPN and entered addresses are unaffected.
    @Published public private(set) var localNetworkDenied = false
    /// The most recent completed pairing, for the UI to confirm.
    @Published public private(set) var lastPaired: RemoteClientRecord?

    public let hostID: String
    public let hostName: String
    /// The Mac's model (see `RemoteMacKind`), sent so the iPhone shows a matching icon.
    public let hostModel: String?
    /// `RemoteFeature` values sent in `welcome`, set by whoever serves the sessions.
    public var features: [String] = []
    /// Receives every authenticated connection on the main actor.
    public var onConnection: ((RemoteServerConnection) -> Void)?
    /// Called after the client list changes, with the clients to persist.
    public var onClientsChange: (([RemoteClientRecord]) -> Void)?
    /// Called when a client is removed so its open sessions end.
    public var onClientRemoved: ((String) -> Void)?

    private let advertise: Bool
    private let addresses: @MainActor () -> [String]
    private let usbSource: (any RemoteUSBDeviceSource)?
    private var usbRelay: RemoteUSBRelay?
    /// Loopback-only listener the USB relay splices into. It does not advertise, so USB needs
    /// neither local network access nor the network listener.
    private var loopbackListener: NWListener?
    private var loopbackGeneration = 0
    private(set) var loopbackPort: UInt16?
    /// Bonjour is skipped after macOS refused it, until the user tries again.
    private var advertisingRefused = false
    /// How often a USB-attached device without a listening app is tried again.
    var usbRetryDelay: Duration = .seconds(2)
    private var listener: NWListener?
    private var listenerGeneration = 0
    private var pairingExpiry: Task<Void, Never>?
    private var preferredPort: UInt16?

    public nonisolated static let portRange: ClosedRange<UInt16> = 1024...65535

    /// `preferredPort` is the port used last time, given up for another when it is busy.
    /// `fixedPort` is one the user chose; when it is busy, starting fails. With `usb`, iPhones
    /// attached by cable reach the server too (see `RemoteUSB`).
    public init(hostID: String, hostName: String, hostModel: String? = nil, clients: [RemoteClientRecord],
                preferredPort: UInt16? = nil, fixedPort: UInt16? = nil, advertise: Bool = true,
                usb: (any RemoteUSBDeviceSource)? = nil,
                addresses: @escaping @MainActor () -> [String] = { RemoteServer.localAddresses() }) {
        self.hostID = hostID
        self.hostName = hostName
        self.hostModel = RemoteMacKind.cleanModel(hostModel)
        self.clients = clients
        self.preferredPort = preferredPort
        self.fixedPort = fixedPort
        self.advertise = advertise
        usbSource = usb
        self.addresses = addresses
    }

    public func start() async throws {
        guard !isRunning else { return }
        isRunning = true
        do { try await restartListener() }
        catch { isRunning = false; throw error }
        await startUSB()
    }

    public func stop() {
        isRunning = false
        closePairingWindow(restart: false)
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
        usbRelay?.stop()
        usbRelay = nil
        usbDevices = []
        loopbackGeneration += 1
        loopbackListener?.cancel()
        loopbackListener = nil
        loopbackPort = nil
    }

    /// What USB-attached iPhones are told about this Mac.
    var usbOffer: RemoteUSBOffer {
        RemoteUSBOffer(hostID: hostID, hostName: hostName, hostModel: hostModel, pairing: pairing != nil)
    }

    private func startUSB() async {
        guard let usbSource, usbRelay == nil else { return }
        await restartLoopbackListener()
        guard isRunning, usbRelay == nil else { return }
        let relay = RemoteUSBRelay(source: usbSource, offer: usbOffer, retryDelay: usbRetryDelay) { [weak self] in self?.loopbackPort }
        relay.onLinksChange = { [weak self] devices in
            if self?.usbDevices != devices { self?.usbDevices = devices }
        }
        usbRelay = relay
        relay.start()
    }

    /// Moves the listener to `newPort`, or with nil lets the system choose from now on (keeping
    /// the current port). A port that cannot be used throws and leaves the listener where it was.
    /// Established connections are unaffected.
    public func setFixedPort(_ newPort: UInt16?) async throws {
        if let newPort, !Self.portRange.contains(newPort) {
            throw RemoteError.rejected(L("The port must be between \(String(Self.portRange.lowerBound)) and \(String(Self.portRange.upperBound))"))
        }
        guard newPort != fixedPort else { return }
        let previous = fixedPort
        fixedPort = newPort
        guard isRunning, let newPort, newPort != port else { return }
        do { try await restartListener() }
        catch {
            fixedPort = previous
            throw error
        }
    }

    /// Opens a pairing window and returns its code. Any earlier window ends.
    @discardableResult
    public func openPairingWindow(duration: Duration = RemoteServer.pairingDuration) async throws -> String {
        let code = RemotePairing.generateCode()
        pairing = PairingWindow(code: code, expires: Date().addingTimeInterval(duration.timeInterval))
        pairingExpiry?.cancel()
        pairingExpiry = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.pairing?.code == code else { return }
            self.closePairingWindow()
        }
        // Opening a window is a good moment to try Bonjour again, for example after the user
        // allowed local network access.
        advertisingRefused = false
        if isRunning { try await applyKeys() }
        return code
    }

    /// Advertises over Bonjour again after macOS refused it, for example once the user allowed
    /// local network access.
    public func retryLocalNetwork() async {
        advertisingRefused = false
        if isRunning { try? await restartListener() }
    }

    public func closePairingWindow() { closePairingWindow(restart: true) }

    private func closePairingWindow(restart: Bool) {
        pairingExpiry?.cancel()
        pairingExpiry = nil
        guard pairing != nil else { return }
        pairing = nil
        if restart && isRunning { Task { try? await applyKeys() } }
    }

    public func removeClient(_ id: String) {
        guard clients.contains(where: { $0.id == id }) else { return }
        clients.removeAll { $0.id == id }
        onClientsChange?(clients)
        onClientRemoved?(id)
        if isRunning { Task { try? await applyKeys() } }
    }

    /// Clients report when their sessions end so the UI can show who is connected.
    public func sessionEnded(clientID: String, overUSB: Bool = false) {
        if overUSB, let count = usbConnectedClients[clientID] {
            usbConnectedClients[clientID] = count > 1 ? count - 1 : nil
        }
        guard let count = connectedClients[clientID] else { return }
        connectedClients[clientID] = count > 1 ? count - 1 : nil
    }

    // MARK: Listener

    private var preSharedKeys: [RemotePreSharedKey] {
        var keys = clients.map { RemotePreSharedKey(identity: $0.id, key: $0.key) }
        if let pairing {
            keys.append(RemotePreSharedKey(identity: RemotePairing.identity, key: RemotePairing.key(code: pairing.code, hostID: hostID)))
            keys.append(RemotePreSharedKey(identity: RemotePairing.directIdentity, key: RemotePairing.key(code: pairing.code, hostID: nil)))
        }
        return keys
    }

    /// Tests: the network listener goes away for good, as when macOS refuses it.
    func dropNetworkListenerForTesting() {
        listenerGeneration += 1
        listener?.cancel()
        listener = nil
    }

    /// Rebuilds the listeners with the current key set.
    private func applyKeys() async throws {
        await restartLoopbackListener()
        try await restartListener()
    }

    /// Network.framework fixes a listener's keys when it starts, so a changed key set replaces
    /// the listener on the same port. Established connections are unaffected.
    private func restartListener() async throws {
        listenerGeneration += 1
        let generation = listenerGeneration
        var port = fixedPort ?? self.port ?? preferredPort
        // Moving to another port keeps the current listener until the new one is ready, so a
        // busy port changes nothing. Staying on the same port means releasing it first.
        let previous = listener
        let moving = previous != nil && port != nil && port != self.port
        if !moving {
            previous?.cancel()
            listener = nil
        }
        let parameters = RemoteTransport.parameters(keys: preSharedKeys)
        parameters.allowLocalEndpointReuse = true
        var attempt = 0
        while true {
            let listener: NWListener
            if let port, let value = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: parameters, on: value)
            } else {
                listener = try NWListener(using: parameters)
            }
            let advertising = advertise && !advertisingRefused
            if advertising {
                var txt = NWTXTRecord()
                txt[RemoteTransport.hostTXTKey] = hostID
                txt[RemotePairing.txtKey] = pairing == nil ? "0" : "1"
                if let hostModel { txt[RemoteTransport.modelTXTKey] = hostModel }
                listener.service = NWListener.Service(name: hostName, type: RemoteTransport.serviceType, txtRecord: txt)
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            do {
                try await Self.waitUntilReady(listener)
                guard generation == listenerGeneration else { listener.cancel(); return }
                if moving { previous?.cancel() }
                self.listener = listener
                self.port = listener.port?.rawValue
                watchFailure(of: listener) { [weak self, weak listener] error in
                    guard let self, let listener, listener === self.listener, self.isRunning else { return }
                    self.listenerFailed(error, advertising: advertising)
                }
                if advertising, localNetworkDenied {
                    // A refusal arrives within milliseconds; a listener still up a moment later was allowed.
                    Task { [weak self, weak listener] in
                        try? await Task.sleep(for: .seconds(1))
                        guard let self, let listener, listener === self.listener, listener.state == .ready else { return }
                        self.localNetworkDenied = false
                    }
                }
                return
            } catch {
                listener.cancel()
                attempt += 1
                // A just-cancelled listener can hold the port briefly; another port is busy for good.
                guard attempt >= (moving ? 1 : 5) else {
                    try await Task.sleep(for: .milliseconds(200))
                    guard generation == listenerGeneration else { return }
                    continue
                }
                if let fixedPort, port == fixedPort { throw Self.unavailable(fixedPort, error) }
                // A remembered port that stays busy is given up for one the system picks.
                guard port == nil else {
                    port = nil
                    self.port = nil
                    preferredPort = nil
                    attempt = 0
                    continue
                }
                throw RemoteError.connectionFailed(L("listening could not start: \(String(describing: error))"))
            }
        }
    }

    /// DNS-SD errors macOS returns when it refuses an app local network access: NoAuth and
    /// PolicyDenied.
    nonisolated static let localNetworkRefusals: Set<Int32> = [-65555, -65570]

    /// A listener that failed after it was ready. When macOS refused Bonjour, the listener comes
    /// back without it, so the Mac stays reachable by USB, VPN and entered addresses.
    func listenerFailed(_ error: NWError, advertising: Bool) {
        if advertising, case .dns(let code) = error, Self.localNetworkRefusals.contains(code) {
            advertisingRefused = true
            localNetworkDenied = true
            Task { try? await restartListener() }
        } else {
            let generation = listenerGeneration
            Task {
                // Not at once: a cause that persists would otherwise spin.
                try? await Task.sleep(for: .seconds(1))
                guard generation == listenerGeneration, isRunning else { return }
                try? await restartListener()
            }
        }
    }

    /// Calls `failed` on the main actor when `listener` fails. A failure between ready and this
    /// call (macOS refusing Bonjour comes within milliseconds) went to the previous handler, so
    /// the current state is checked as well.
    private func watchFailure(of listener: NWListener, _ failed: @escaping @MainActor (NWError) -> Void) {
        listener.stateUpdateHandler = { state in
            guard case .failed(let error) = state else { return }
            Task { @MainActor in failed(error) }
        }
        if case .failed(let error) = listener.state { failed(error) }
    }

    /// The loopback listener for USB tunnels, on a new port for each key set: the relay looks up
    /// the port for every tunnel, and established tunnels are unaffected.
    private func restartLoopbackListener() async {
        guard usbSource != nil, isRunning else { return }
        loopbackGeneration += 1
        let generation = loopbackGeneration
        let parameters = RemoteTransport.parameters(keys: preSharedKeys)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: parameters) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        do { try await Self.waitUntilReady(listener) }
        catch { listener.cancel(); return }
        guard generation == loopbackGeneration, isRunning else { listener.cancel(); return }
        loopbackListener?.cancel()
        loopbackListener = listener
        loopbackPort = listener.port?.rawValue
        watchFailure(of: listener) { [weak self, weak listener] _ in
            guard let self, let listener, listener === self.loopbackListener, self.isRunning else { return }
            Task {
                try? await Task.sleep(for: .seconds(1))
                guard listener === self.loopbackListener else { return }
                await self.restartLoopbackListener()
            }
        }
    }

    private static func unavailable(_ port: UInt16, _ error: Error) -> RemoteError {
        if case .posix(.EADDRINUSE) = error as? NWError {
            return .rejected(L("Port \(String(port)) is used by another program. Choose a different port"))
        }
        return .rejected(L("Port \(String(port)) cannot be used: \(String(describing: error))"))
    }

    private static func waitUntilReady(_ listener: NWListener) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { continuation.resume() }
                case .failed(let error), .waiting(let error): once.run { continuation.resume(throwing: error) }
                case .cancelled: once.run { continuation.resume(throwing: RemoteError.closed) }
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    // MARK: Handshake

    private func accept(_ nwConnection: NWConnection) {
        guard isRunning else { nwConnection.cancel(); return }
        let connection = RemoteMessageConnection(nwConnection)
        Task { @MainActor in
            do {
                try await connection.start(timeout: Self.handshakeTimeout)
            } catch {
                // Wrong pairing codes fail here, in the TLS handshake. Connections that close or
                // time out before it (address lookups, port scans) are not guesses.
                if (error as? RemoteError)?.isHandshakeFailure == true { countPairingFailure() }
                return
            }
            do { try await authenticate(connection) }
            catch {
                try? await connection.send(json: ServerMessage.error(String(describing: error), fatal: true))
                connection.cancel()
            }
        }
    }

    private func authenticate(_ connection: RemoteMessageConnection) async throws {
        let nonce = RemoteTransport.randomKey()
        try await connection.send(json: ServerMessage.challenge(nonce: nonce, hostID: hostID, hostName: hostName,
                                                                protocolVersion: remoteProtocolVersion))
        guard case .json(let data) = try await connection.receive(timeout: Self.handshakeTimeout) else {
            throw RemoteError.protocolViolation(L("binary data during the handshake"))
        }
        switch try RemoteCoding.decode(ClientMessage.self, from: data) {
        case let .hello(clientID, proof, clientName):
            guard let index = clients.firstIndex(where: { $0.id == clientID }),
                  RemoteProof.verify(proof, key: clients[index].key, nonce: nonce, clientID: clientID) else {
                throw RemoteError.rejected(L("This device is not paired or was removed. Pair again"))
            }
            if !clientName.isEmpty { clients[index].name = String(clientName.prefix(100)) }
            clients[index].lastSeen = Date()
            onClientsChange?(clients)
            try await connection.send(json: ServerMessage.welcome(hostName: hostName, port: port, addresses: addresses(),
                                                                  features: features, hostModel: hostModel))
            // The relay registers a tunnel before splicing it, so by the end of the TLS handshake it is known.
            let overUSB = usbRelay?.isTunnel(connection.connection.endpoint) ?? false
            connectedClients[clientID, default: 0] += 1
            if overUSB { usbConnectedClients[clientID, default: 0] += 1 }
            onConnection?(RemoteServerConnection(client: clients[index], connection: connection, overUSB: overUSB))
        case let .pair(clientID, clientName, publicKey, proof):
            guard let window = pairing, window.expires > Date() else { throw RemoteError.rejected(L("Pairing on the Mac has ended. Start pairing again")) }
            // A client that found this Mac over Bonjour binds the code to its ID; one that entered
            // an address could not know the ID yet.
            let pairingKeys = [RemotePairing.key(code: window.code, hostID: hostID), RemotePairing.key(code: window.code, hostID: nil)]
            guard pairingKeys.contains(where: { RemoteProof.verify(proof, key: $0, nonce: nonce, clientID: clientID) }) else {
                countPairingFailure()
                throw RemoteError.rejected(L("The pairing code is wrong"))
            }
            guard RemotePairing.isIdentifier(clientID) else { throw RemoteError.protocolViolation(L("invalid client identifier")) }
            let exchange = Curve25519.KeyAgreement.PrivateKey()
            let key = try RemotePairing.clientKey(privateKey: exchange, peerPublicKey: publicKey, nonce: nonce, clientID: clientID)
            let record = RemoteClientRecord(id: clientID, name: String(clientName.prefix(100)), key: key)
            clients.removeAll { $0.id == clientID }
            clients.append(record)
            onClientsChange?(clients)
            // One pairing per window. The new client key joins the listener before the iPhone hears
            // that it paired, so it can connect at once; this connection outlives the restart.
            closePairingWindow(restart: false)
            if isRunning { try? await applyKeys() }
            try await connection.send(json: ServerMessage.paired(hostID: hostID, hostName: hostName,
                                                                 publicKey: exchange.publicKey.rawRepresentation,
                                                                 port: port ?? 0, addresses: addresses(), hostModel: hostModel))
            lastPaired = record
            connection.cancel()
        default:
            throw RemoteError.protocolViolation(L("invalid handshake message"))
        }
    }

    private func countPairingFailure() {
        guard var window = pairing else { return }
        window.failures += 1
        if window.failures >= Self.maximumPairingFailures { closePairingWindow() }
        else { pairing = window }
    }

    // MARK: Addresses

    /// Non-loopback, non-link-local IPv4 and global IPv6 addresses, LAN and VPN (such as Tailscale) alike.
    public nonisolated static func localAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var ipv4: [String] = [], ipv6: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            if family == AF_INET {
                if !text.hasPrefix("169.254.") { ipv4.append(text) }
            } else if !text.lowercased().hasPrefix("fe80"), !text.contains("%"), !text.lowercased().hasPrefix("fd") || text.lowercased().hasPrefix("fd7a:115c:a1e0") {
                // Unique-local addresses are skipped except Tailscale's.
                ipv6.append(text)
            }
        }
        return Array(NSOrderedSet(array: ipv4 + ipv6).array as! [String]).prefix(16).map { $0 }
    }
}

extension Duration {
    var timeInterval: TimeInterval { seconds }
}
