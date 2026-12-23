import Foundation
import Network

/// USB connections between the iPhone app and the Mac.
///
/// usbmuxd lets the Mac open TCP connections to ports on a USB-attached iPhone, not the other
/// way round. The iPhone app therefore listens on a loopback port, and the Mac keeps one idle
/// connection open to each USB-attached iPhone running the app. On it the Mac sends an offer
/// saying which Mac is at the other end, like the Bonjour TXT record. To start a session the
/// iPhone claims the offer; from then on both sides splice the connection to an ordinary
/// TLS-PSK connection on loopback, so pairing and sessions work as they do over the network.
public enum RemoteUSB {
    /// The loopback port the iPhone app listens on for the Mac.
    public static let devicePort: UInt16 = 27_183

    /// Whether two device IDs name the same iPhone. Tools write a newer iPhone's UDID with or
    /// without its hyphen, and in either case.
    public static func isSameDevice(_ first: String, _ second: String) -> Bool {
        func normalized(_ id: String) -> String { id.replacingOccurrences(of: "-", with: "").uppercased() }
        return !first.isEmpty && normalized(first) == normalized(second)
    }

    /// A device ID sent by the other side, if it reads like one.
    static func cleanDeviceID(_ id: String?) -> String? {
        guard let id, !id.isEmpty, id.count <= 64,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" }) else { return nil }
        return id
    }
}

/// What a Mac tells an iPhone over an idle USB connection.
public struct RemoteUSBOffer: Codable, Equatable, Sendable {
    public let hostID: String
    public let hostName: String
    /// The Mac's model, as in the Bonjour TXT record; nil from older Macs.
    public let hostModel: String?
    /// Whether the Mac currently shows a pairing code.
    public let pairing: Bool
    public let protocolVersion: Int
    /// The iPhone the offer reaches, as the Mac lists it among its devices: the serial number
    /// usbmuxd gives, which is its UDID. The app cannot read that itself, and needs it to know
    /// itself in the list. Nil from older Macs.
    public let deviceID: String?

    public init(hostID: String, hostName: String, hostModel: String? = nil, pairing: Bool,
                protocolVersion: Int = remoteProtocolVersion, deviceID: String? = nil) {
        self.hostID = hostID
        self.hostName = hostName
        self.hostModel = hostModel
        self.pairing = pairing
        self.protocolVersion = protocolVersion
        self.deviceID = deviceID
    }

    /// The same offer, sent to one iPhone.
    func addressed(to deviceID: String?) -> RemoteUSBOffer {
        RemoteUSBOffer(hostID: hostID, hostName: hostName, hostModel: hostModel, pairing: pairing,
                       protocolVersion: protocolVersion, deviceID: deviceID)
    }
}

/// Control messages on a USB connection before it carries a session, framed like session messages.
enum RemoteUSBMessage: Equatable {
    /// Mac → iPhone, first and again whenever the offer changes.
    case offer(RemoteUSBOffer)
    /// iPhone → Mac: carry a session on this connection.
    case use
    /// Mac → iPhone: the last control message. The Mac's TLS listener answers from here on.
    case ready
}

extension RemoteUSBMessage: Codable {
    private enum Keys: String, CodingKey { case type, offer }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        switch try container.decode(String.self, forKey: .type) {
        case "offer": self = .offer(try container.decode(RemoteUSBOffer.self, forKey: .offer))
        case "use": self = .use
        case "ready": self = .ready
        case let type: throw RemoteError.protocolViolation(L("unknown USB message \(type)"))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Keys.self)
        switch self {
        case .offer(let offer):
            try container.encode("offer", forKey: .type)
            try container.encode(offer, forKey: .offer)
        case .use: try container.encode("use", forKey: .type)
        case .ready: try container.encode("ready", forKey: .type)
        }
    }
}

/// Where a Mac's USB-attached devices come from. The Mac uses the system's usbmuxd; tests
/// connect to a local listener instead.
public protocol RemoteUSBDeviceSource: Sendable {
    /// Every USB-attached device when called, then attachments and detachments. Ends or throws
    /// when the source goes away.
    func events() -> AsyncThrowingStream<RemoteUSBDeviceEvent, Error>
    /// A ready, plain connection to `port` on the device.
    func connect(deviceID: Int, port: UInt16) async throws -> NWConnection
}

public enum RemoteUSBDeviceEvent: Equatable, Sendable {
    case attached(id: Int, serial: String)
    case detached(id: Int)
}

// MARK: Plain sockets

/// Small helpers for plain (non-TLS) connections: usbmuxd and the USB splices.
enum RemoteSocket {
    static func makeQueue() -> DispatchQueue {
        DispatchQueue(label: "cn.andysheng.phoneuse.remote.socket", qos: .userInteractive)
    }

