import AVFoundation
import PhoneUseRemote

enum RecordingOutcome: Sendable {
    case saved(URL)
    /// No picture arrived, so there is nothing to keep.
    case empty
    case failed(String)
}

/// Records shown devices into a movie, fed from the network reader.
protocol MovieRecorder: AnyObject, Sendable {
    /// Asks the Mac for key frames, after the recording starts or had to skip frames.
    var onNeedsKeyFrame: (@Sendable () -> Void)? { get set }
    /// The recording cannot go on, such as after the device rotated; called once, off the main actor.
    var onInterrupted: (@Sendable (String) -> Void)? { get set }
    /// Returns false when it cannot start.
    func start() -> Bool
    /// Every video packet of every shown device, in order.
    func append(_ packet: RemoteVideoPacket, from deviceID: String)
    /// The forwarded device sound, timed on the video clock.
    func append(audio packet: RemoteAudioPacket)
    func finish() async -> RecordingOutcome
}

/// Writes one device's H.264 stream into a movie as it arrives, without decoding or
/// re-encoding it. The Mac sends a frame only when the screen changes, so the movie has a
/// variable frame rate and a still screen costs nothing. Sound forwarded when the recording
/// starts is copied in alongside.
final class ScreenRecorder: MovieRecorder, @unchecked Sendable {
    typealias Outcome = RecordingOutcome

    var onNeedsKeyFrame: (@Sendable () -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?

    /// The recorded device; packets of other devices are ignored.
    let deviceID: String
    private let audioConfiguration: Data?
    private var audio: AACTrack?
    private var lastAudioTimestamp: UInt64?

    init(deviceID: String, audioConfiguration: Data? = nil) {
        self.deviceID = deviceID
        self.audioConfiguration = audioConfiguration
    }

    private let lock = NSLock()
    private var active = false
    private var file: URL?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var parameterSets: [Data] = []
    private var format: CMVideoFormatDescription?
    private var firstTimestamp: UInt64 = 0
    private var lastTimestamp: UInt64?
    private var firstArrival: ContinuousClock.Instant?
    private var waitingForKeyFrame = true
    private var interruption: String?

    var isRecording: Bool { lock.withLock { active } }

    /// Starts with the next key frame. Returns false when already recording.
    func start() -> Bool {
        let started = lock.withLock { () -> Bool in
            guard !active else { return false }
            active = true
            file = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneUse-\(UUID().uuidString).mp4")
            writer = nil
            input = nil
            parameterSets = []
            format = nil
            lastTimestamp = nil
            firstArrival = nil
            waitingForKeyFrame = true
            interruption = nil
            audio = nil
            lastAudioTimestamp = nil
            return true
        }
        if started { onNeedsKeyFrame?() }
        return started
    }

    func append(_ packet: RemoteVideoPacket, from deviceID: String) {
        guard deviceID == self.deviceID else { return }
        append(packet)
    }

    func append(audio packet: RemoteAudioPacket) {
        lock.withLock {
            guard active, interruption == nil, !packet.config, let audio, writer != nil,
                  packet.timestamp >= firstTimestamp, lastAudioTimestamp.map({ packet.timestamp > $0 }) ?? true else { return }
            let time = CMTime(value: CMTimeValue(packet.timestamp - firstTimestamp), timescale: 1_000_000)
            if audio.append(packet.payload, at: time) { lastAudioTimestamp = packet.timestamp }
        }
    }

    /// Called from the network reader with every packet of the recorded device, in order.
    func append(_ packet: RemoteVideoPacket) {
        var needsKeyFrame = false
        var interrupted: String?
        lock.withLock {
            guard active, interruption == nil else { return }
            if writer == nil {
                guard packet.key, !packet.parameterSets.isEmpty else { return }
                do {
                    try begin(with: packet)
                } catch {
                    interruption = L("Recording could not start: \(error.localizedDescription)")
                    interrupted = interruption
                    return
                }
            } else if !packet.parameterSets.isEmpty && packet.parameterSets != parameterSets {
                // A passthrough track keeps the format it started with; rotation or a new size ends it.
                interruption = L("The screen changed orientation or size, so recording ended")
                interrupted = interruption
                return
            }
            guard let input, let format, packet.timestamp >= firstTimestamp,
                  lastTimestamp.map({ packet.timestamp > $0 }) ?? true else { return }
            if waitingForKeyFrame {
                guard packet.key else { return }
                waitingForKeyFrame = false
            }
            let time = CMTime(value: CMTimeValue(packet.timestamp - firstTimestamp), timescale: 1_000_000)
            guard input.isReadyForMoreMediaData,
                  let sample = H264Samples.sample(packet.nalUnits, format: format, isKey: packet.key, presentationTime: time),
                  input.append(sample) else {
                // A skipped frame breaks every frame predicted from it; carry on from a new key frame.
                waitingForKeyFrame = true
                needsKeyFrame = true
                return
            }
            lastTimestamp = packet.timestamp
        }
        if needsKeyFrame { onNeedsKeyFrame?() }
        if let interrupted { onInterrupted?(interrupted) }
    }

    /// Must be called with the lock held.
    private func begin(with packet: RemoteVideoPacket) throws {
        guard let file, let format = H264Samples.format(from: packet.parameterSets) else {
            throw RecorderError(L("The format of the device screen cannot be recorded"))
        }
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw RecorderError(L("The format of the device screen cannot be recorded")) }
        writer.add(input)
        if let audioConfiguration, let track = AACTrack(configuration: audioConfiguration), writer.canAdd(track.input) {
            writer.add(track.input)
            audio = track
        }
        guard writer.startWriting() else { throw writer.error ?? RecorderError(L("The recording could not be written")) }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.input = input
        self.format = format
        parameterSets = packet.parameterSets
        firstTimestamp = packet.timestamp
        firstArrival = .now
    }

