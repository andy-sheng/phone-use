import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore

/// A second crop of the same live pixels for the two independently projected halves of a Duo.
/// The stream retains no extra layer once the folded view is gone.
extension ScreenStream {
    package func makePanelMirror() -> CALayer? {
        if let video = self as? SimulatorScreenStream {
            let mirror = SimulatorPreviewLayer()
            mirror.orientation = video.preview.orientation
            mirror.surfaceLayer.contents = video.preview.surfaceLayer.contents
            video.mirror = mirror
            return mirror
        }
        if let screenshots = self as? ScreenshotScreenStream {
            let mirror = CALayer()
            mirror.contents = screenshots.layer.contents
            screenshots.mirror = mirror
            return mirror
        }
        return nil
    }
}

/// Shows the simulator's framebuffer IOSurface directly; each damage report refreshes the layer.
@MainActor
final class SimulatorScreenStream: ScreenStream {
    typealias Snapshot = @Sendable () async throws -> CGImage

    let kind = ScreenStreamKind.simulator
    fileprivate let preview = SimulatorPreviewLayer()
    fileprivate weak var mirror: SimulatorPreviewLayer?
    var layer: CALayer { preview }
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?

    private let display: SimulatorDisplay
    private let snapshot: Snapshot
    private let record: ((URL) throws -> ScreenRecording)?
    var canRecord: Bool { record != nil }
    private let frameLock = NSLock()
    private nonisolated(unsafe) var initialImage: CGImage?
    private nonisolated(unsafe) var damage = 0
    private nonisolated(unsafe) var cachedFrame: (image: CGImage, damage: Int)?
    private nonisolated(unsafe) var cachedPixels: (pixels: CVPixelBuffer, damage: Int)?
    private nonisolated(unsafe) var frameObservers: [UUID: @Sendable () -> Void] = [:]

    /// The framebuffer as an image. Copying the surface is costly, so the copy is reused until the
    /// simulator reports a change; the same object also tells callers that nothing changed.
    func copyFrame() -> CGImage? {
        let (cached, currentDamage, fallback) = frameLock.withLock { (cachedFrame, damage, initialImage) }
        if let cached, cached.damage == currentDamage { return cached.image }
        guard let image = display.liveImage() else { return fallback }
        frameLock.withLock { cachedFrame = (image, currentDamage) }
        return image
    }

    /// Zero-copy GPU pixel buffer backed by the simulator's IOSurface; reused until the next
    /// damage report so unchanged screens encode nothing.
    func copyPixelBuffer() -> CVPixelBuffer? {
        latestPixelBuffer()
    }

    nonisolated func copyLatestFrameSource() -> VideoFrameSource? {
        if let pixels = latestPixelBuffer() { return .pixels(pixels) }
        return frameLock.withLock { initialImage }.map { .image($0) }
    }

    nonisolated func addNewFrameObserver(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let token = UUID()
        frameLock.withLock { frameObservers[token] = handler }
        return token
    }

    nonisolated func removeNewFrameObserver(_ token: UUID) {
        frameLock.withLock { _ = frameObservers.removeValue(forKey: token) }
    }

    private nonisolated func latestPixelBuffer() -> CVPixelBuffer? {
        let (cached, currentDamage) = frameLock.withLock { (cachedPixels, damage) }
        if let cached, cached.damage == currentDamage { return cached.pixels }
        guard let pixels = display.livePixelBuffer() else { return nil }
        frameLock.withLock { cachedPixels = (pixels, currentDamage) }
        return pixels
    }

    func startRecording(to destination: URL) throws -> any ScreenRecordingSession {
        guard let record else { throw DeviceHubError.capabilityUnavailable(L("Simulator recording")) }
        return try record(destination)
    }
    private var observer: UUID?
    private var snapshotTask: Task<Void, Never>?
    private let gate = FrameGate()
    private var lastFrame: Date?
    private var fps = 0.0

    init(display: SimulatorDisplay, record: ((URL) throws -> ScreenRecording)? = nil, snapshot: @escaping Snapshot) {
        self.display = display
        self.snapshot = snapshot
        self.record = record
    }

    func start() async throws {
        stop()
        guard let surface = display.currentSurface else {
            throw DeviceHubError.serviceFailed(L("The simulator has no framebuffer"))
        }
        let gate = gate
        observer = display.addObserver { [weak self] in
            // Coalesce bursts of damage into one main-actor refresh.
            guard gate.claim() else { return }
            Task { @MainActor in self?.refresh() }
        }
        if display.isLive {
            show(surface)
        } else {
            // Until the simulator redraws, its surface may still show an earlier screen.
            let snapshot = snapshot
            snapshotTask = Task { [weak self] in
                guard let image = try? await snapshot(), let self, !Task.isCancelled, !self.display.isLive else { return }
                self.setContents(image)
            }
        }
    }

