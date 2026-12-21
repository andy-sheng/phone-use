import AVFoundation
import PhoneUseRemote

/// Plays a device's sound from the Mac: AAC-LC packets decoded as they arrive and played with a
/// short buffer. Sound that piles up behind a slow link is dropped rather than played late.
final class DeviceAudioPlayer: @unchecked Sendable {
    /// Packets wait at most about this many AAC frames (21 ms each at 48 kHz) to be played.
    private static let maximumQueued = 8
    /// After running dry, wait for this many frames so a jittery link does not crackle.
    private static let resumeQueued = 3

    private let queue = DispatchQueue(label: "cn.andysheng.phoneuse.mobile.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var stream: UInt8?
    private var configuration: Data?
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private var outputFormat: AVAudioFormat?
    private var queued = 0
    private var buffering = true
    /// Buffers dropped by a reset still report being played; only the current ones count.
    private var generation = 0

    init() {
        engine.attach(player)
    }

    /// Plays packets of `stream` until `stop`. The caller holds the playback audio session.
    func start(stream: UInt8) {
        queue.async { [self] in
            reset()
            self.stream = stream
        }
    }

    func stop() {
        queue.async { [self] in
            stream = nil
            reset()
        }
    }

    /// Called from the network reader with every audio packet, in order.
    func enqueue(_ packet: RemoteAudioPacket) {
        queue.async { [self] in
            guard packet.stream == stream else { return }
            if packet.config {
                guard packet.payload != configuration else { return }
                configure(packet.payload)
            } else {
                decode(packet.payload)
            }
        }
    }

    private func reset() {
        player.stop()
        if engine.isRunning { engine.stop() }
        configuration = nil
        converter = nil
        inputFormat = nil
        outputFormat = nil
        queued = 0
        buffering = true
        generation += 1
    }

    private func configure(_ config: Data) {
        reset()
        guard let (sampleRate, channels) = AudioSpecificConfig.parse(config) else { return }
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &description),
              let output = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels),
              let converter = AVAudioConverter(from: input, to: output) else { return }
        converter.magicCookie = config
        configuration = config
        self.converter = converter
        inputFormat = input
        outputFormat = output
        engine.connect(player, to: engine.mainMixerNode, format: output)
    }

    private func decode(_ payload: Data) {
        guard let converter, let inputFormat, let outputFormat, !payload.isEmpty else { return }
        // Behind by more than the buffer allows: skip this frame to catch up.
        guard queued < Self.maximumQueued else { return }
        let compressed = AVAudioCompressedBuffer(format: inputFormat, packetCapacity: 1, maximumPacketSize: payload.count)
        payload.withUnsafeBytes { compressed.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
        compressed.byteLength = UInt32(payload.count)
        compressed.packetCount = 1
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(payload.count))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 2048) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return compressed
        }
        guard status != .error, pcm.frameLength > 0 else { return }
        play(pcm)
    }

    private func play(_ buffer: AVAudioPCMBuffer) {
        if !engine.isRunning {
            // A call or route change stops the engine; start it again with the next sound.
            do { try engine.start() } catch { return }
            buffering = true
        }
        queued += 1
        let generation = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.queue.async { if self?.generation == generation { self?.played() } }
        }
        if buffering, queued >= Self.resumeQueued {
            buffering = false
            player.play()
        }
    }

    private func played() {
        queued = max(0, queued - 1)
        if queued == 0, !buffering {
            buffering = true
            player.pause()
        }
    }
}

/// The two-byte description that precedes AAC frames: sample rate and channel count.
enum AudioSpecificConfig {
    private static let sampleRates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
                                                16000, 12000, 11025, 8000, 7350]

    static func parse(_ data: Data) -> (sampleRate: Double, channels: UInt32)? {
        var reader = BitReader(bytes: [UInt8](data))
        guard var objectType = reader.read(5) else { return nil }
        if objectType == 31 { objectType = 32 + (reader.read(6) ?? 0) }
        guard let index = reader.read(4) else { return nil }
        let sampleRate: Double
        if index == 15 {
            guard let explicit = reader.read(24) else { return nil }
            sampleRate = Double(explicit)
        } else {
            guard Int(index) < sampleRates.count else { return nil }
            sampleRate = sampleRates[Int(index)]
        }
        guard objectType > 0, let channels = reader.read(4), (1...8).contains(channels), sampleRate > 0 else { return nil }
        return (sampleRate, channels)
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0

        mutating func read(_ count: Int) -> UInt32? {
            guard position + count <= bytes.count * 8 else { return nil }
            var value: UInt32 = 0
            for _ in 0..<count {
                let bit = (bytes[position / 8] >> (7 - UInt8(position % 8))) & 1
                value = value << 1 | UInt32(bit)
                position += 1
            }
            return value
        }
    }
}
