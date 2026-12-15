import Foundation

/// One capture of each device's sound, shared by every remote client listening to it. The daemon
/// relays one consumer per device, so a second listener must join the first capture rather than
/// start its own.
@MainActor
final class RemoteAudioFeeds {
    typealias Packets = AsyncThrowingStream<DeviceAudioPacket, Error>

    private final class Feed {
        var stream: DeviceAudioStream?
        var reading: Task<Void, Never>?
        /// Sent first to listeners that join after capture began.
        var configuration: DeviceAudioPacket?
        var listeners: [UUID: Packets.Continuation] = [:]
    }

    private var feeds: [String: Feed] = [:]

    var listeningDevices: Set<String> { Set(feeds.keys) }

    /// The device's sound from the shared capture, starting it with `open` for the first listener.
    /// Capture stops when the last listener's stream is cancelled or dropped.
    func listen(to deviceID: String, open: @escaping @MainActor () async throws -> DeviceAudioStream) -> Packets {
        let (packets, continuation) = Packets.makeStream(bufferingPolicy: .bufferingNewest(256))
        let feed: Feed
        if let existing = feeds[deviceID] {
            feed = existing
        } else {
            feed = Feed()
            feeds[deviceID] = feed
            start(feed, deviceID: deviceID, open: open)
        }
        if let configuration = feed.configuration { continuation.yield(configuration) }
        let id = UUID()
        feed.listeners[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.remove(id, deviceID: deviceID) }
        }
        return packets
    }

    private func start(_ feed: Feed, deviceID: String, open: @escaping @MainActor () async throws -> DeviceAudioStream) {
        feed.reading = Task { [weak self, weak feed] in
            var failure: Error?
            do {
                let stream = try await open()
                guard let feed, !Task.isCancelled, self?.feeds[deviceID] === feed else {
                    stream.stop()
                    return
                }
                feed.stream = stream
                for try await packet in stream.packets {
                    if packet.isConfiguration { feed.configuration = packet }
                    for listener in feed.listeners.values { listener.yield(packet) }
                }
            } catch {
                failure = error
            }
            guard let self, let feed, self.feeds[deviceID] === feed else { return }
            self.feeds[deviceID] = nil
            feed.stream?.stop()
            for listener in feed.listeners.values {
                listener.finish(throwing: failure ?? DeviceHubError.connectionClosed)
            }
        }
    }

    private func remove(_ id: UUID, deviceID: String) {
        guard let feed = feeds[deviceID], feed.listeners.removeValue(forKey: id) != nil, feed.listeners.isEmpty else {
            return
        }
        feeds[deviceID] = nil
        feed.reading?.cancel()
        feed.stream?.stop()
    }
}