    func stop() {
        frameLock.withLock {
            initialImage = nil
            cachedFrame = nil
            cachedPixels = nil
        }
        if let observer { display.removeObserver(observer) }
        observer = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        lastFrame = nil
        fps = 0
    }

    private func refresh() {
        gate.reset()
        guard observer != nil, let surface = display.currentSurface else { return }
        let handlers = frameLock.withLock { () -> [@Sendable () -> Void] in
            damage &+= 1
            return Array(frameObservers.values)
        }
        snapshotTask?.cancel()
        show(surface)
        for handler in handlers { handler() }
        let now = Date()
        if let lastFrame {
            let current = 1 / max(now.timeIntervalSince(lastFrame), 0.001)
            fps = fps == 0 ? current : fps * 0.8 + current * 0.2
            onFrame?(fps)
        }
        lastFrame = now
    }

    private func show(_ surface: IOSurface) {
        var contents: AnyObject = surface
        if display.visibleRegion(of: surface) != nil {
            // A resizable scene fills only a corner of its surface. Show the cropped copy that
            // encoders share instead; it stays on the GPU.
            guard let pixels = latestPixelBuffer(), let cropped = CVPixelBufferGetIOSurface(pixels) else { return }
            contents = cropped.takeUnretainedValue()
        }
        frameLock.withLock { initialImage = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let orientation = display.framebufferOrientation
        preview.orientation = orientation
        refresh(preview.surfaceLayer, with: contents)
        if let mirror {
            mirror.orientation = orientation
            refresh(mirror.surfaceLayer, with: contents)
        }
        CATransaction.commit()
    }

    private func refresh(_ content: CALayer, with surface: AnyObject) {
        if (content.contents as AnyObject?) !== surface {
            content.contents = surface
        } else if content.responds(to: Self.contentsChanged) {
            // The surface is reused for every frame; tell Core Animation its pixels changed.
            content.perform(Self.contentsChanged)
        } else {
            content.contents = nil
            content.contents = surface
        }
    }

    private func setContents(_ image: CGImage) {
        let handlers = frameLock.withLock { () -> [@Sendable () -> Void] in
            initialImage = image
            return Array(frameObservers.values)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Session screenshots already include the orientation correction.
        preview.orientation = .portrait
        preview.surfaceLayer.contents = image
        mirror?.orientation = .portrait
        mirror?.surfaceLayer.contents = image
        CATransaction.commit()
        for handler in handlers { handler() }
    }

    private static let contentsChanged = NSSelectorFromString("setContentsChanged")
}

/// Rotates the IOSurface using Core Animation, without copying pixels each frame.
final class SimulatorPreviewLayer: CALayer {
    let surfaceLayer = CALayer()
    var orientation = DeviceOrientation.portrait {
        didSet { if orientation != oldValue { setNeedsLayout() } }
    }

    override init() {
        super.init()
        surfaceLayer.contentsGravity = .resize
        addSublayer(surfaceLayer)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSublayers() {
        super.layoutSublayers()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceLayer.bounds = CGRect(origin: .zero, size: orientation.isLandscape
            ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
        surfaceLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Hosting in a flipped AppKit view reverses the layer tree's Y axis.
        let angle = contentsAreFlipped() ? orientation.radians : -orientation.radians
        surfaceLayer.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        CATransaction.commit()
    }
}

/// At most one refresh waits for the main actor; damage reports arrive on CoreSimulator's queues.
private final class FrameGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false

    func claim() -> Bool {
        lock.withLock {
            defer { pending = true }
            return !pending
        }
    }

    func reset() {
        lock.withLock { pending = false }
    }
}

@MainActor
enum SimulatorScreenStreamProvider {
    static func makeStream(_ session: DeviceSession) async -> any ScreenStream {
        if let video = await makeVideo(session) { return video }
        let message = L("Simulator display unavailable. Using screenshot preview.")
        let fallback = ScreenshotScreenStream(session: session, recoveryPolicy: .retryVideo,
                                              statusMessage: message, stopOnError: false)
        if !Task.isCancelled { try? await fallback.start() }
        return fallback
    }

    static func makeVideo(_ session: DeviceSession) async -> (any ScreenStream)? {
        guard let display = session.simulatorDisplay else { return nil }
        let stream = SimulatorScreenStream(display: display, record: { destination in
            try SimctlSettings(identifier: session.device.deviceIdentifier, displayIdentifier: display.identifier)
                .startRecording(to: destination)
        }) { try await session.screenshot() }
        do {
            try await stream.start()
            return stream
        } catch {
            stream.stop()
            FileHandle.standardError.write(Data("Simulator display unavailable: \(error)\n".utf8))
            return nil
        }
    }
}
