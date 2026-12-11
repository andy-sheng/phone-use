import Foundation
import Network

public enum RemoteError: Error, CustomStringConvertible, Equatable, Sendable {
    case closed
    case timedOut
    case connectionFailed(String)
    case protocolViolation(String)
    case rejected(String)

    public var description: String {
        switch self {
        case .closed: "连接已断开"
        case .timedOut: "连接超时"
        case .connectionFailed(let message): "无法连接：\(message)"
        case .protocolViolation(let message): "通信数据无效：\(message)"
        case .rejected(let message): message
        }
    }

    /// The TLS handshake failed. With pre-shared keys that means the peers hold different keys:
    /// a wrong pairing code, or a key the Mac no longer accepts.
    public var isHandshakeFailure: Bool {
        if case .connectionFailed(let message) = self { message.hasPrefix(RemoteMessageConnection.tlsPrefix) } else { false }
    }
}

/// Framed messages over an `NWConnection`: one byte of kind, a big-endian 32-bit length, then
/// the payload. JSON carries control messages; binary carries video and screenshots.
public final class RemoteMessageConnection: @unchecked Sendable {
    public enum Message: Equatable, Sendable {
        case json(Data)
        case binary(Data)
    }

    public static let maximumPayload = 64 << 20

    public let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var closed = false

    public init(_ connection: NWConnection, queue: DispatchQueue = DispatchQueue(label: "cn.andysheng.phoneuse.remote.connection")) {
        self.connection = connection
        self.queue = queue
    }

    /// Starts the connection and waits for the TLS handshake. A connection that cannot reach its
    /// peer or fails authentication reports `.waiting`, which counts as a failure here.
    public func start(timeout: Duration = .seconds(10)) async throws {
        try await withTaskCancellationHandler {
            try await waitUntilReady(timeout: timeout)
        } onCancel: {
            cancel()
        }
    }

    /// Like `receive()`, but closes the connection if nothing arrives in time.
    public func receive(timeout: Duration) async throws -> Message {
        let expiry = Once(), expired = Once()
        queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in
            expiry.run { expired.run {}; self?.cancel() }
        }
        defer { expiry.run {} }
        do { return try await receive() }
        catch { throw expired.hasRun ? RemoteError.timedOut : error }
    }

    private func waitUntilReady(timeout: Duration) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    once.run { continuation.resume() }
                case .waiting(let error), .failed(let error):
                    once.run { continuation.resume(throwing: Self.startError(error)) }
                    self?.cancel()
                case .cancelled:
                    once.run { continuation.resume(throwing: RemoteError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout.seconds) { [weak self] in
                // Only a connection still starting times out; a ready one stays open.
                var expired = false
                once.run {
                    expired = true
                    continuation.resume(throwing: RemoteError.timedOut)
                }
                if expired { self?.cancel() }
            }
        }
    }

    public func send(_ message: Message) async throws {
        let (kind, payload): (UInt8, Data) = switch message {
        case .json(let data): (0, data)
        case .binary(let data): (1, data)
        }
        guard payload.count <= Self.maximumPayload else { throw RemoteError.protocolViolation("消息过大") }
        var frame = Data(capacity: payload.count + 5)
        frame.append(kind)
        Self.append(UInt32(payload.count), to: &frame)
        frame.append(payload)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: RemoteError.connectionFailed(Self.describe(error))) }
                else { continuation.resume() }
            })
        }
    }

    public func send<Value: Encodable>(json value: Value) async throws {
        try await send(.json(RemoteCoding.encode(value)))
    }

    /// The next message. Only one receive may be outstanding at a time.
    public func receive() async throws -> Message {
        let header = try await read(exactly: 5)
        let length = header[header.startIndex + 1..<header.startIndex + 5].reduce(0) { ($0 << 8) | Int($1) }
        guard length <= Self.maximumPayload else { throw RemoteError.protocolViolation("消息过大") }
        let payload = length == 0 ? Data() : try await read(exactly: length)
        switch header[header.startIndex] {
        case 0: return .json(payload)
        case 1: return .binary(payload)
        default: throw RemoteError.protocolViolation("未知消息类型")
        }
    }

    public func cancel() {
        lock.lock()
        let wasClosed = closed
        closed = true
        lock.unlock()
        if !wasClosed { connection.cancel() }
    }

    private func read(exactly count: Int) async throws -> Data {
        var data = Data(capacity: count)
        while data.count < count {
            let needed = count - data.count
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: min(needed, 1 << 20)) { content, _, complete, error in
                    if let error { continuation.resume(throwing: RemoteError.connectionFailed(Self.describe(error))) }
                    else if let content, !content.isEmpty { continuation.resume(returning: content) }
                    else if complete { continuation.resume(throwing: RemoteError.closed) }
                    else { continuation.resume(returning: Data()) }
                }
            }
            data.append(chunk)
        }
        return data
    }

    static func append(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    static let tlsPrefix = "TLS"

    /// errSSLClosedGraceful, errSSLClosedAbort and errSSLClosedNoNotify: the peer hung up before
    /// the handshake finished, without trying a key.
    static let hangUpStatuses: Set<OSStatus> = [-9805, -9806, -9816]

    static let unreachableCodes: Set<POSIXErrorCode> = [.ECONNREFUSED, .ECONNRESET, .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH, .ENETDOWN, .ETIMEDOUT]

    static func startError(_ error: NWError) -> RemoteError {
        if case .tls(let status) = error, hangUpStatuses.contains(status) { return .closed }
        return .connectionFailed(describe(error))
    }

    static func describe(_ error: NWError) -> String {
        switch error {
        case .tls(let status): "\(tlsPrefix) \(status)（配对信息可能已失效）"
        case .posix(let code) where unreachableCodes.contains(code): "Mac 不在线，或 PhoneUse 的远程访问已关闭"
        default: error.localizedDescription
        }
    }
}

/// Resumes a continuation once, whichever callback arrives first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }

    var hasRun: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }
}

extension Duration {
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// JSON with stable key order, so tests and logs compare predictably.
public enum RemoteCoding {
    public static func encode<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    public static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw RemoteError.protocolViolation("\(error)") }
    }
}
