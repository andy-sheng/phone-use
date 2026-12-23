import CryptoKit
import Foundation
import Network

/// Who this client is to the Mac. The ID is generated once per installation.
public struct RemoteClientIdentity: Equatable, Sendable {
    public let clientID: String
    public let clientName: String

    public init(clientID: String, clientName: String) {
        self.clientID = clientID
        self.clientName = clientName
    }
}

/// Connecting and pairing from the client side.
public enum RemoteClient {
    static let handshakeTimeout: Duration = .seconds(8)
    public static let forgottenMessage = L("This Mac no longer accepts this device. Remove it, then pair again")

    /// Direct endpoints for the addresses a host advertised, after any Bonjour endpoint and the
    /// address the user entered.
    public static func endpoints(port: UInt16, addresses: [String], entered: RemoteAddress? = nil,
                                 service: NWEndpoint? = nil) -> [NWEndpoint] {
        var targets = entered.map { [RemoteAddress(host: $0.host, port: $0.port ?? port)] } ?? []
        for address in addresses where !targets.contains(RemoteAddress(host: address, port: port)) {
            targets.append(RemoteAddress(host: address, port: port))
        }
        return (service.map { [$0] } ?? []) + targets.compactMap(endpoint)
    }

    /// A direct endpoint for an address with a port.
    public static func endpoint(_ address: RemoteAddress) -> NWEndpoint? {
        guard let value = address.port, let port = NWEndpoint.Port(rawValue: value), value > 0 else { return nil }
        return .hostPort(host: NWEndpoint.Host(address.host), port: port)
    }

    /// Pairs with a Mac using the code it shows, returning the host and this client's long-term
    /// key. Callers store both and connect with `connect(to:key:identity:endpoints:)`. `hostID` is
    /// the Mac found over Bonjour; `nil` pairs with whichever Mac answers at an entered address.
    public static func pair(code: String, hostID: String?, identity: RemoteClientIdentity,
                            endpoints: [NWEndpoint]) async throws -> (host: RemoteHost, key: Data) {
        guard RemotePairing.isValidCode(code) else { throw RemoteError.rejected(L("Enter the 4 digits shown on the Mac")) }
        let pairingKey = RemotePairing.key(code: code, hostID: hostID)
        let pairingIdentity = hostID == nil ? RemotePairing.directIdentity : RemotePairing.identity
        let connection: RemoteMessageConnection
        do {
            connection = try await connectFirst(endpoints, key: RemotePreSharedKey(identity: pairingIdentity, key: pairingKey))
        } catch let error as RemoteError where error.isHandshakeFailure {
            throw RemoteError.rejected(L("The pairing code is wrong, or pairing on the Mac has ended"))
        }
        defer { connection.cancel() }
        let (nonce, _, hostID) = try await challenge(on: connection, expecting: hostID)
        let exchange = Curve25519.KeyAgreement.PrivateKey()
        try await connection.send(json: ClientMessage.pair(
            clientID: identity.clientID, clientName: identity.clientName, publicKey: exchange.publicKey.rawRepresentation,
            proof: RemoteProof.make(key: pairingKey, nonce: nonce, clientID: identity.clientID)))
        switch try await serverMessage(on: connection) {
        case let .paired(pairedHost, hostName, publicKey, port, addresses, hostModel):
            guard pairedHost == hostID, RemotePairing.isIdentifier(hostID), port > 0, addresses.count <= 16,
                  addresses.allSatisfy(RemotePairing.isAddress) else {
                throw RemoteError.protocolViolation(L("invalid pairing result"))
            }
            let key = try RemotePairing.clientKey(privateKey: exchange, peerPublicKey: publicKey, nonce: nonce, clientID: identity.clientID)
            return (RemoteHost(hostID: hostID, hostName: hostName, hostModel: RemoteMacKind.cleanModel(hostModel),
                               port: port, addresses: addresses), key)
        case .error(let message, _): throw RemoteError.rejected(message)
        default: throw RemoteError.protocolViolation(L("unexpected message while pairing"))
        }
    }

