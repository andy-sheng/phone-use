import CoreImage
import CoreMedia
import Foundation
import VideoToolbox

/// A frame to encode: decoded pixels when the stream keeps them, otherwise an image copy.
public enum VideoFrameSource: @unchecked Sendable {
    case pixels(CVPixelBuffer)
    case image(CGImage)

    /// The stream's latest frame, without asking the device for a screenshot.
    @MainActor public static func latest(from stream: any ScreenStream) -> VideoFrameSource? {
        if let pixels = stream.copyPixelBuffer() { return .pixels(pixels) }
        return stream.copyFrame().map { .image($0) }
    }
}

/// One encoded H.264 access unit. Key frames carry their SPS/PPS.
public struct EncodedH264Frame: Sendable {
    /// SPS and PPS, present on key frames.
    public let parameterSets: [Data]
    /// NAL units with 4-byte big-endian length prefixes, as in a CMSampleBuffer.
    public let avcc: Data
    /// The WebCodecs codec string, such as `avc1.640033`.
    public let codec: String
    public let width: Int
    public let height: Int
    /// Presentation time in microseconds on the host's monotonic clock.
    public let timestamp: UInt64
    public let key: Bool

    /// Start-code framing with parameter sets first on key frames, as WebCodecs expects.
    public var annexB: Data {
        var data = Data(capacity: avcc.count + parameterSets.reduce(0) { $0 + $1.count + 4 })
        for set in parameterSets { data.append(contentsOf: [0, 0, 0, 1]); data.append(set) }
        var offset = avcc.startIndex
        while offset + 4 <= avcc.endIndex {
            let length = (0..<4).reduce(0) { ($0 << 8) | Int(avcc[offset + $1]) }
            offset += 4
            data.append(contentsOf: [0, 0, 0, 1]); data.append(avcc[offset..<offset + length]); offset += length
        }
        return data
    }

    public static func copy(_ sample: CMSampleBuffer) -> EncodedH264Frame? {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var parameter: UnsafePointer<UInt8>?, size = 0, count = 0, header: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0,
            parameterSetPointerOut: &parameter, parameterSetSizeOut: &size,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header) == noErr,
            let sps = parameter, size >= 4, header == 4 else { return nil }
        let codec = String(format: "avc1.%02X%02X%02X", sps[1], sps[2], sps[3])
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
        let key = attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
        var parameterSets: [Data] = []
        if key {
            for index in 0..<count {
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index,
                    parameterSetPointerOut: &parameter, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let parameter else { return nil }
                parameterSets.append(Data(bytes: parameter, count: size))
            }
        }
        var avcc = Data(count: CMBlockBufferGetDataLength(block))
        let status = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        guard status == noErr else { return nil }
        var offset = 0
        while offset + 4 <= avcc.count {
            let length = (0..<4).reduce(0) { ($0 << 8) | Int(avcc[offset + $1]) }
            offset += 4
            guard length > 0, length <= avcc.count - offset else { return nil }
            offset += length
        }
        guard offset == avcc.count, !avcc.isEmpty else { return nil }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        return .init(parameterSets: parameterSets, avcc: avcc, codec: codec, width: Int(dimensions.width), height: Int(dimensions.height),
                     timestamp: UInt64(max(0, CMTimeGetSeconds(time) * 1_000_000)), key: key)
    }
}

