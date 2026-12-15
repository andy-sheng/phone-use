import Foundation

/// Reads the daemon's scrcpy audio relay: a token line out, then scrcpy's 4-byte codec ID and
/// its 12-byte-header packets in.
enum AndroidAudioRelay {
    typealias TransportFactory = @Sendable (UInt16) -> any ScrcpyVideoTransport

    /// scrcpy's codec ID for AAC.
    static let aacCodec = Data([0, 0x61, 0x61, 0x63])
    /// AAC frames are a few hundred bytes; anything far larger is not audio.
    static let maximumPacketSize = 64 * 1024

    static func stream(endpoint: AndroidVideoEndpoint,
                       transportFactory: @escaping TransportFactory = { ScrcpyByteStream(port: $0) },
                       release: @escaping @Sendable () async -> Void) -> DeviceAudioStream {
        let (packets, continuation) = AsyncThrowingStream<DeviceAudioPacket, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(256))
        let transport = transportFactory(endpoint.port)
        let reading = Task.detached(priority: .high) {
            do {
                try await transport.open()
                try await transport.write(Data((endpoint.token + "\n").utf8))
                guard try await transport.read(exactly: 4) == aacCodec else {
                    throw ScrcpyVideoError.malformed("Android audio did not negotiate AAC")
                }
                while !Task.isCancelled {
                    let header = try ScrcpyPacketHeader(await transport.read(exactly: 12))
                    guard header.payloadSize <= maximumPacketSize else {
                        throw ScrcpyVideoError.malformed("audio packet is too large")
                    }
                    let payload = try await transport.read(exactly: header.payloadSize)
                    continuation.yield(DeviceAudioPacket(isConfiguration: header.isConfiguration,
                                                         presentationTime: header.presentationTime, data: payload))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? nil : error)
            }
            transport.close()
            await release()
        }
        let stop: @Sendable () -> Void = {
            reading.cancel()
            transport.close()
        }
        continuation.onTermination = { _ in stop() }
        return DeviceAudioStream(packets: packets, onStop: stop)
    }
}
