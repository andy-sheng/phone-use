import CoreGraphics
import Foundation

/// Where a device's shared screen pipeline is.
public enum ScreenFeedPhase: Equatable, Sendable {
    case idle
    case preparing
    case opening(attempt: Int)
    /// A connection attempt failed and the next one follows after a delay.
    case waiting(attempt: Int)
    /// The last attempt found the device locked; attempts continue while someone unlocks it.
    case waitingForUnlock(attempt: Int)
    case startingStream
    case live
    case failed(String)
}

/// The screen as clients should present it.
public struct ScreenFeedGeometry: Equatable, Sendable {
    /// Pixel size in the current preview orientation (landscape poses swap width and height).
    public let display: DisplayInfo
    /// The foreground interface orientation; input stays in native portrait coordinates.
    public let previewOrientation: DeviceOrientation
    /// The pose the device bezel follows.
    public let frameOrientation: DeviceOrientation?
    public let showsInnerPanel: Bool
    /// Punch holes and notches, normalized to the upright screen.
    public let screenCutouts: [CGRect]
    /// The size chosen with `changeGeometry(.screenSize(_:))`, or nil for the device's own.
    public let screenSize: DeviceScreenSize?
    /// Whether the screen is the foreground app's resizable scene rather than the device screen.
    public let showsResizableScene: Bool
}

public enum ScreenFeedEvent {
    case phase(ScreenFeedPhase)
    /// The current stream is about to stop, for example to finish a recording made from it.
    case streamWillChange
    case streamChanged(any ScreenStream)
    case frame(framesPerSecond: Double)
    case streamError(String)
    case geometry(ScreenFeedGeometry)
    case geometryChanging(Bool)
    /// The pose turned; `preferring` resolves a half turn the way it was requested.
    case orientationTurned(from: DeviceOrientation, to: DeviceOrientation, preferring: DeviceRotationDirection)
    /// Capture the outgoing panel after recording ends and before the guest blanks it.
    case postureWillChange(SimulatorPosture)
    case posture(SimulatorPosture)
    case touchError(String)
    /// The device's own display was turned off or back on while the feed keeps showing it.
    case displayPanel(off: Bool)
    /// The feed was terminated for everyone, such as before the device is erased.
    case ended
}

/// The session members a feed uses; `DeviceSession` conforms, tests substitute fakes.
protocol ScreenFeedSession: AnyObject {
    var device: DeviceSummary { get }
    var display: DisplayInfo { get }
    var previewOrientation: DeviceOrientation { get }
    var frameOrientation: DeviceOrientation? { get }
    var screenCutouts: [CGRect] { get }
    var showsInnerPanel: Bool { get }
    var canRotate: Bool { get }
    var canFold: Bool { get }
    var canResizeScreen: Bool { get }
    var screenSize: DeviceScreenSize? { get }
    var showsResizableScene: Bool { get }
    var onTouchError: (@Sendable (String) -> Void)? { get set }
    func preparePreviewRotation() async
    func refreshPhysicalDisplay() async -> Bool
    func refreshPreviewOrientation() async -> Bool
    func rotate(_ direction: DeviceRotationDirection) async throws
    func setPosture(_ posture: SimulatorPosture) async throws
    func setScreenSize(_ size: DeviceScreenSize?) async throws
    var canTurnOffDisplay: Bool { get }
    func setDisplayPanelOff(_ off: Bool) async throws -> Bool
    func restorePreviewRotation() async throws
    @MainActor func makeFeedStream(captureFrames: Bool) async -> any ScreenStream
    @MainActor func makeFeedVideoStream(captureFrames: Bool) async -> (any ScreenStream)?
}

extension ScreenFeedSession {
    var canResizeScreen: Bool { false }
    var screenSize: DeviceScreenSize? { nil }
    var showsResizableScene: Bool { false }
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        throw DeviceHubError.capabilityUnavailable(L("screen resizing"))
    }
    var canTurnOffDisplay: Bool { false }
    func setDisplayPanelOff(_ off: Bool) async throws -> Bool {
        throw DeviceHubError.capabilityUnavailable(L("turning off the device display"))
    }
}

extension DeviceSession: ScreenFeedSession {
    @MainActor func makeFeedStream(captureFrames: Bool) async -> any ScreenStream {
        await makeScreenStream(for: self, captureFrames: captureFrames)
    }

