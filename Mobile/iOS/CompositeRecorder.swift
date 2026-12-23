import AVFoundation
import CoreImage
import PhoneUseRemote
import VideoToolbox

/// Records devices shown at once into one movie: decodes each device's stream, draws the
/// latest picture of each into its cell of a grid, and encodes the result. Rotation and size changes are redrawn rather than ending the recording. Sound
/// forwarded when the recording starts is copied in alongside.
final class CompositeRecorder: MovieRecorder, @unchecked Sendable {
    var onNeedsKeyFrame: (@Sendable () -> Void)?
    var onInterrupted: (@Sendable (String) -> Void)?

    private static let framesPerSecond = 30.0
    /// The movie's longer side, in pixels.
    private static let canvasLongSide = 1920.0
    /// Decoding that falls this many packets behind skips to the next key frame.
    private static let maximumBacklog = 24

    private let queue = DispatchQueue(label: "cn.andysheng.phoneuse.mobile.composite", qos: .userInitiated)
    private let lock = NSLock()
    private let deviceIDs: [String]
    private let canvas: CGRect
    /// Each device's cell in Core Image coordinates, which start at the bottom left.
    private let cells: [String: CGRect]
    private let audioConfiguration: Data?
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneUse-\(UUID().uuidString).mp4")

    // Queue only.
    private var decoders: [String: PaneDecoder] = [:]
    private var latest: [String: CVPixelBuffer] = [:]
    private var writer: AVAssetWriter?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audio: AACTrack?
    private var timer: DispatchSourceTimer?
    private var startedAt: ContinuousClock.Instant?
    private var lastFrameTime: CMTime?
    private var lastAppendAt: ContinuousClock.Instant?
    private var changed = false
    private var audioAnchor: (time: CMTime, timestamp: UInt64)?
    private var lastAudioTimestamp: UInt64?
    private var finished = false

    // Lock only.
    private var backlog = 0

    init(deviceIDs: [String], sizes: [String: CGSize], audioConfiguration: Data?) {
        self.deviceIDs = deviceIDs
        self.audioConfiguration = audioConfiguration
        (canvas, cells) = Self.layout(deviceIDs, sizes: sizes)
    }

    /// The grid that draws the devices largest within the movie's long side, every cell shaped
    /// like the tallest picture.
    static func layout(_ deviceIDs: [String], sizes: [String: CGSize]) -> (CGRect, [String: CGRect]) {
        let aspects = deviceIDs.compactMap { sizes[$0] }.filter { $0.width > 0 && $0.height > 0 }.map { $0.height / $0.width }
        let aspect = aspects.max() ?? 2.16
        // Any shape will do for the movie, so the grid only has to fit its long side both ways.
        let grid = RemoteGrid.fitting(deviceIDs.count, aspect: Double(aspect), width: 1, height: 1)
        let columns = grid.columns, rows = grid.rows
        let width = Double(columns), height = Double(rows) * aspect
        let scale = canvasLongSide / max(width, height)
        let even = { (value: Double) in CGFloat(max(2, Int(value / 2) * 2)) }
        let cellWidth = even(scale), cellHeight = even(aspect * scale)
        var cells: [String: CGRect] = [:]
        for (index, id) in deviceIDs.enumerated() {
            let column = index % columns, row = index / columns
            // A short last row is centered, as on the iPhone's screen.
            let inRow = min(columns, deviceIDs.count - row * columns)
            let indent = CGFloat(columns - inRow) * cellWidth / 2
            cells[id] = CGRect(x: indent + CGFloat(column) * cellWidth, y: CGFloat(rows - 1 - row) * cellHeight,
                               width: cellWidth, height: cellHeight)
        }
        return (CGRect(x: 0, y: 0, width: cellWidth * CGFloat(columns), height: cellHeight * CGFloat(rows)), cells)
    }