    /// Opens an authenticated session with a paired host.
    public static func connect(to host: RemoteHost, key: Data, identity: RemoteClientIdentity,
                               endpoints: [NWEndpoint]) async throws -> RemoteSession {
        let psk = RemotePreSharedKey(identity: identity.clientID, key: key)
        let connection: RemoteMessageConnection
        do {
            connection = try await connectFirst(endpoints, key: psk)
        } catch let error as RemoteError where error.isHandshakeFailure {
            throw RemoteError.rejected(RemoteClient.forgottenMessage)
        }
        do {
            let (nonce, hostName, _) = try await challenge(on: connection, expecting: host.hostID)
            try await connection.send(json: ClientMessage.hello(
                clientID: identity.clientID, proof: RemoteProof.make(key: key, nonce: nonce, clientID: identity.clientID),
                clientName: identity.clientName))
            switch try await serverMessage(on: connection) {
            case let .welcome(name, port, addresses, features, hostModel):
                return RemoteSession(connection: connection, host: host.updated(
                    hostName: name.isEmpty ? hostName : name, port: port, addresses: addresses, model: hostModel),
                    features: Set(features))
            case .error(let message, _): throw RemoteError.rejected(message)
            default: throw RemoteError.protocolViolation(L("unexpected message while connecting"))
            }
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// The Mac's nonce, name and ID. A Mac other than `hostID` is refused; `nil` accepts any.
    private static func challenge(on connection: RemoteMessageConnection,
                                  expecting hostID: String?) async throws -> (Data, String, String) {
        guard case let .challenge(nonce, actualHost, hostName, version) = try await serverMessage(on: connection) else {
            throw RemoteError.protocolViolation(L("missing handshake data"))
        }
        guard hostID == nil || actualHost == hostID else { throw RemoteError.rejected(L("Connected to a different Mac. Pair again")) }
        guard version == remoteProtocolVersion else {
            throw RemoteError.rejected(version > remoteProtocolVersion ? L("PhoneUse on the Mac is newer. Update PhoneUse on this device") : L("Update PhoneUse on the Mac"))
        }
        guard nonce.count >= 16 else { throw RemoteError.protocolViolation(L("invalid handshake data")) }
        return (nonce, hostName, actualHost)
    }

    private static func serverMessage(on connection: RemoteMessageConnection) async throws -> ServerMessage {
        guard case .json(let data) = try await connection.receive(timeout: handshakeTimeout) else {
            throw RemoteError.protocolViolation(L("binary data during the handshake"))
        }
        return try RemoteCoding.decode(ServerMessage.self, from: data)
    }

    /// Tries every endpoint at once and keeps the first that completes the TLS handshake.
    /// A failed handshake outranks other errors: it says the key is wrong, not that the Mac is away.
    static func connectFirst(_ endpoints: [NWEndpoint], key: RemotePreSharedKey,
                             timeout: Duration = .seconds(6)) async throws -> RemoteMessageConnection {
        guard !endpoints.isEmpty else { throw RemoteError.connectionFailed(L("no address is available")) }
        let deadline = ContinuousClock.now + timeout
        return try await withThrowingTaskGroup(of: RemoteMessageConnection.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    let target = try await resolve(endpoint, timeout: timeout)
                    let remaining = deadline - .now
                    guard remaining > .zero else { throw RemoteError.timedOut }
                    let connection = RemoteMessageConnection(NWConnection(to: target, using: RemoteTransport.parameters(keys: [key])))
                    try await connection.start(timeout: remaining)
                    return connection
                }
            }
            var winner: RemoteMessageConnection?
            var lastError: Error = RemoteError.timedOut
            while let result = await group.nextResult() {
                switch result {
                case .success(let connection):
                    if winner == nil {
                        winner = connection
                        group.cancelAll()
                    } else {
                        connection.cancel()
                    }
                case .failure(let error):
                    guard !(error is CancellationError), error as? RemoteError != .closed else { break }
                    if (error as? RemoteError)?.isHandshakeFailure == true {
                        // The Mac answered and refused the key; its other addresses would too.
                        lastError = error
                        group.cancelAll()
                    } else if (lastError as? RemoteError)?.isHandshakeFailure != true {
                        lastError = error
                    }
                }
            }
            guard let winner else { throw lastError }
            return winner
        }
    }
}