    @MainActor func makeFeedVideoStream(captureFrames: Bool) async -> (any ScreenStream)? {
        await makeVideoScreenStream(for: self, captureFrames: captureFrames)
    }
}

struct ScreenFeedEnvironment {
    var prepare: @MainActor (DeviceSummary) async -> Void
    var open: @MainActor (DeviceSummary) async throws -> any ScreenFeedSession
    var reset: @MainActor (String) async throws -> Void
    var connectionAttempts = 5
    var retryDelay: Duration = .seconds(2)
    /// How often the maintenance loop checks orientation, display and video recovery.
    var maintenanceInterval: @MainActor (ScreenStreamKind) -> Duration = { $0 == .screenshots ? .seconds(5) : .seconds(1) }
    /// How long a screenshot fallback waits to try video again after `failures` tries failed in a
    /// row. Each Android try starts a scrcpy server on the device and may wait seconds for a
    /// frame, and each USB try may wait for macOS's capture service, which holds up maintenance.
    /// Those back off; other devices try at every maintenance check.
    var videoRetryDelay: @MainActor (DeviceSummary, _ failures: Int) -> Duration = { device, failures in
        device.isAndroid || device.isWired ? .seconds(min(60, 5 << min(max(failures - 1, 0), 4))) : .zero
    }

    static let live = ScreenFeedEnvironment(
        prepare: { await prepareScreenSession(for: $0) },
        open: { try await DeviceHub.shared.session(for: $0.udid) },
        reset: { try await DeviceHub.shared.resetSession(for: $0) })
}

/// One screen pipeline per device, shared by every client that shows it: the Mac preview,
/// remote clients and anything else. Android allows a single video stream per device and iOS
/// preparation closes the shared session, so clients never create streams themselves.
@MainActor
public final class ScreenFeedCenter {
    public static let shared = ScreenFeedCenter(environment: .live)

    let environment: ScreenFeedEnvironment
    private var feeds: [String: ScreenFeed] = [:]

    init(environment: ScreenFeedEnvironment) {
        self.environment = environment
    }

    /// Feeds kept apart from `shared`, with their own preparation and session opening, for tests.
    public convenience init(prepare: @escaping @MainActor (DeviceSummary) async -> Void,
                            open: @escaping @MainActor (DeviceSummary) async throws -> DeviceSession,
                            connectionAttempts: Int = 5, retryDelay: Duration = .seconds(2)) {
        var environment = ScreenFeedEnvironment.live
        environment.prepare = prepare
        environment.open = { try await open($0) }
        environment.connectionAttempts = connectionAttempts
        environment.retryDelay = retryDelay
        self.init(environment: environment)
    }

    /// Joins the device's feed. Call `connect()` on the lease to start or wait for the stream.
    public func acquire(_ device: DeviceSummary, options: ScreenFeedLease.Options = []) -> ScreenFeedLease {
        let feed: ScreenFeed
        if let existing = feeds[device.id] { feed = existing }
        else {
            feed = ScreenFeed(device: device, environment: environment)
            feeds[device.id] = feed
        }
        return feed.makeLease(device: device, options: options)
    }

    /// The device's feed while anyone holds it.
    public func feed(for deviceID: String) -> ScreenFeed? {
        guard let feed = feeds[deviceID], feed.isActive else { return nil }
        return feed
    }

    /// Prepares a device for a session unless a feed is using it; preparing an iOS device closes its session.
    public func prepareSessionIfIdle(for device: DeviceSummary) async {
        if feeds[device.id]?.isActive == true { return }
        await environment.prepare(device)
    }

    /// Ends the device's feed for every client and waits until it has stopped.
    public func terminate(deviceID: String) async {
        await feeds[deviceID]?.terminate()
    }

    /// Feeds that are running, for diagnostics.
    public var activeDeviceIDs: [String] { feeds.values.filter(\.isActive).map(\.deviceID).sorted() }
}

