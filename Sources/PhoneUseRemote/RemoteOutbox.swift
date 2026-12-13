import Foundation

/// Sends a connection's messages one at a time, in the order they were queued. Separate tasks
/// calling `send` directly may reach the network in any order, which would let a touch's end
/// overtake its start.
public final class RemoteOutbox: @unchecked Sendable {
    private struct Item {
        let message: RemoteMessageConnection.Message
        let sent: CheckedContinuation<Void, Error>?
    }

    private let continuation: AsyncStream<Item>.Continuation
    private let sender: Task<Void, Never>

    public init(connection: RemoteMessageConnection) {
        let (items, continuation) = AsyncStream<Item>.makeStream()
        self.continuation = continuation
        sender = Task {
            for await item in items {
                do {
                    try await connection.send(item.message)
                    item.sent?.resume()
                } catch {
                    item.sent?.resume(throwing: error)
                }
            }
        }
    }

    deinit { continuation.finish() }

    /// Queues a message without waiting for it.
    public func post(_ message: RemoteMessageConnection.Message) {
        _ = continuation.yield(Item(message: message, sent: nil))
    }

    public func post<Value: Encodable>(json value: Value) {
        guard let data = try? RemoteCoding.encode(value) else { return }
        post(.json(data))
    }

    /// Queues a message and waits until the network has taken it, after everything queued before.
    public func send(_ message: RemoteMessageConnection.Message) async throws {
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
            if case .terminated = continuation.yield(Item(message: message, sent: sent)) {
                sent.resume(throwing: RemoteError.closed)
            }
        }
    }

    public func send<Value: Encodable>(json value: Value) async throws {
        try await send(.json(RemoteCoding.encode(value)))
    }

    /// Sends what is queued, then stops taking messages.
    public func finish() {
        continuation.finish()
    }
}
