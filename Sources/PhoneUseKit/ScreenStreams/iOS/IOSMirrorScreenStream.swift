import AVFoundation
import Foundation
import QuartzCore

/// Renders the daemon's `/stream.bin`: frames of `[u32 BE length][kind][HEVC NAL units, each
/// prefixed by a u32 BE length]`, where kind 0 is a keyframe, 1 a delta and 2 a keyframe that
/// follows dropped data and needs a decoder reset. Higher kinds carry JSON for the library's own
/// web viewer (decoder configuration, rotation, whether the device still answers) and are skipped.
@MainActor
final class MirrorScreenStream: ScreenStream {
    let kind = ScreenStreamKind.mirror
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    var layer: CALayer { displayLayer }

    private let session: DeviceSession
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var readTask: Task<Void, Never>?
    private var chunkStream: MirrorChunkStream?
    private var streamURL: URL?
    private let recordingSink = ScreenRecordingSink()
    var canRecord: Bool { true }
    func copyFrame() -> CGImage? { recordingSink.frameCapture.copyFrame() }
    func copyPixelBuffer() -> CVPixelBuffer? { recordingSink.frameCapture.copyPixelBuffer() }
    func copyLatestFrame() -> (pixels: CVPixelBuffer, uptime: TimeInterval)? {
        recordingSink.frameCapture.copyLatestFrame()
    }
    nonisolated func copyLatestFrameSource() -> VideoFrameSource? {
        recordingSink.frameCapture.copyPixelBuffer().map { .pixels($0) }
    }
    nonisolated func addNewFrameObserver(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        recordingSink.frameCapture.addObserver(handler)
    }
    nonisolated func removeNewFrameObserver(_ token: UUID) {
        recordingSink.frameCapture.removeObserver(token)
    }

    /// Asks the daemon for a fresh keyframe (an RTCP PLI; the server rate-limits it). A static
    /// screen otherwise sends no frames until something on it changes.
    func requestKeyFrame() async {
        guard let streamURL, var components = URLComponents(url: streamURL, resolvingAgainstBaseURL: false) else { return }
        components.path = "/pli"
        components.query = nil
        guard let url = components.url else { return }
        var request = URLRequest(url: url, timeoutInterval: 1)
        request.httpMethod = "POST"
        _ = try? await URLSession.shared.data(for: request)
    }

    func startRecording(to destination: URL) throws -> any ScreenRecordingSession {
        try recordingSink.start(to: destination)
    }

    init(session: DeviceSession) {
        self.session = session
        displayLayer.videoGravity = .resize
    }

    func start() async throws {
        let url = try await session.mirrorURL()
        streamURL = url
        let chunkStream = MirrorChunkStream()
        let response = try await chunkStream.start(url: url)
        guard response.statusCode == 200 else {
            chunkStream.cancel()
            throw DeviceHubError.serviceFailed(L("The mirror stream is not available"))
        }
        self.chunkStream = chunkStream
        let renderer = displayLayer.sampleBufferRenderer
        let owner = WeakBox(self)
        let recordingSink = recordingSink
        readTask = Task.detached(priority: .high) {
            var decoder = HEVCSampleBuilder()
            var meter = FrameMeter()
            var reader = ChunkedByteReader(chunkStream.chunks)
            do {
                while !Task.isCancelled {
                    let header = try await reader.read(4)
                    let length = header.reduce(0) { $0 << 8 | Int($1) }
                    guard length > 0 else { continue }
                    let frame = try await reader.read(length)
                    let frameKind = frame[frame.startIndex]
                    guard frameKind <= 2 else { continue }
                    if frameKind == 2 {
                        recordingSink.reset()
                        renderer.flush()
                        recordingSink.fail(L("The video stream dropped frames. Start a new recording."))
                    }
                    guard let decoded = decoder.sample(fromAccessUnit: frame.dropFirst(), isKey: frameKind != 1) else { continue }
                    if decoded.formatChanged {
                        recordingSink.reset()
                        renderer.flush()
                    }
                    if renderer.status == .failed { renderer.flush() }
                    renderer.enqueue(decoded.sample)
                    recordingSink.append(decoded.sample)
                    if let fps = meter.tick() {
                        await MainActor.run { owner.value?.onFrame?(fps) }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    recordingSink.fail(L("The video stream ended: \(String(describing: error))"))
                    await MainActor.run { owner.value?.onError?(L("The video stream ended: \(String(describing: error))")) }
                }
                FileHandle.standardError.write(Data("mirror stream ended: \(error)\n".utf8))
            }
            chunkStream.cancel()
        }
    }

    func stop() {
        recordingSink.reset()
        chunkStream?.cancel()
        chunkStream = nil
        readTask?.cancel()
        readTask = nil
    }
}

/// Streams HTTP response chunks from `/stream.bin` in large blocks instead of reading
/// `URLSession.AsyncBytes` one byte at a time.
private final class MirrorChunkStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private let streamContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private var session: URLSession?
    private var task: URLSessionDataTask?
    let chunks: AsyncThrowingStream<Data, Error>