/// A client's hold on a feed. Releasing the last lease stops the stream and restores the
/// device's preview rotation.
@MainActor
public final class ScreenFeedLease {
    public struct Options: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// Turn on frame copies (`copyPixelBuffer`/`copyFrame`) for every stream the feed uses.
        public static let capturesFrames = Options(rawValue: 1)
    }

    public let feed: ScreenFeed
    public let options: Options
    let id = UUID()
    public internal(set) var isReleased = false
    var handler: (@MainActor (ScreenFeedEvent) -> Void)?
    /// Awaited before the feed rotates or folds the device, for example to finish a recording.
    public var willChangeGeometry: (@MainActor () async -> Void)?

    init(feed: ScreenFeed, options: Options) {
        self.feed = feed
        self.options = options
    }

    deinit {
        let feed = feed, id = id
        Task { @MainActor in feed.release(leaseID: id) }
    }

    public func observe(_ handler: @escaping @MainActor (ScreenFeedEvent) -> Void) {
        self.handler = handler
    }

    /// Starts the pipeline or waits for the running one. Throws its failure, or
    /// `CancellationError` once this lease is released or its task is cancelled.
    public func connect() async throws {
        try await feed.connect(self)
    }

    public func release() {
        isReleased = true
        feed.release(leaseID: id)
    }
}

@MainActor
public final class ScreenFeed {
    public let deviceID: String
    public private(set) var device: DeviceSummary
    public private(set) var phase: ScreenFeedPhase = .idle
    public private(set) var stream: (any ScreenStream)?
    public private(set) var geometry: ScreenFeedGeometry?
    public private(set) var isChangingGeometry = false
    public private(set) var streamError: String?
    public private(set) var posture: SimulatorPosture?
    public private(set) var canRotate = false
    public private(set) var canFold = false
    public private(set) var canResizeScreen = false
    public private(set) var canTurnOffDisplay = false
    /// The device's own display is off while the feed shows it. It comes back on when the last
    /// client leaves or the feed starts over.
    public private(set) var isDisplayPanelOff = false

    /// The open session while the feed is live.
    public var session: DeviceSession? { current as? DeviceSession }
    var current: (any ScreenFeedSession)?

    /// The turn that makes the stream's frames upright. Streams that already follow the
    /// interface orientation are delivered as they are.
    public var frameRotation: DeviceOrientation {
        stream?.presentsInterfaceOrientation == true ? .portrait : (geometry?.previewOrientation ?? .portrait)
    }

    private struct WeakLease { weak var lease: ScreenFeedLease? }

    private let environment: ScreenFeedEnvironment
    private var leases: [UUID: WeakLease] = [:]
    private var leaseOptions: [UUID: ScreenFeedLease.Options] = [:]
    private var waiters: [UUID: [CheckedContinuation<Void, Error>]] = [:]
    private var generation = 0
    private var geometryChangeCount = 0
    private var pipeline: Task<Void, Never>?
    private var teardown: Task<Void, Never>?

    init(device: DeviceSummary, environment: ScreenFeedEnvironment) {
        deviceID = device.id
        self.device = device
        self.environment = environment
    }

    var isActive: Bool { !leases.isEmpty }
    private var capturesFrames: Bool { leaseOptions.values.contains { $0.contains(.capturesFrames) } }
    private var liveLeases: [ScreenFeedLease] { leases.values.compactMap(\.lease).filter { !$0.isReleased } }

    // MARK: Leases

    func makeLease(device: DeviceSummary, options: ScreenFeedLease.Options) -> ScreenFeedLease {
        let lease = ScreenFeedLease(feed: self, options: options)
        let wasActive = isActive
        leases[lease.id] = WeakLease(lease: lease)
        leaseOptions[lease.id] = options
        // The first copy turns on frame decoding for streams that decode lazily.
        if options.contains(.capturesFrames), let stream { _ = stream.copyPixelBuffer() }
        if wasActive && device.connection != self.device.connection {
            // The same device on another link (USB / Wi-Fi) needs a fresh session and stream.
            self.device = device
            restart()
        } else {
            self.device = device
        }
        return lease
    }

