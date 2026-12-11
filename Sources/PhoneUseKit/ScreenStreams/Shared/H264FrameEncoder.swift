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
    private var session: VTCompressionSession?
    private var width = 0, height = 0
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private let maximumDimension: CGFloat

    public init(maximumDimension: Int = 4096) {
        self.maximumDimension = CGFloat(maximumDimension)
    }

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    /// Encodes `frame` turned by `rotation`, the turn that makes a native portrait frame upright.
    public func encode(_ frame: VideoFrameSource, rotation: DeviceOrientation = .portrait, forceKey: Bool = false) async throws -> EncodedH264Frame? {
        var image: CIImage
        var direct: CVPixelBuffer?
        switch frame {
        case .pixels(let pixels): image = CIImage(cvPixelBuffer: pixels); direct = pixels
        case .image(let cgImage): image = CIImage(cgImage: cgImage)
        }
        if rotation != .portrait {
            image = image.oriented(rotation.imageOrientation)
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            direct = nil
        }
        let scale = min(1, maximumDimension / max(image.extent.width, image.extent.height))
        let w = max(2, Int(image.extent.width * scale) / 2 * 2), h = max(2, Int(image.extent.height * scale) / 2 * 2)
        if session == nil || w != width || h != height { try setup(width: w, height: h) }
        guard let session else { return nil }
        let pixels: CVPixelBuffer
        if let direct, CVPixelBufferGetWidth(direct) == w, CVPixelBufferGetHeight(direct) == h { pixels = direct }
        else {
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
                duration: CMTime(value: 1, timescale: 60), frameProperties: forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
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
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 60,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1,
            kVTCompressionPropertyKey_AverageBitRate: min(60_000_000, max(12_000_000, width * height * 8)),
        ]
        let configured = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        guard configured == noErr else { VTCompressionSessionInvalidate(session); self.session = nil; throw DeviceHubError.serviceFailed("H.264 configuration failed: \(configured)") }
        var newPool: CVPixelBufferPool?
        let attributes: [CFString: Any] = [kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool) == kCVReturnSuccess else {
            VTCompressionSessionInvalidate(session); self.session = nil
            throw DeviceHubError.serviceFailed("Cannot create video buffer pool")
        }
        pool = newPool; self.width = width; self.height = height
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
