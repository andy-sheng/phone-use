import AVFoundation
import Foundation

/// Receives samples on the stream's existing delivery queue. No second device connection is opened.
final class ScreenRecordingSink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let frameCapture = ScreenFrameCapture()
    private let lock = NSLock()
    /// Several clients can record the same stream at once, such as the preview and an agent.
    private var recordings: [StreamRecording] = []
    private var preroll = RecordingPreroll()
    private var meter = FrameMeter()
    /// Called about once a second with the frame rate while a capture output delivers frames.
    /// Nothing is called while the device sends none, such as when its screen is off.
    var onFrameRate: (@Sendable (Double) -> Void)?

    func start(to destination: URL) throws -> StreamRecording {
        try lock.withLock {
            // The frames since the last keyframe let the movie open on the screen as it is now.
            let next = try StreamRecording(destination: destination, preroll: preroll.samples)
            recordings = recordings.filter(\.isRunning) + [next]
            return next
        }
    }

    func append(_ sample: CMSampleBuffer) {
        frameCapture.append(sample)
        let uptime = ProcessInfo.processInfo.systemUptime
        let targets = lock.withLock {
            preroll.append(sample, at: uptime)
            return recordings
        }
        for recording in targets { recording.append(sample, at: uptime) }
    }

    func fail(_ message: String) {
        for recording in lock.withLock({ recordings }) { recording.fail(message) }
    }

    /// The stream stopped or starts over at a keyframe; earlier frames no longer lead up to it.
    func reset() {
        frameCapture.reset()
        lock.withLock { preroll.reset() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        append(sampleBuffer)
        if let fps = lock.withLock({ meter.tick() }) { onFrameRate?(fps) }
    }
}

/// The compressed frames since the last keyframe. Keyframes can be seconds apart (scrcpy sends
/// one every 10 seconds, Mirror fewer on a still screen), so a recording that waited for the next
/// one would start late and lose short takes. Pixel buffers need none and are never kept.
struct RecordingPreroll {
    struct Sample {
        let sample: CMSampleBuffer
        let uptime: TimeInterval
    }

    static let maximumSamples = 1_200
    static let maximumBytes = 32 << 20
    private(set) var samples: [Sample] = []
    private var bytes = 0

    mutating func append(_ sample: CMSampleBuffer, at uptime: TimeInterval) {
        guard CMSampleBufferGetImageBuffer(sample) == nil else { return reset() }
        if StreamRecording.isSync(sample) { reset() } else if samples.isEmpty { return }
        let size = CMSampleBufferGetTotalSampleSize(sample)
        // A longer run waits for the next keyframe rather than holding more memory.
        guard samples.count < Self.maximumSamples, bytes + size <= Self.maximumBytes else { return reset() }
        samples.append(Sample(sample: sample, uptime: uptime))
        bytes += size
    }

    mutating func reset() {
        samples.removeAll()
        bytes = 0
    }
}

/// Writes USB pixel buffers as H.264, or remuxes Mirror's HEVC and Android's H.264 samples
/// without re-encoding. All appends and the transition to finishing are serialized; back
/// pressure drops frames.
final class StreamRecording: ScreenRecordingSession, @unchecked Sendable {
    let destination: URL
    private let lock = NSLock()
    private var writer: AVAssetWriter
    private var input: AVAssetWriterInput?
    private var format: CMFormatDescription?
    /// The uptime at media time zero: the first frame written.
    private var origin: TimeInterval?
    /// Where the movie starts playing. Preroll frames before it are written but edited out.
    private var sessionStart = CMTime.zero
    private var lastTime = CMTime.invalid
    private var stopping = false
    private var failure: Error?

    /// Starts with `preroll`, the compressed frames since the last keyframe, so the movie opens
    /// on the screen as it is now. All but the last only decode it and are not shown.
    init(destination: URL, preroll: [RecordingPreroll.Sample] = []) throws {
        self.destination = destination
        writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        guard !preroll.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        do {
            try lock.withLock {
                for frame in preroll.dropLast() { try write(frame.sample, at: frame.uptime, presentingFrom: now) }
                // The last one is the frame on screen, so it opens the movie. Left at its own time, a
                // screen that then stays still has no frame after the start: AVFoundation saves an
                // empty movie before macOS 27, and plays the preroll itself on macOS 27.
                if let shown = preroll.last { try write(shown.sample, at: now, presentingFrom: now) }
            }
        } catch {
            // Start empty instead: the movie then begins at the next keyframe.
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
            input = nil
            format = nil
            origin = nil
            sessionStart = .zero
            lastTime = .invalid
        }
    }