    func connect(_ lease: ScreenFeedLease) async throws {
        guard !lease.isReleased, leases[lease.id] != nil else { throw CancellationError() }
        switch phase {
        case .live: return
        case .idle, .failed: startPipeline()
        default: break
        }
        let id = lease.id
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiters[id, default: []].append(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiters(id, with: .failure(CancellationError())) }
        }
    }

    func release(leaseID id: UUID) {
        guard leases.removeValue(forKey: id) != nil else { return }
        leaseOptions[id] = nil
        resumeWaiters(id, with: .failure(CancellationError()))
        if leases.isEmpty { shutDown() }
    }

    private func resumeWaiters(_ id: UUID, with result: Result<Void, Error>) {
        for waiter in waiters.removeValue(forKey: id) ?? [] { waiter.resume(with: result) }
    }

    private func resumeAllWaiters(with result: Result<Void, Error>) {
        for id in Array(waiters.keys) { resumeWaiters(id, with: result) }
    }

    private func emit(_ event: ScreenFeedEvent) {
        for lease in liveLeases { lease.handler?(event) }
    }

    private func setPhase(_ next: ScreenFeedPhase) {
        guard phase != next else { return }
        phase = next
        emit(.phase(next))
    }

    // MARK: Lifecycle

    /// Stops everything when the last client leaves and restores the preview rotation.
    private func shutDown() {
        generation += 1
        pipeline?.cancel()
        pipeline = nil
        stream?.stop()
        stream = nil
        endSession()
        phase = .idle
        geometry = nil
        isChangingGeometry = false
        streamError = nil
        posture = nil
        isDisplayPanelOff = false
        Diagnostics.record("feed.stop", ["device": Diagnostics.deviceID(device.udid)])
    }

    private func endSession(restoreRotation: Bool = true) {
        guard let session = current else { return }
        current = nil
        session.onTouchError = nil
        // Restoring lights the panel; a reset closes the worker, which lights it too.
        updateDisplayPanel(off: false)
        guard restoreRotation else { return }
        let previous = teardown
        teardown = Task {
            await previous?.value
            do { try await session.restorePreviewRotation() }
            catch { Diagnostics.record("preview.rotation.restore.failed", ["error": String(describing: error)]) }
        }
    }

    /// Starts over with a new session and stream for the current clients.
    private func restart() {
        generation += 1
        pipeline?.cancel()
        pipeline = nil
        if let stream {
            emit(.streamWillChange)
            stream.stop()
            self.stream = nil
        }
        endSession()
        phase = .idle
        startPipeline()
    }

    /// Ends the feed for every client, for example before the device's session is closed.
    func terminate() async {
        let clients = liveLeases
        for lease in clients { lease.handler?(.ended) }
        for lease in clients { lease.isReleased = true }
        resumeAllWaiters(with: .failure(CancellationError()))
        leases.removeAll()
        leaseOptions.removeAll()
        if phase != .idle || current != nil || stream != nil { shutDown() }
        await teardown?.value
    }

    /// Android's explicit reconnect: closes the session and its daemon worker, then starts over.
    public func reset() async throws {
        let clients = isActive
        generation += 1
        pipeline?.cancel()
        pipeline = nil
        if let stream {
            emit(.streamWillChange)
            stream.stop()
            self.stream = nil
        }
        endSession(restoreRotation: false)
        setPhase(.preparing)
        do {
            try await environment.reset(deviceID)
        } catch {
            setPhase(.failed(String(describing: error)))
            resumeAllWaiters(with: .failure(ScreenFeedError.failed(String(describing: error))))
            throw error
        }
        if clients && isActive { startPipeline() } else { phase = .idle }
    }

    private func startPipeline() {
        generation += 1
        let generation = generation
        pipeline = Task { [weak self] in await self?.runPipeline(generation) }
    }

    private func isCurrent(_ generation: Int) -> Bool { generation == self.generation && isActive }

    private func runPipeline(_ generation: Int) async {
        await teardown?.value
        guard isCurrent(generation) else { return }
        let device = self.device
        setPhase(.preparing)
        streamError = nil
        await environment.prepare(device)
        guard isCurrent(generation) else { return }
        var opened: (any ScreenFeedSession)?
        var lastError: String?
        var locked = false
        let attempts = max(environment.connectionAttempts, 1)
        for attempt in 1...attempts {
            guard isCurrent(generation) else { return }
            setPhase(locked ? .waitingForUnlock(attempt: attempt) : .opening(attempt: attempt))
            do {
                opened = try await environment.open(device)
                break
            } catch {
                guard isCurrent(generation) else { return }
                let code: String? = if case DeviceHubError.daemon(let code, _) = error { code } else { nil }
                Diagnostics.record("preview.connect.failed", ["device": Diagnostics.deviceID(device.udid), "attempt": String(attempt),
                                                              "code": code ?? "", "error": String(describing: error)])
                lastError = String(describing: error)
                // The device answered and refused the pairing; asking again gets the same answer.
                if code == "wirelessPairingRejected" { break }
                // A locked device opens once it is unlocked, so the next attempts can succeed.
                locked = code == "deviceLocked"
                if attempt < attempts {
                    setPhase(locked ? .waitingForUnlock(attempt: attempt) : .waiting(attempt: attempt))
                    do { try await Task.sleep(for: environment.retryDelay) }
                    catch { return }
                }
            }
        }
        guard isCurrent(generation) else { return }
        guard let session = opened else {
            let message = lastError ?? L("Unable to connect to \(device.name).")
            setPhase(.failed(message))
            resumeAllWaiters(with: .failure(ScreenFeedError.failed(message)))
            return
        }
        current = session
        session.onTouchError = { [weak self] message in
            Task { @MainActor in
                guard let self, self.current === session else { return }
                self.emit(.touchError(message))
            }
        }
        await session.preparePreviewRotation()
        guard isCurrent(generation) else { return }
        canRotate = session.canRotate
        canFold = session.canFold
        canResizeScreen = session.canResizeScreen
        canTurnOffDisplay = session.canTurnOffDisplay
        updateGeometry()
        setPhase(.startingStream)
        let stream = await session.makeFeedStream(captureFrames: capturesFrames)
        guard isCurrent(generation) else { stream.stop(); return }
        install(stream)
        setPhase(.live)
        Diagnostics.record("feed.live", ["device": Diagnostics.deviceID(device.udid), "kind": String(describing: stream.kind),
                                         "clients": String(leases.count)])
        resumeAllWaiters(with: .success(()))
        await maintain(generation, session: session)
    }

    private func install(_ stream: any ScreenStream) {
        self.stream = stream
        streamError = nil
        if capturesFrames { _ = stream.copyPixelBuffer() }
        stream.onFrame = { [weak self, weak stream] fps in
            guard let self, let stream, self.stream === stream else { return }
            if self.streamError != nil { self.streamError = nil }
            if !self.isChangingGeometry { self.updateGeometry() }
            self.emit(.frame(framesPerSecond: fps))
        }
        stream.onError = { [weak self, weak stream] message in
            guard let self, let stream, self.stream === stream, self.streamError != message else { return }
            Diagnostics.record("preview.stream.failed", ["error": message])
            self.streamError = message
            self.emit(.streamError(message))
        }
        emit(.streamChanged(stream))
    }

    private func replaceStream(with make: () async -> (any ScreenStream)?, generation: Int) async -> Bool {
        emit(.streamWillChange)
        stream?.stop()
        guard let replacement = await make() else { return false }
        guard isCurrent(generation) else { replacement.stop(); return false }
        install(replacement)
        return true
    }

    /// Follows orientation and display changes and upgrades screenshots to video when it appears.
    private func maintain(_ generation: Int, session: any ScreenFeedSession) async {
        var videoRetryFailures = 0
        var nextVideoRetry = ContinuousClock.now
        while isCurrent(generation), let stream = self.stream {
            do { try await Task.sleep(for: environment.maintenanceInterval(stream.kind)) } catch { return }
            guard isCurrent(generation) else { return }
            // Frame callbacks may publish the new pose first, so compare with the pose before the read.
            let previous = geometry?.frameOrientation, geometryChanges = geometryChangeCount
            let displayChanged = isChangingGeometry ? false : await session.refreshPhysicalDisplay()
            guard isCurrent(generation) else { return }
            if !isChangingGeometry, await session.refreshPreviewOrientation(),
               isCurrent(generation), !isChangingGeometry, !displayChanged, geometryChanges == geometryChangeCount,
               let previous, let next = session.frameOrientation, next != previous {
                // The foreground app turned on its own, for example when the device was turned.
                emit(.orientationTurned(from: previous, to: next, preferring: .right))
            }
            guard isCurrent(generation) else { return }
            if !isChangingGeometry { updateGeometry() }
            if displayChanged && stream.kind == .mirror {
                let captures = capturesFrames
                _ = await replaceStream(with: { await session.makeFeedStream(captureFrames: captures) }, generation: generation)
                continue
            }
            guard stream.recoveryPolicy == .retryVideo, isCurrent(generation),
                  ContinuousClock.now >= nextVideoRetry else { continue }
            guard let video = await session.makeFeedVideoStream(captureFrames: capturesFrames) else {
                videoRetryFailures += 1
                nextVideoRetry = .now + environment.videoRetryDelay(session.device, videoRetryFailures)
                continue
            }
            guard isCurrent(generation) else { video.stop(); return }
            emit(.streamWillChange)
            stream.stop()
            install(video)
        }
    }

    private func updateGeometry() {
        guard let session = current else { return }
        let orientation = session.previewOrientation
        let next = ScreenFeedGeometry(display: orientation.display(session.display), previewOrientation: orientation,
                                      frameOrientation: session.frameOrientation, showsInnerPanel: session.showsInnerPanel,
                                      screenCutouts: session.screenCutouts, screenSize: session.screenSize,
                                      showsResizableScene: session.showsResizableScene)
        guard next != geometry else { return }
        geometry = next
        emit(.geometry(next))
    }

    // MARK: Display power

    /// Turns the device's own display off, or back on, for every client while the stream and
    /// input carry on. Lighting it while the device sleeps leaves it to light when it wakes.
    public func setDisplayPanelOff(_ off: Bool) async throws {
        guard let session = current, phase == .live else {
            throw DeviceHubError.deviceNotReady(L("Device screen is busy."))
        }
        let generation = self.generation
        let isOff = try await session.setDisplayPanelOff(off)
        guard generation == self.generation, current === session else { return }
        updateDisplayPanel(off: isOff)
    }

    private func updateDisplayPanel(off: Bool) {
        guard isDisplayPanelOff != off else { return }
        isDisplayPanelOff = off
        emit(.displayPanel(off: off))
    }

    // MARK: Geometry

    /// Rotates, folds or resizes the device for every client. Only one change runs at a time.
    public func changeGeometry(_ change: SimulatorGeometryChange) async throws {
        guard let session = current, phase == .live, !isChangingGeometry else {
            throw DeviceHubError.deviceNotReady(L("Device screen is busy."))
        }
        let generation = self.generation
        isChangingGeometry = true
        geometryChangeCount += 1
        emit(.geometryChanging(true))
        defer {
            if generation == self.generation {
                isChangingGeometry = false
                emit(.geometryChanging(false))
            }
        }
        for lease in liveLeases { await lease.willChangeGeometry?() }
        guard isCurrent(generation) else { throw DeviceHubError.connectionClosed }
        switch change {
        case .posture(let next):
            emit(.postureWillChange(next))
            try await session.setPosture(next)
            if isCurrent(generation) {
                posture = next
                emit(.posture(next))
            }
        case .rotation(let direction):
            let previous = geometry?.frameOrientation
            try await session.rotate(direction)
            if session.device.isAndroid {
                guard isCurrent(generation) else {
                    try await session.restorePreviewRotation()
                    throw DeviceHubError.connectionClosed
                }
                // Android delivers a new video size after rotating, which needs a new stream.
                let captures = capturesFrames
                let replaced = await replaceStream(with: { await session.makeFeedStream(captureFrames: captures) }, generation: generation)
                guard replaced, isCurrent(generation) else { throw DeviceHubError.connectionClosed }
            }
            if isCurrent(generation), let previous, let next = session.frameOrientation, next != previous {
                // Keep a continuous angle across the landscape-left / portrait boundary.
                emit(.orientationTurned(from: previous, to: next, preferring: direction))
            }
        case .screenSize(let size):
            try await session.setScreenSize(size)
            if session.device.isAndroid {
                guard isCurrent(generation) else {
                    try await session.restorePreviewRotation()
                    throw DeviceHubError.connectionClosed
                }
                // Like a turn, a new display size needs a new Android video stream.
                let captures = capturesFrames
                let replaced = await replaceStream(with: { await session.makeFeedStream(captureFrames: captures) }, generation: generation)
                guard replaced, isCurrent(generation) else { throw DeviceHubError.connectionClosed }
            }
        }
        if isCurrent(generation) { updateGeometry() }
    }
}

public enum ScreenFeedError: Error, CustomStringConvertible, Equatable {
    case failed(String)

    public var description: String {
        switch self { case .failed(let message): message }
    }
}