extension RemoteClient {
    /// Resolves a Bonjour service to the address it reaches over plain TCP. On a service endpoint
    /// Network.framework retries a failed TLS handshake instead of reporting it, so a wrong
    /// pairing code would look like a timeout. Other endpoints pass through unchanged.
    static func resolve(_ endpoint: NWEndpoint, timeout: Duration) async throws -> NWEndpoint {
        guard case .service = endpoint else { return endpoint }
        let connection = NWConnection(to: endpoint, using: RemoteSocket.tcpParameters())
        let queue = DispatchQueue(label: "cn.andysheng.phoneuse.remote.resolve")
        let once = Once()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWEndpoint, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let remote = connection.currentPath?.remoteEndpoint
                        once.run {
                            if let remote, case .hostPort = remote { continuation.resume(returning: remote) }
                            else { continuation.resume(throwing: RemoteError.connectionFailed(L("the Mac's address could not be resolved"))) }
                        }
                        connection.cancel()
                    case .waiting(let error), .failed(let error):
                        once.run { continuation.resume(throwing: RemoteError.connectionFailed(RemoteMessageConnection.describe(error))) }
                        connection.cancel()
                    case .cancelled:
                        once.run { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout.seconds) {
                    once.run { continuation.resume(throwing: RemoteError.timedOut) }
                    connection.cancel()
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }
}

/// An authenticated connection to a Mac.
public final class RemoteSession: @unchecked Sendable {
    public enum Event: Sendable {
        case message(ServerMessage)
        case video(RemoteVideoPacket)
        case audio(RemoteAudioPacket)
        case screenshot(RemoteScreenshot)
    }

    /// The host as the Mac describes itself now. It differs from the saved host when the Mac was
    /// renamed or its port or addresses changed; callers save it for the next connection.
    public let host: RemoteHost
    public var hostName: String { host.hostName }
    /// `RemoteFeature` values the Mac takes; empty for Macs from before features were listed.
    public let features: Set<String>
    /// Server messages until the connection ends; finishes with an error when it fails.
    public let events: AsyncThrowingStream<Event, Error>
    private let connection: RemoteMessageConnection
    private let outbox: RemoteOutbox
    private let videoLock = NSLock()
    private var videoHandler: (@Sendable (RemoteVideoPacket) -> Void)?
    private var audioHandler: (@Sendable (RemoteAudioPacket) -> Void)?
    private var reader: Task<Void, Never>?

    init(connection: RemoteMessageConnection, host: RemoteHost, features: Set<String> = []) {
        self.connection = connection
        outbox = RemoteOutbox(connection: connection)
        self.host = host
        self.features = features
        let (events, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        self.events = events
        reader = Task(priority: .high) { [weak self] in
            do {
                while !Task.isCancelled {
                    switch try await connection.receive() {
                    case .json(let data):
                        let message = try RemoteCoding.decode(ServerMessage.self, from: data)
                        continuation.yield(.message(message))
                        if case .error(_, true) = message { throw RemoteError.closed }
                    case .binary(let data):
                        switch data.first {
                        case RemoteVideoPacket.kind, RemoteVideoPacket.taggedKind:
                            let packet = try RemoteVideoPacket.decode(data)
                            if let handler = self?.videoLock.withLock({ self?.videoHandler }) {
                                handler(packet)
                            } else {
                                continuation.yield(.video(packet))
                            }
                        case RemoteAudioPacket.kind:
                            let packet = try RemoteAudioPacket.decode(data)
                            if let handler = self?.videoLock.withLock({ self?.audioHandler }) {
                                handler(packet)
                            } else {
                                continuation.yield(.audio(packet))
                            }
                        case RemoteScreenshot.kind: continuation.yield(.screenshot(try RemoteScreenshot.decode(data)))
                        default: break
                        }
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? nil : error)
            }
            connection.cancel()
        }
    }

    deinit { close() }

    /// Delivers decoded video packets straight from the network reader, bypassing `events` and
    /// any main-actor hop. Pass `nil` to resume delivering video on `events`.
    public func setVideoHandler(_ handler: (@Sendable (RemoteVideoPacket) -> Void)?) {
        videoLock.withLock { videoHandler = handler }
    }

    /// Delivers audio packets straight from the network reader, like `setVideoHandler`.
    public func setAudioHandler(_ handler: (@Sendable (RemoteAudioPacket) -> Void)?) {
        videoLock.withLock { audioHandler = handler }
    }

    /// Sends `message` after every message sent or posted before it.
    public func send(_ message: ClientMessage) async throws {
        try await outbox.send(json: message)
    }

    /// Queues `message` without waiting, keeping the order of posted messages, such as touches.
    /// Consecutive pending touch-move updates coalesce so dragging never lags behind.
    public func post(_ message: ClientMessage) {
        let coalesceKey: String? = if case .touch(.moved, _, _) = message { "touch.moved" } else { nil }
        outbox.post(json: message, coalesceKey: coalesceKey)
    }

    public func close() {
        videoLock.withLock { videoHandler = nil; audioHandler = nil }
        reader?.cancel()
        outbox.finish()
        connection.cancel()
    }
}