/// Serial hardware encoder; no B frames, no software fallback, one frame in flight.
public actor H264FrameEncoder {
    /// Bitrate, resolution and keyframe policy for a stream.
    public struct Configuration: Sendable {
        public let maximumDimension: Int
        public let expectedFrameRate: Int
        public let keyFrameIntervalSeconds: Int
        public let minBitRate: Int
        public let maxBitRate: Int
        public let bitsPerPixelPerSecond: Int
        public let prioritizeSpeed: Bool

        public init(maximumDimension: Int = 4096, expectedFrameRate: Int = 60, keyFrameIntervalSeconds: Int = 5,
                    minBitRate: Int = 4_000_000, maxBitRate: Int = 16_000_000, bitsPerPixelPerSecond: Int = 4,
                    prioritizeSpeed: Bool = true) {
            self.maximumDimension = maximumDimension
            self.expectedFrameRate = expectedFrameRate
            self.keyFrameIntervalSeconds = keyFrameIntervalSeconds
            self.minBitRate = minBitRate
            self.maxBitRate = maxBitRate
            self.bitsPerPixelPerSecond = bitsPerPixelPerSecond
            self.prioritizeSpeed = prioritizeSpeed
        }

        /// Balanced low-latency settings for iPhone remote sessions over USB or network.
        /// Several devices shown at once each fill a fraction of the iPhone and share its link, so
        /// the more there are, the smaller and less frequent each one's frames.
        public static func remote(overUSB: Bool, panes: Int) -> Configuration {
            guard panes > 1 else { return remote(overUSB: overUSB) }
            let share = overUSB ? 2 : 3
            let dimension = switch panes {
            case 2: 1280
            case 3...4: 1024
            case 5...9: 768
            default: 640
            }
            let minBitRate = panes <= 4 ? 1_000_000 : 500_000
            return Configuration(maximumDimension: dimension, expectedFrameRate: panes <= 4 ? 60 : 30,
                                 keyFrameIntervalSeconds: 6, minBitRate: minBitRate,
                                 maxBitRate: max(minBitRate, (overUSB ? 16_000_000 : 12_000_000) * share / (panes * 2)),
                                 bitsPerPixelPerSecond: 4, prioritizeSpeed: true)
        }

        /// A device the iPhone draws as a small floating window beside the one it controls: a
        /// third of a phone's height at most, at a modest rate, so a few of them cost the device
        /// in front little of the link.
        public static func remoteThumbnail(overUSB: Bool) -> Configuration {
            Configuration(maximumDimension: 720, expectedFrameRate: 30, keyFrameIntervalSeconds: 6,
                          minBitRate: 300_000, maxBitRate: overUSB ? 1_500_000 : 1_000_000,
                          bitsPerPixelPerSecond: 4, prioritizeSpeed: true)
        }

        public static func remote(overUSB: Bool) -> Configuration {
            if overUSB {
                Configuration(maximumDimension: 2048, expectedFrameRate: 60, keyFrameIntervalSeconds: 6,
                              minBitRate: 4_000_000, maxBitRate: 16_000_000, bitsPerPixelPerSecond: 5,
                              prioritizeSpeed: true)
            } else {
                Configuration(maximumDimension: 1920, expectedFrameRate: 60, keyFrameIntervalSeconds: 6,
                              minBitRate: 2_000_000, maxBitRate: 12_000_000, bitsPerPixelPerSecond: 4,
                              prioritizeSpeed: true)
            }
        }
    }

    private var session: VTCompressionSession?
    private var width = 0, height = 0
    private var baseBitRate = 0
    private var bitRateScale = 1.0
    private var appliedBitRate = 0
    private let context = CIContext(options: [.cacheIntermediates: false, .priorityRequestLow: false])
    private var pool: CVPixelBufferPool?
    private let configuration: Configuration
    private var maximumDimension: CGFloat { CGFloat(configuration.maximumDimension) }
    /// The least a slow link may scale the bit rate to; lower for many small devices shown at once.
    private var bitRateFloor: Int { min(1_500_000, configuration.minBitRate) }

    public init(maximumDimension: Int = 4096) {
        configuration = Configuration(maximumDimension: maximumDimension)
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    /// Dynamically scales the encoder's target bitrate (`0.2...1.0`) without restarting the session,
    /// keeping 60 fps fluid when link bandwidth tightens.
    public func setBitRateScale(_ scale: Double) {
        let clamped = min(1.0, max(0.2, scale))
        bitRateScale = clamped
        guard let session, baseBitRate > 0 else { return }
        let target = max(bitRateFloor, Int(Double(baseBitRate) * clamped))
        guard abs(target - appliedBitRate) >= max(300_000, appliedBitRate / 10) else { return }
        applyBitRate(target, to: session)
    }

    /// Encodes `frame` turned by `rotation`, the turn that makes a native portrait frame upright.
    public func encode(_ frame: VideoFrameSource, rotation: DeviceOrientation = .portrait, forceKey: Bool = false) async throws -> EncodedH264Frame? {
        let sourceWidth: CGFloat
        let sourceHeight: CGFloat
        var direct: CVPixelBuffer?
        switch frame {
        case .pixels(let pixels):
            let pw = CGFloat(CVPixelBufferGetWidth(pixels)), ph = CGFloat(CVPixelBufferGetHeight(pixels))
            if rotation.isLandscape {
                sourceWidth = ph; sourceHeight = pw
            } else {
                sourceWidth = pw; sourceHeight = ph
            }
            if rotation == .portrait { direct = pixels }
        case .image(let cgImage):
            let iw = CGFloat(cgImage.width), ih = CGFloat(cgImage.height)
            if rotation.isLandscape {
                sourceWidth = ih; sourceHeight = iw
            } else {
                sourceWidth = iw; sourceHeight = ih
            }
        }
        let scale = min(1, maximumDimension / max(sourceWidth, sourceHeight))
        let w = max(2, Int(sourceWidth * scale) / 2 * 2), h = max(2, Int(sourceHeight * scale) / 2 * 2)
        if session == nil || w != width || h != height { try setup(width: w, height: h) }
        guard let session else { return nil }
        let pixels: CVPixelBuffer
        if let direct {
            // VTCompressionSession scales and color-converts CVPixelBuffers in hardware when
            // upright, avoiding a Core Image Metal render pass and intermediate BGRA copy.
            pixels = direct
        } else {
            var image: CIImage
            switch frame {
            case .pixels(let buffer): image = CIImage(cvPixelBuffer: buffer)
            case .image(let cgImage): image = CIImage(cgImage: cgImage)
            }
            if rotation != .portrait {
                image = image.oriented(rotation.imageOrientation)
                image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            }
            var rendered: CVPixelBuffer?
            guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &rendered) == kCVReturnSuccess, let rendered else {
                throw DeviceHubError.serviceFailed("Cannot allocate video frame")
            }
            context.render(image.transformed(by: CGAffineTransform(scaleX: CGFloat(w) / image.extent.width,
                y: CGFloat(h) / image.extent.height)), to: rendered)
            pixels = rendered
        }
        let timestamp = CMTime(seconds: ProcessInfo.processInfo.systemUptime, preferredTimescale: 1_000_000)
        return try await withCheckedThrowingContinuation { continuation in
            let result = EncodingResult(continuation)
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: timestamp,
                duration: CMTime(value: 1, timescale: CMTimeScale(configuration.expectedFrameRate)),
                frameProperties: forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                infoFlagsOut: nil) { status, _, sample in
                    if status != noErr { result.finish(.failure(DeviceHubError.serviceFailed("H.264 encode failed: \(status)"))) }
                    else { result.finish(.success(sample.flatMap(EncodedH264Frame.copy))) }
                }
            if status != noErr { result.finish(.failure(DeviceHubError.serviceFailed("H.264 submission failed: \(status)"))) }
        }
    }

    private func setup(width: Int, height: Int) throws {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw DeviceHubError.serviceFailed("Hardware H.264 unavailable: \(status)") }
        let fps = max(1, configuration.expectedFrameRate)
        let keySeconds = max(1, configuration.keyFrameIntervalSeconds)
        baseBitRate = min(configuration.maxBitRate, max(configuration.minBitRate, width * height * configuration.bitsPerPixelPerSecond))
        let targetBitRate = max(bitRateFloor, Int(Double(baseBitRate) * bitRateScale))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * keySeconds,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keySeconds,
            kVTCompressionPropertyKey_AverageBitRate: targetBitRate,
        ]
        let configured = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        guard configured == noErr else { VTCompressionSessionInvalidate(session); self.session = nil; throw DeviceHubError.serviceFailed("H.264 configuration failed: \(configured)") }
        // Optional low-latency hints: ignore if an encoder version does not support them.
        if configuration.prioritizeSpeed {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }
        applyBitRate(targetBitRate, to: session)
        VTCompressionSessionPrepareToEncodeFrames(session)
        var newPool: CVPixelBufferPool?
        let attributes: [CFString: Any] = [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool) == kCVReturnSuccess else {
            VTCompressionSessionInvalidate(session); self.session = nil
            throw DeviceHubError.serviceFailed("Cannot create video buffer pool")
        }
        pool = newPool; self.width = width; self.height = height
    }

    private func applyBitRate(_ bitRate: Int, to session: VTCompressionSession) {
        appliedBitRate = bitRate
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        // Bound burst size (1.5× average over 1 s) so keyframes never choke USB or Wi-Fi links.
        let bytesPerSecond = max(250_000, Int(Double(bitRate) * 1.5 / 8.0))
        let limits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }
}

private final class EncodingResult: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<EncodedH264Frame?, Error>?
    init(_ continuation: CheckedContinuation<EncodedH264Frame?, Error>) { self.continuation = continuation }
    func finish(_ result: Result<EncodedH264Frame?, Error>) {
        lock.lock(); let pending = continuation; continuation = nil; lock.unlock()
        pending?.resume(with: result)
    }
}