    var isRunning: Bool { lock.withLock { !stopping && failure == nil && writer.status != .failed } }

    static func isSync(_ sample: CMSampleBuffer) -> Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }

    func fail(_ message: String) {
        lock.withLock {
            if !stopping && failure == nil { failure = DeviceHubError.serviceFailed(message) }
        }
    }

    func append(_ sample: CMSampleBuffer, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard !stopping, failure == nil else { return }
            do { try write(sample, at: uptime) } catch { failure = error }
        }
    }

    /// Call with `lock` held. The first frame begins the movie; `presentingFrom` is the uptime
    /// playback starts at when that is later than the frame.
    private func write(_ sample: CMSampleBuffer, at uptime: TimeInterval, presentingFrom: TimeInterval? = nil) throws {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let compressed = CMSampleBufferGetImageBuffer(sample) == nil
        if input == nil {
            // A delta frame cannot begin a standalone movie.
            if compressed && !Self.isSync(sample) { return }
            let size = CMVideoFormatDescriptionGetDimensions(description)
            let settings: [String: Any]? = compressed ? nil : [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            ]
            let track = AVAssetWriterInput(mediaType: .video, outputSettings: settings, sourceFormatHint: description)
            track.expectsMediaDataInRealTime = true
            guard writer.canAdd(track) else { throw DeviceHubError.serviceFailed(L("Unsupported recording video format")) }
            writer.add(track)
            guard writer.startWriting() else { throw writer.error ?? DeviceHubError.serviceFailed(L("Cannot start recording")) }
            sessionStart = CMTime(seconds: max(0, (presentingFrom ?? uptime) - uptime), preferredTimescale: 60000)
            writer.startSession(atSourceTime: sessionStart)
            input = track
            format = description
            origin = uptime
        }
        // A rotated stream needs a new movie track. Finalize the playable part and report it.
        guard let format, CMFormatDescriptionEqual(format, otherFormatDescription: description) else {
            throw DeviceHubError.serviceFailed(L("The video format changed. Start a new recording after rotation."))
        }
        guard let input else { return }
        guard input.isReadyForMoreMediaData else {
            if compressed { throw DeviceHubError.serviceFailed(L("Recording could not keep up with the video stream")) }
            return
        }
        var time = CMTime(seconds: uptime - (origin ?? uptime), preferredTimescale: 60000)
        if lastTime.isValid && time <= lastTime { time = lastTime + CMTime(value: 1, timescale: 60000) }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
                                       presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &copy) == noErr,
            let copy, input.append(copy) else {
            throw writer.error ?? DeviceHubError.serviceFailed(L("Cannot write recording frame"))
        }
        lastTime = time
    }

    func stop() async throws -> URL {
        let recordingFailure = try lock.withLock {
            guard !stopping else { throw DeviceHubError.serviceFailed(L("Recording is already stopping")) }
            stopping = true
            guard input != nil, lastTime.isValid, writer.status == .writing else {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destination)
                throw failure ?? writer.error ?? DeviceHubError.serviceFailed(L("No video frames were recorded"))
            }
            let elapsed = CMTime(seconds: ProcessInfo.processInfo.systemUptime - (origin ?? 0), preferredTimescale: 60000)
            let frame = CMTime(value: 1, timescale: 60)
            writer.endSession(atSourceTime: max(lastTime + frame, elapsed, sessionStart + frame))
            input?.markAsFinished()
            return failure
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? DeviceHubError.serviceFailed(L("The screen recording was not saved"))
        }
        if let recordingFailure { throw recordingFailure }
        return destination
    }

    deinit {
        if writer.status == .writing { writer.cancelWriting() }
    }
}