    func start() -> Bool {
        do {
            let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: Int(canvas.width),
                AVVideoHeightKey: Int(canvas.height),
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 10_000_000,
                    AVVideoExpectedSourceFrameRateKey: Int(Self.framesPerSecond),
                    AVVideoMaxKeyFrameIntervalKey: Int(Self.framesPerSecond) * 2,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ])
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(canvas.width),
                kCVPixelBufferHeightKey as String: Int(canvas.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ])
            guard writer.canAdd(input) else { return false }
            writer.add(input)
            if let audioConfiguration, let track = AACTrack(configuration: audioConfiguration), writer.canAdd(track.input) {
                writer.add(track.input)
                audio = track
            }
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.adaptor = adaptor
        } catch {
            return false
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1 / Self.framesPerSecond, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
        onNeedsKeyFrame?()
        return true
    }

    func append(_ packet: RemoteVideoPacket, from deviceID: String) {
        guard cells[deviceID] != nil else { return }
        let behind = lock.withLock { () -> Bool in
            guard backlog < Self.maximumBacklog else { return true }
            backlog += 1
            return false
        }
        if behind {
            queue.async { [self] in decoders[deviceID]?.requireKeyFrame() }
            onNeedsKeyFrame?()
            return
        }
        queue.async { [self] in
            lock.withLock { backlog -= 1 }
            guard !finished else { return }
            let decoder = decoders[deviceID] ?? PaneDecoder()
            decoders[deviceID] = decoder
            let needsKeyFrame = decoder.decode(packet) { image in
                self.latest[deviceID] = image
                self.changed = true
            }
            if needsKeyFrame { onNeedsKeyFrame?() }
        }
    }

    func append(audio packet: RemoteAudioPacket) {
        queue.async { [self] in
            guard !finished, !packet.config, let audio, let startedAt,
                  lastAudioTimestamp.map({ packet.timestamp > $0 }) ?? true else { return }
            // Sound and picture share the Mac's clock; place the first sound at the moment it arrives.
            let anchor = audioAnchor ?? (CMTime(seconds: (ContinuousClock.now - startedAt).compositeSeconds,
                                                preferredTimescale: 1_000_000), packet.timestamp)
            audioAnchor = anchor
            guard packet.timestamp >= anchor.timestamp else { return }
            let time = anchor.time + CMTime(value: CMTimeValue(packet.timestamp - anchor.timestamp), timescale: 1_000_000)
            if audio.append(packet.payload, at: time) { lastAudioTimestamp = packet.timestamp }
        }
    }

    private func tick() {
        guard !finished, let adaptor, !latest.isEmpty else { return }
        let now = ContinuousClock.now
        let startedAt = startedAt ?? now
        self.startedAt = startedAt
        // A still screen needs no new frames, but one a second keeps players seeking smoothly.
        guard changed || lastAppendAt.map({ now - $0 > .seconds(1) }) ?? true else { return }
        let time = CMTime(seconds: (now - startedAt).compositeSeconds, preferredTimescale: 600)
        guard lastFrameTime.map({ time > $0 }) ?? true, adaptor.assetWriterInput.isReadyForMoreMediaData,
              let pool = adaptor.pixelBufferPool else { return }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return }
        context.render(composite(), to: output, bounds: canvas, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        if adaptor.append(output, withPresentationTime: time) {
            lastFrameTime = time
            lastAppendAt = now
            changed = false
        }
    }

    private func composite() -> CIImage {
        var image = CIImage(color: .black).cropped(to: canvas)
        for id in deviceIDs {
            guard let buffer = latest[id], let cell = cells[id] else { continue }
            let picture = CIImage(cvPixelBuffer: buffer)
            let area = cell.insetBy(dx: 4, dy: 4)
            let extent = picture.extent
            guard extent.width > 0, extent.height > 0 else { continue }
            let scale = min(area.width / extent.width, area.height / extent.height)
            let placed = picture
                .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .transformed(by: CGAffineTransform(translationX: area.midX - extent.width * scale / 2,
                                                   y: area.midY - extent.height * scale / 2))
            image = placed.composited(over: image)
        }
        return image
    }

    func finish() async -> RecordingOutcome {
        let taken: (AVAssetWriter, CMTime)? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                finished = true
                timer?.cancel()
                timer = nil
                decoders.values.forEach { $0.invalidate() }
                decoders = [:]
                latest = [:]
                guard let writer, let startedAt, let lastFrameTime else {
                    writer?.cancelWriting()
                    continuation.resume(returning: nil)
                    return
                }
                adaptor?.assetWriterInput.markAsFinished()
                audio?.input.markAsFinished()
                // Hold the last picture until the user stopped.
                let elapsed = CMTime(seconds: (ContinuousClock.now - startedAt).compositeSeconds, preferredTimescale: 600)
                let end = CMTimeMaximum(elapsed, lastFrameTime + CMTime(value: 1, timescale: 30))
                continuation.resume(returning: (writer, end))
            }
        }
        guard let (writer, end) = taken else {
            try? FileManager.default.removeItem(at: file)
            return .empty
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: file)
            return .failed(writer.error?.localizedDescription ?? L("The recording could not be written"))
        }
        return .saved(file)
    }
}

/// Decodes one device's H.264 stream to pixel buffers, starting over at each new format.
private final class PaneDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var waitingForKeyFrame = true

    func requireKeyFrame() {
        waitingForKeyFrame = true
    }

    /// Decodes synchronously, handing the picture to `output`. Returns whether a key frame is needed.
    func decode(_ packet: RemoteVideoPacket, output: (CVPixelBuffer) -> Void) -> Bool {
        if !packet.parameterSets.isEmpty && packet.parameterSets != parameterSets {
            invalidate()
            guard let format = H264Samples.format(from: packet.parameterSets) else { return true }
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            var session: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                               imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                                               decompressionSessionOut: &session) == noErr, let session else { return true }
            self.session = session
            self.format = format
            parameterSets = packet.parameterSets
            waitingForKeyFrame = true
        }
        guard let session, let format else { return true }
        if waitingForKeyFrame {
            guard packet.key else { return false }
            waitingForKeyFrame = false
        }
        guard let sample = H264Samples.sample(packet.nalUnits, format: format, isKey: packet.key) else { return true }
        var picture: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { picture = image }
        }
        if status != noErr {
            waitingForKeyFrame = true
            if status == kVTInvalidSessionErr { invalidate() }
            return true
        }
        if let picture { output(picture) }
        return false
    }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        parameterSets = []
    }
}

private extension Duration {
    var compositeSeconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