    override init() {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation!
        chunks = AsyncThrowingStream { continuation = $0 }
        streamContinuation = continuation
        super.init()
    }

    func start(url: URL) async throws -> HTTPURLResponse {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: url)
        lock.withLock {
            self.session = session
            self.task = task
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock { responseContinuation = continuation }
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        let (task, session, pending) = lock.withLock {
            let t = self.task; self.task = nil
            let s = self.session; self.session = nil
            let r = self.responseContinuation; self.responseContinuation = nil
            return (t, s, r)
        }
        task?.cancel()
        session?.invalidateAndCancel()
        pending?.resume(throwing: CancellationError())
        streamContinuation.finish()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let pending = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            defer { responseContinuation = nil }
            return responseContinuation
        }
        if let http = response as? HTTPURLResponse {
            completionHandler(.allow)
            pending?.resume(returning: http)
        } else {
            completionHandler(.cancel)
            let error = DeviceHubError.serviceFailed(L("The mirror stream is not available"))
            pending?.resume(throwing: error)
            streamContinuation.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty { streamContinuation.yield(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let pending = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            self.task = nil
            self.session = nil
            defer { responseContinuation = nil }
            return responseContinuation
        }
        if let error {
            pending?.resume(throwing: error)
            streamContinuation.finish(throwing: error)
        } else {
            pending?.resume(throwing: DeviceHubError.connectionClosed)
            streamContinuation.finish()
        }
        session.finishTasksAndInvalidate()
    }
}

private struct ChunkedByteReader {
    private var iterator: AsyncThrowingStream<Data, Error>.AsyncIterator
    private var buffer = Data()
    private var offset = 0

    init(_ stream: AsyncThrowingStream<Data, Error>) {
        iterator = stream.makeAsyncIterator()
    }

    mutating func read(_ count: Int) async throws -> Data {
        while buffer.count - offset < count {
            if offset > 0 {
                if offset == buffer.count {
                    buffer.removeAll(keepingCapacity: buffer.count <= 256 << 10)
                    offset = 0
                } else if offset >= 65536 {
                    buffer.removeSubrange(..<offset)
                    offset = 0
                }
            }
            guard let chunk = try await iterator.next() else { throw DeviceHubError.connectionClosed }
            buffer.append(chunk)
        }
        let start = buffer.startIndex + offset
        offset += count
        let slice = Data(buffer[start ..< start + count])
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.count <= 256 << 10)
            offset = 0
        }
        return slice
    }
}

/// Turns length-prefixed HEVC access units into sample buffers, tracking the parameter sets.
struct HEVCSampleBuilder {
    private var format: CMVideoFormatDescription?
    private var dimensions: CMVideoDimensions?

    mutating func sample(fromAccessUnit unit: Data, isKey: Bool) -> (sample: CMSampleBuffer, formatChanged: Bool)? {
        var parameterSets: [UInt8: Data] = [:]
        var payload = Data()
        var index = unit.startIndex
        while index + 4 <= unit.endIndex {
            let length = unit[index ..< index + 4].reduce(0) { $0 << 8 | Int($1) }
            index += 4
            guard length > 0, index + length <= unit.endIndex else { break }
            let nal = unit[index ..< index + length]
            index += length
            let type = (nal[nal.startIndex] >> 1) & 0x3F
            if (32...34).contains(type) {
                parameterSets[type] = Data(nal)
            } else {
                payload.appendBE(UInt32(length))
                payload.append(nal)
            }
        }
        var formatChanged = false
        if let vps = parameterSets[32], let sps = parameterSets[33], let pps = parameterSets[34],
           let next = Self.formatDescription(vps: vps, sps: sps, pps: pps) {
            let nextDimensions = CMVideoFormatDescriptionGetDimensions(next)
            if let dimensions, dimensions.width != nextDimensions.width || dimensions.height != nextDimensions.height {
                formatChanged = true
            }
            format = next
            dimensions = nextDimensions
        }
        guard let format, !payload.isEmpty,
              let buffer = VideoSampleBuffer.make(payload, format: format, isKey: isKey) else { return nil }
        return (buffer, formatChanged)
    }

    private static func formatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        let sets = [vps, sps, pps]
        var description: CMVideoFormatDescription?
        let status = sets[0].withUnsafeBytes { v in
            sets[1].withUnsafeBytes { s in
                sets[2].withUnsafeBytes { p in
                    let pointers = [v, s, p].map { $0.bindMemory(to: UInt8.self).baseAddress! }
                    let sizes = sets.map(\.count)
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: pointers,
                        parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
                        formatDescriptionOut: &description)
                }
            }
        }
        return status == noErr ? description : nil
    }

}
