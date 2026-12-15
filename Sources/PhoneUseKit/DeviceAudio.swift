import Foundation

/// One AAC-LC access unit of a device's sound, raw without ADTS, or with `isConfiguration` the
/// AudioSpecificConfig that describes the units after it.
public struct DeviceAudioPacket: Equatable, Sendable {
    public let isConfiguration: Bool
    /// Microseconds on the device's capture clock.
    public let presentationTime: UInt64
    public let data: Data

    public init(isConfiguration: Bool, presentationTime: UInt64, data: Data) {
        self.isConfiguration = isConfiguration
        self.presentationTime = presentationTime
        self.data = data
    }
}

/// A device's sound until `stop()`. `packets` begins with a configuration packet and ends with
/// an error when capture fails or the device goes away.
public final class DeviceAudioStream: Sendable {
    public let packets: AsyncThrowingStream<DeviceAudioPacket, Error>
    private let onStop: @Sendable () -> Void

    public init(packets: AsyncThrowingStream<DeviceAudioPacket, Error>, onStop: @escaping @Sendable () -> Void) {
        self.packets = packets
        self.onStop = onStop
    }

    public func stop() { onStop() }
}