    /// Ends the movie where the user stopped, so a still last screen keeps its length.
    func finish() async -> Outcome {
        let taken = lock.withLock { () -> (AVAssetWriter, AVAssetWriterInput, URL, CMTime)? in
            defer {
                active = false
                writer = nil
                input = nil
            }
            guard active, let writer, let input, let file, let firstArrival, lastTimestamp != nil else {
                writer?.cancelWriting()
                return nil
            }
            // A session ending at the last frame's own time would drop that frame; show it at least this long.
            let lastFrame = Double((lastTimestamp ?? firstTimestamp) - firstTimestamp) / 1_000_000 + 1.0 / 30
            let elapsed = (ContinuousClock.now - firstArrival).recorderSeconds
            // An interruption ends the movie after its last frame rather than at the button press.
            let end = interruption == nil ? max(lastFrame, elapsed) : lastFrame
            return (writer, input, file, CMTime(seconds: end, preferredTimescale: 1_000_000))
        }
        guard let (writer, input, file, end) = taken else {
            discardFile()
            return .empty
        }
        input.markAsFinished()
        lock.withLock { audio }?.input.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: file)
            return .failed(writer.error?.localizedDescription ?? L("The recording could not be written"))
        }
        return .saved(file)
    }

    private func discardFile() {
        let file = lock.withLock { () -> URL? in
            defer { self.file = nil }
            return self.file
        }
        if let file { try? FileManager.default.removeItem(at: file) }
    }

}

struct RecorderError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A device's AAC sound in a movie, copied without re-encoding.
struct AACTrack {
    let input: AVAssetWriterInput
    private let format: CMAudioFormatDescription

    init?(configuration: Data) {
        guard let (sampleRate, channels) = AudioSpecificConfig.parse(configuration) else { return nil }
        var description = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: channels, mBitsPerChannel: 0, mReserved: 0)
        var format: CMAudioFormatDescription?
        let status = configuration.withUnsafeBytes { cookie in
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                           magicCookieSize: cookie.count, magicCookie: cookie.baseAddress,
                                           extensions: nil, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { return nil }
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        self.format = format
    }

    /// One AAC frame. Returns false when the writer could not take it, which loses only that frame.
    func append(_ frame: Data, at time: CMTime) -> Bool {
        guard input.isReadyForMoreMediaData, !frame.isEmpty else { return false }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: frame.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: frame.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              frame.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                    offsetIntoDestination: 0, dataLength: frame.count) }) == noErr
        else { return false }
        var packet = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(frame.count))
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, presentationTimeStamp: time,
            packetDescriptions: &packet, sampleBufferOut: &sample) == noErr, let sample else { return false }
        return input.append(sample)
    }
}

/// Turns the Mac's length-prefixed H.264 access units into Core Media samples.
enum H264Samples {
    static func format(from sets: [Data]) -> CMVideoFormatDescription? {
        guard sets.count >= 2, sets.allSatisfy({ !$0.isEmpty }) else { return nil }
        let buffers = sets.map { set -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = buffer.initialize(from: set)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0.baseAddress!) }
        let sizes = buffers.map(\.count)
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
            nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        return status == noErr ? format : nil
    }

    /// `presentationTime` nil leaves the sample untimed, for display as soon as it is decoded.
    static func sample(_ units: Data, format: CMVideoFormatDescription, isKey: Bool,
                       presentationTime: CMTime? = nil) -> CMSampleBuffer? {
        guard !units.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: units.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: units.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = units.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: units.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = units.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: presentationTime ?? .invalid,
                                        decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if presentationTime == nil {
                // Live video: show each frame as it arrives instead of scheduling it.
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            if !isKey {
                CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sample
    }
}

private extension Duration {
    var recorderSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