    /// Plain TCP with Nagle disabled so small frames, touches and TLS records never wait on
    /// delayed ACKs across loopback hops.
    static func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// Starts `connection` and waits until it is ready. A connection that fails, waits or takes
    /// too long is cancelled.
    static func start(_ connection: NWConnection, queue: DispatchQueue = makeQueue(),
                      timeout: Duration = .seconds(5)) async throws {
        let once = Once()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        once.run { continuation.resume() }
                    case .waiting(let error), .failed(let error):
                        once.run { continuation.resume(throwing: RemoteError.connectionFailed(RemoteMessageConnection.describe(error))) }
                        connection.cancel()
                    case .cancelled:
                        once.run { continuation.resume(throwing: RemoteError.closed) }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout.seconds) {
                    var expired = false
                    once.run {
                        expired = true
                        continuation.resume(throwing: RemoteError.timedOut)
                    }
                    if expired { connection.cancel() }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Starts `listener` and waits until it accepts connections.
    static func start(_ listener: NWListener, queue: DispatchQueue) async throws {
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
            listener.start(queue: queue)
        }
    }

    static func receive(_ connection: NWConnection, exactly count: Int) async throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            let needed = count - data.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: needed) { content, _, complete, error in
                    if let error { continuation.resume(throwing: RemoteError.connectionFailed(RemoteMessageConnection.describe(error))) }
                    else if let content, !content.isEmpty { continuation.resume(returning: content) }
                    else if complete { continuation.resume(throwing: RemoteError.closed) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            data.append(chunk)
        }
        return data
    }

    static func send(_ connection: NWConnection, _ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: RemoteError.connectionFailed(RemoteMessageConnection.describe(error))) }
                else { continuation.resume() }
            })
        }
    }

    /// The port of a loopback endpoint; nil for any other endpoint.
    static func loopbackPort(_ endpoint: NWEndpoint) -> UInt16? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        let loopback = switch host {
        case .ipv4(let address): address.isLoopback
        case .ipv6(let address): address.isLoopback || address.asIPv4?.isLoopback == true
        default: false
        }
        return loopback ? port.rawValue : nil
    }
}

/// Copies bytes both ways between two connections until either ends, then closes both. Each
/// direction pipelines reads and writes up to a bounded in-flight window, keeping USB and
/// loopback links saturated while still applying back pressure to a slow peer.
enum RemoteSplice {
    static let chunkSize = 256 << 10
    static let maxInFlightBytes = 2 << 20

    static func start(_ first: NWConnection, _ second: NWConnection, onEnd: @escaping @Sendable () -> Void = {}) {
        let once = Once()
        let end: @Sendable () -> Void = {
            once.run {
                first.cancel()
                second.cancel()
                onEnd()
            }
        }
        Direction(source: first, sink: second, end: end).start()
        Direction(source: second, sink: first, end: end).start()
    }

    private final class Direction: @unchecked Sendable {
        private let source: NWConnection
        private let sink: NWConnection
        private let end: @Sendable () -> Void
        private let lock = NSLock()
        private var inFlightBytes = 0
        private var reading = false
        private var stopped = false

        init(source: NWConnection, sink: NWConnection, end: @escaping @Sendable () -> Void) {
            self.source = source
            self.sink = sink
            self.end = end
        }

        func start() {
            scheduleReadIfNeeded()
        }

        private func scheduleReadIfNeeded() {
            let shouldRead = lock.withLock { () -> Bool in
                guard !stopped, !reading, inFlightBytes < RemoteSplice.maxInFlightBytes else { return false }
                reading = true
                return true
            }
            guard shouldRead else { return }
            source.receive(minimumIncompleteLength: 1, maximumLength: RemoteSplice.chunkSize) { content, _, complete, error in
                self.handleReceive(content: content, complete: complete, error: error)
            }
        }

        private func handleReceive(content: Data?, complete: Bool, error: NWError?) {
            if let content, !content.isEmpty {
                let count = content.count
                let shouldSend = lock.withLock { () -> Bool in
                    reading = false
                    guard !stopped else { return false }
                    inFlightBytes += count
                    return true
                }
                guard shouldSend else { return }
                let finishAfterSend = complete || error != nil
                sink.send(content: content, completion: .contentProcessed { sendError in
                    self.handleSendComplete(bytes: count, error: sendError, finishAfterSend: finishAfterSend)
                })
                if !finishAfterSend {
                    scheduleReadIfNeeded()
                }
            } else if complete || error != nil {
                finish()
            } else {
                lock.withLock { reading = false }
                scheduleReadIfNeeded()
            }
        }

        private func handleSendComplete(bytes: Int, error: NWError?, finishAfterSend: Bool) {
            if error != nil || finishAfterSend {
                finish()
                return
            }
            lock.withLock { inFlightBytes = max(0, inFlightBytes - bytes) }
            scheduleReadIfNeeded()
        }

        private func finish() {
            let shouldEnd = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                stopped = true
                return true
            }
            if shouldEnd { end() }
        }
    }
}
