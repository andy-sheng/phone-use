import Foundation

/// Sends a connection's messages one at a time, in the order they were queued. Separate tasks
/// calling `send` directly may reach the network in any order, which would let a touch's end
/// overtake its start.
public final class RemoteOutbox: @unchecked Sendable {
    private struct Item {
        let message: RemoteMessageConnection.Message
        let coalesceKey: String?
        let sent: CheckedContinuation<Void, Error>?
    }

    private let lock = NSLock()
    private var queue: [Item] = []
    private var head = 0
    private var finished = false
    private var waiter: CheckedContinuation<Item?, Never>?
    private var sender: Task<Void, Never>?

    public init(connection: RemoteMessageConnection) {
        sender = Task(priority: .high) { [weak self] in
            while let item = await self?.nextItem() {
                do {
                    try await connection.send(item.message)
                    item.sent?.resume()
                } catch {
                    item.sent?.resume(throwing: error)
                }
            }
        }
    }

    deinit { finish() }

    /// Queues a message without waiting for it. When `coalesceKey` is set and the last still-queued
    /// message shares the same key, the newer message replaces it so high-rate updates (such as
    /// touch drags) never build a lag backlog.
    public func post(_ message: RemoteMessageConnection.Message, coalesceKey: String? = nil) {
        _ = enqueue(Item(message: message, coalesceKey: coalesceKey, sent: nil))
    }

    public func post<Value: Encodable>(json value: Value, coalesceKey: String? = nil) {
        guard let data = try? RemoteCoding.encode(value) else { return }
        post(.json(data), coalesceKey: coalesceKey)
    }

    /// Queues a message and waits until the network has taken it, after everything queued before.
    public func send(_ message: RemoteMessageConnection.Message) async throws {
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
            if !enqueue(Item(message: message, coalesceKey: nil, sent: sent)) {
                sent.resume(throwing: RemoteError.closed)
            }
        }
    }

    public func send<Value: Encodable>(json value: Value) async throws {
        try await send(.json(RemoteCoding.encode(value)))
    }

    /// Sends what is queued, then stops taking messages.
    public func finish() {
        let toResume: CheckedContinuation<Item?, Never>? = lock.withLock {
            finished = true
            let pending = waiter
            waiter = nil
            return pending
        }
        toResume?.resume(returning: nil)
    }

    @discardableResult
    private func enqueue(_ item: Item) -> Bool {
        var toResume: CheckedContinuation<Item?, Never>?
        let accepted = lock.withLock { () -> Bool in
            guard !finished else { return false }
            if let waiter {
                self.waiter = nil
                toResume = waiter
                return true
            }
            if let key = item.coalesceKey, item.sent == nil, head < queue.count,
               queue[queue.count - 1].coalesceKey == key, queue[queue.count - 1].sent == nil {
                queue[queue.count - 1] = item
                return true
            }
            queue.append(item)
            return true
        }
        toResume?.resume(returning: item)
        return accepted
    }

    private func nextItem() async -> Item? {
        if let item = lock.withLock({ popLocked() }) { return item }
        return await withCheckedContinuation { continuation in
            enum Decision { case item(Item), done, wait }
            let decision: Decision = lock.withLock {
                if let item = popLocked() { return .item(item) }
                if finished { return .done }
                waiter = continuation
                return .wait
            }
            switch decision {
            case .item(let item): continuation.resume(returning: item)
            case .done: continuation.resume(returning: nil)
            case .wait: break
            }
        }
    }

    private func popLocked() -> Item? {
        guard head < queue.count else { return nil }
        let item = queue[head]
        head += 1
        if head == queue.count {
            queue.removeAll(keepingCapacity: queue.count <= 64)
            head = 0
        } else if head >= 32 {
            queue.removeFirst(head)
            head = 0
        }
        return item
    }
}
