import CoreGraphics
import PhoneUseKit
import Foundation
import QuartzCore

@MainActor
public final class ScreenModel: ObservableObject {
    @Published private(set) var stream: (any ScreenStream)?
    @Published private(set) var lockState = DeviceLockStatus.State.unknown
    @Published private(set) var aspectRatio: CGFloat = 393.0 / 852.0
    @Published private(set) var framesPerSecond: Double?
    /// A stream that sends frames even for a still screen went quiet: the device's display is
    /// off, normally because it locked. The last frame no longer shows what is on the device.
    @Published private(set) var isScreenOff = false
    static let screenOffDelay: Duration = .seconds(2)
    private var lastFrame: ContinuousClock.Instant?
    private var frameWatch: Task<Void, Never>?
    @Published private(set) var status: String?
    @Published private(set) var display: DisplayInfo?
    @Published private(set) var isAndroid = false
    @Published private(set) var streamError: String?
    @Published private(set) var fallbackMessage: String?
    @Published private(set) var requestedDeviceID: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var connectionError: String?
    @Published private(set) var isReconnecting = false
    @Published private(set) var reconnectGeneration = 0
    /// A short confirmation or error shown over the screen, cleared after a few seconds.
    @Published private(set) var notice: String?
    /// Whether the preview stream or simulator recording backend can save video.
    @Published private(set) var canRecord = false
    @Published private(set) var isRecording = false
    @Published private(set) var canFold = false
    @Published private(set) var canRotate = false
    @Published private(set) var canResizeScreen = false
    /// Whether the phone's own display can be turned off while the preview keeps showing it.
    @Published private(set) var canTurnOffDisplay = false
    /// The phone's own display is off; the preview, video and input carry on.
    @Published private(set) var isDisplayPanelOff = false
    @Published private(set) var isChangingDisplayPanel = false
    /// The size chosen for the screen, or nil for the device's own.
    @Published private(set) var screenSize: DeviceScreenSize?
    /// The preview shows the foreground app's resizable scene rather than the device screen.
    @Published private(set) var showsResizableScene = false
    @Published private(set) var previewOrientation = DeviceOrientation.portrait
    @Published private(set) var isChangingGeometry = false
    @Published private(set) var posture: SimulatorPosture? {
        didSet {
            if posture != oldValue {
                panelMirror = posture == .partiallyOpen ? stream?.makePanelMirror() : nil
            }
        }
    }
    @Published private(set) var foldTransition: DuoFoldTransition?
    @Published private(set) var panelMirror: CALayer?
    /// A foldable simulator shows its inner panel, which uses a different bezel than the cover.
    @Published private(set) var showsInnerPanel = false
    /// Android punch holes and notches, normalized to the upright screen.
    @Published private(set) var screenCutouts: [CGRect] = []

    @Published private(set) var frameOrientation: DeviceOrientation?
    @Published private(set) var rotationTurns = 0

    /// The turn the preview applies to stream frames. Streams that already follow the
    /// interface orientation are shown as delivered.
    var streamRotation: DeviceOrientation {
        stream?.presentsInterfaceOrientation == true ? .portrait : previewOrientation
    }

    private var session: DeviceSession?
    /// This preview's hold on the device's shared screen feed.
    private var lease: ScreenFeedLease?
    private var settings: DeviceSettings?
    private var recording: (any ScreenRecordingSession)?
    private var noticeTask: Task<Void, Never>?
    private var currentDeviceID: String?
    private var lastPreviewGeometry: [String: (display: DisplayInfo, orientation: DeviceOrientation?,
                                               innerPanel: Bool, cutouts: [CGRect])] = [:]
    var previewPointWidth: Double? {
        (display ?? currentDeviceID.flatMap { lastPreviewGeometry[$0]?.display })?.previewPointWidth
    }
    private var requestedSimulatorStartID: String?
    private var manualTouch: (session: DeviceSession, point: CGPoint)?
    private var runGeneration = UUID()
    private var lockReadGeneration = 0
    private var lockDeviceID: String?
    private var lastPublishedLockRead = 0
    private let feeds: ScreenFeedCenter
    private let startSimulator: @MainActor (DeviceSummary) async throws -> Void
    private let replacementTimeout: Duration

    /// The preview joins the shared screen feeds, which remote clients also use. Passing a
    /// connection step builds separate feeds from it instead, for tests.
    convenience init(prepareSession: (@MainActor (DeviceSummary) async -> Void)? = nil,
                     openSession: (@MainActor (String) async throws -> DeviceSession)? = nil,
                     startSimulator: @escaping @MainActor (DeviceSummary) async throws -> Void = ScreenModel.bootSimulator,
                     connectionAttempts: Int = 5, retryDelay: Duration = .seconds(2)) {
        let feeds: ScreenFeedCenter
        if prepareSession == nil && openSession == nil && connectionAttempts == 5 && retryDelay == .seconds(2) {
            feeds = .shared
        } else {
            feeds = ScreenFeedCenter(prepare: prepareSession ?? { await prepareScreenSession(for: $0) },
                                     open: { device in
                                         if let openSession { return try await openSession(device.udid) }
                                         return try await DeviceHub.shared.session(for: device.udid)
                                     },
                                     connectionAttempts: max(connectionAttempts, 1), retryDelay: retryDelay)
        }
        self.init(feeds: feeds, startSimulator: startSimulator)
    }

    init(feeds: ScreenFeedCenter,
         startSimulator: @escaping @MainActor (DeviceSummary) async throws -> Void = ScreenModel.bootSimulator,
         replacementTimeout: Duration = .seconds(20)) {
        self.feeds = feeds
        self.startSimulator = startSimulator
        self.replacementTimeout = replacementTimeout
    }

    static func bootSimulator(_ device: DeviceSummary) async throws {
        await DeviceHub.shared.closeSession(for: device.id)
        if device.stoppedAVDName != nil { _ = try await AndroidEmulators.start(device) }
        else { try await SimulatorLifecycle.start(device) }
    }

    /// Discovery and selection alone never prepare USB capture or open a device session.
    func requestConnection(to device: DeviceSummary) {
        guard device.isReady || device.canStartSimulator else { return }
        if requestedDeviceID == device.id && (isConnecting || stream != nil) { return }
        requestedDeviceID = device.id
        requestedSimulatorStartID = device.canStartSimulator ? device.id : nil
        reconnectGeneration += 1
    }

    func selectionChanged(to deviceID: String?) {
        if requestedDeviceID != deviceID {
            requestedDeviceID = nil
            requestedSimulatorStartID = nil
        }
    }

    func cancelConnection() {
        requestedDeviceID = nil
        requestedSimulatorStartID = nil
        reconnectGeneration += 1
        // Leave now, so the feed stops preparing or opening before the view task is cancelled.
        releaseLease()
    }

    private func releaseLease() {
        lease?.release()
        lease = nil
    }

    func isShowingDevice(_ deviceID: String) -> Bool {
        currentDeviceID == deviceID
    }

    public func observedLockState(for deviceID: String) -> DeviceLockStatus.State {
        lockDeviceID == deviceID ? lockState : .unknown
    }

    /// Read through the preview's existing shared session; selecting a device alone never opens one.
    func uiTree(for deviceID: String) async throws -> UITree? {
        guard currentDeviceID == deviceID, let session, session.device.id == deviceID else { return nil }
        let tree = try await session.uiTree()
        guard currentDeviceID == deviceID, self.session === session else { return nil }
        return tree
    }

    /// Read through the same session, like `uiTree`.
    func clipboard(for deviceID: String) async throws -> DeviceClipboard? {
        guard currentDeviceID == deviceID, let session, session.device.id == deviceID else { return nil }
        let clipboard = try await session.clipboard()
        guard currentDeviceID == deviceID, self.session === session else { return nil }
        return clipboard
    }

    /// Replaces the device clipboard through the same session, or returns nil when it has ended.
    func setClipboard(_ clipboard: DeviceClipboard, for deviceID: String) async throws -> DeviceClipboard? {
        guard currentDeviceID == deviceID, let session, session.device.id == deviceID else { return nil }
        return try await session.setClipboard(clipboard)
    }

    private func isCurrentRequest(_ deviceID: String, generation: UUID) -> Bool {
        runGeneration == generation && requestedDeviceID == deviceID && !Task.isCancelled
    }

    /// Runs only an explicitly requested preview, for the lifetime of the surrounding view task.
    func run(device: DeviceSummary?) async {
        guard !Task.isCancelled else { return }
        let generation = UUID()
        runGeneration = generation
        let previous = lease
        lease = nil
        discardPendingKeystrokes()
        releaseManualTouch()
        finishRecording()
        settings = nil
        canRecord = false
        detachStream()
        session = nil
        if let currentDeviceID, let display {
            lastPreviewGeometry[currentDeviceID] = (display, frameOrientation, showsInnerPanel, screenCutouts)
        }
        let previousGeometry = device.flatMap { lastPreviewGeometry[$0.id] }
        display = nil
        canFold = false
        canRotate = false
        canResizeScreen = false
        canTurnOffDisplay = false
        isDisplayPanelOff = false
        isChangingDisplayPanel = false
        screenSize = nil
        showsResizableScene = false
        previewOrientation = .portrait
        frameOrientation = previousGeometry?.orientation
        showsInnerPanel = previousGeometry?.innerPanel ?? false
        screenCutouts = previousGeometry?.cutouts ?? []
        rotationTurns = 0
        posture = nil
        isChangingGeometry = false
        isAndroid = device?.isAndroid ?? false
        currentDeviceID = device?.id
        if let previous = previousGeometry?.display {
            aspectRatio = previous.pixelWidth / previous.pixelHeight
        } else {
            aspectRatio = DeviceFrameStyle(device).defaultScreenAspectRatio
        }
        isConnecting = false
        connectionError = nil
        status = nil
        streamError = nil
        fallbackMessage = nil
        noticeTask?.cancel()
        notice = nil
        // Rejoining the same device keeps the previous hold until the new one is taken, so a
        // running feed is not stopped, restored and prepared again in between.
        guard let device, device.isReady || device.canStartSimulator, requestedDeviceID == device.id,
              // Shutting down a live preview must not turn the simulator back on automatically.
              device.isReady || requestedSimulatorStartID == device.id else {
            previous?.release()
            return
        }
        if device.isReady { requestedSimulatorStartID = nil }
        isConnecting = true
        defer {
            if runGeneration == generation { isConnecting = false }
        }
        if device.canStartSimulator {
            previous?.release()
            status = L("Starting \(device.name)…")
            do {
                try await startSimulator(device)
            } catch {
                guard isCurrentRequest(device.id, generation: generation) else { return }
                connectionError = String(describing: error)
                status = nil
                return
            }
            if device.stoppedAVDName != nil {
                await waitForReplacement(of: device, generation: generation)
                return
            }
        }
        guard isCurrentRequest(device.id, generation: generation) else {
            previous?.release()
            return
        }
        status = L("Connecting to \(device.name)…")
        let lease = feeds.acquire(device)
        previous?.release()
        self.lease = lease
        lease.willChangeGeometry = { [weak self] in
            guard let self else { return }
            self.releaseManualTouch()
            await self.finishRecording()?.value
        }
        lease.observe { [weak self, weak lease] event in
            guard let self, let lease, self.lease === lease else { return }
            self.handle(event, from: lease.feed)
        }
        do {
            try await lease.connect()
        } catch {
            guard self.lease === lease else { return }
            if isCurrentRequest(device.id, generation: generation), !(error is CancellationError) {
                connectionError = String(describing: error)
                status = nil
            }
            releaseLease()
            return
        }
        guard isCurrentRequest(device.id, generation: generation), self.lease === lease else {
            if self.lease === lease { releaseLease() }
            return
        }
        adopt(lease.feed)
        status = nil
        isConnecting = false
        Task {
            let settings = await DeviceSettings.resolve(for: device)
            guard isCurrentRequest(device.id, generation: generation) else { return }
            self.settings = settings
            canRecord = self.stream?.canRecord == true || settings?.canRecord == true
        }

        // The feed keeps the stream going; this preview only follows its recording.
        while isCurrentRequest(device.id, generation: generation), self.lease === lease {
            do { try await Task.sleep(for: .seconds(1)) } catch { break }
            if let recording, !recording.isRunning { finishRecording() }
        }
        if runGeneration == generation {
            finishRecording()
            detachStream()
            if self.lease === lease { releaseLease() }
        }
    }

    /// A booted emulator is listed under another identifier. The device list then moves this request
    /// to that device's own preview, which ends this one.
    private func waitForReplacement(of device: DeviceSummary, generation: UUID) async {
        guard isCurrentRequest(device.id, generation: generation) else { return }
        status = L("Connecting to \(device.name)…")
        try? await Task.sleep(for: replacementTimeout)
        guard isCurrentRequest(device.id, generation: generation) else { return }
        connectionError = L("\(device.name) has started, but ADB does not list it yet. Try again.")
        status = nil
    }

    /// Takes over what the feed already shows, such as when another client started it.
    private func adopt(_ feed: ScreenFeed) {
        session = feed.session
        canFold = feed.canFold
        canRotate = feed.canRotate
        canResizeScreen = feed.canResizeScreen
        canTurnOffDisplay = feed.canTurnOffDisplay
        if isDisplayPanelOff != feed.isDisplayPanelOff { isDisplayPanelOff = feed.isDisplayPanelOff }
        if posture != feed.posture { posture = feed.posture }
        if let geometry = feed.geometry { apply(geometry) }
        if isChangingGeometry != feed.isChangingGeometry { isChangingGeometry = feed.isChangingGeometry }
        if let stream = feed.stream, self.stream !== stream { attach(stream) }
        if let error = feed.streamError, streamError != error { streamError = error }
    }

    private func handle(_ event: ScreenFeedEvent, from feed: ScreenFeed) {
        switch event {
        case .phase(let phase):
            switch phase {
            case .idle: break
            case .preparing, .opening(attempt: 1): showConnecting(L("Connecting to \(feed.device.name)…"))
            case .opening, .waiting: showConnecting(L("Waiting for \(feed.device.name)…"))
            case .waitingForUnlock: showConnecting(L("Unlock \(feed.device.name) to continue…"))
            case .startingStream:
                showConnecting(L("Starting screen…"))
                session = feed.session
                canFold = feed.canFold
                canRotate = feed.canRotate
                canResizeScreen = feed.canResizeScreen
                canTurnOffDisplay = feed.canTurnOffDisplay
            case .live:
                adopt(feed)
                status = nil
                isConnecting = false
                connectionError = nil
            case .failed(let message):
                finishRecording()
                detachStream()
                session = nil
                connectionError = message
                status = nil
                isConnecting = false
            }
        case .streamWillChange:
            finishRecording()
        case .streamChanged(let stream):
            attach(stream)
        case .frame(let fps):
            frameArrived()
            // Streams report every frame; publish only what the UI shows, so the window is not
            // re-rendered for each frame.
            let shown = fps.rounded()
            if framesPerSecond != shown { framesPerSecond = shown }
            if streamError != nil { streamError = nil }
        case .streamError(let message):
            guard streamError != message else { return }
            streamError = message
            framesPerSecond = nil
            show(message)
        case .geometry(let geometry):
            apply(geometry)
        case .geometryChanging(let changing):
            isChangingGeometry = changing
            if changing { releaseManualTouch() }
            else { foldTransition = nil }
        case .orientationTurned(let from, let to, let preferring):
            rotationTurns += from.quarterTurns(to: to, preferring: preferring)
        case .postureWillChange(let next):
            let previous = posture ?? (showsInnerPanel ? .openFlat : .closed)
            if canFold, previous != next, let stream {
                foldTransition = DuoFoldTransition(from: previous, to: next, image: stream.copyFrame())
            }
        case .posture(let next):
            posture = next
        case .touchError(let message):
            show(message)
        case .displayPanel(let off):
            isDisplayPanelOff = off
        case .ended:
            // The device's session is closing for everyone, for example before it is erased.
            finishRecording()
            detachStream()
            session = nil
            cancelConnection()
        }
    }

    /// The feed is (re)connecting, also after it was live, such as after an Android reset.
    private func showConnecting(_ message: String) {
        if stream != nil {
            finishRecording()
            detachStream()
        }
        isConnecting = true
        connectionError = nil
        status = message
    }

    func observeLockState(for device: DeviceSummary?) {
        lockDeviceID = device?.isReady == true ? device?.id : nil
        lockReadGeneration += 1
        lastPublishedLockRead = lockReadGeneration
        lockState = .unknown
    }

    func didUnlock(deviceID: String) {
        guard lockDeviceID == deviceID else { return }
        lockReadGeneration += 1
        lastPublishedLockRead = lockReadGeneration
        if lockState != .unlocked { lockState = .unlocked }
    }

    @discardableResult
    func refreshLockState(for device: DeviceSummary,
                          readState: (DeviceSummary) async -> DeviceScreenState = {
                              await DeviceHub.shared.screenState(for: $0)
                          }) async -> DeviceLockStatus.State {
        guard lockDeviceID == device.id, !Task.isCancelled else { return .unknown }
        lockReadGeneration += 1
        let read = lockReadGeneration
        let state = await readState(device)
        guard lockDeviceID == device.id, !Task.isCancelled else { return .unknown }
        // A toolbar action can start a newer read while the periodic read is in flight.
        guard read > lastPublishedLockRead else { return lockState }
        lastPublishedLockRead = read
        if lockState != state.lock { lockState = state.lock }
        if state.displayOn == false {
            displayTurnedOff()
            // Waking lights the panel again, so it is no longer kept off once the device sleeps.
            if isDisplayPanelOff { changeDisplayPanel(off: false, reportsErrors: false) }
        }
        return state.lock
    }

    /// Android says when its display is off, which its frames cannot: a still screen sends none
    /// either. The cover stays until the next frame, once the display is on again.
    private func displayTurnedOff() {
        guard stream != nil, !isScreenOff else { return }
        isScreenOff = true
        framesPerSecond = nil
        Diagnostics.record("preview.screen.off", ["lock": lockState.rawValue, "display": "off"])
    }

    private func attach(_ stream: any ScreenStream) {
        Diagnostics.record("preview.stream", ["kind": String(describing: stream.kind), "fallback": stream.statusMessage ?? ""])
        self.stream = stream
        if posture == .partiallyOpen { panelMirror = stream.makePanelMirror() }
        canRecord = stream.canRecord || settings?.canRecord == true
        framesPerSecond = nil
        streamError = nil
        fallbackMessage = stream.statusMessage
        stopWatchingFrames()
        if stream.sendsFramesContinuously {
            frameWatch = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    self?.checkFrames()
                }
            }
        }
        if stream.awaitsDisplayWake {
            // Connected to a sleeping display: its first frame, once it wakes, lifts the cover.
            isScreenOff = true
            Diagnostics.record("preview.screen.off", ["lock": lockState.rawValue, "start": "true"])
        }
    }

    /// Stops showing the stream; the feed owns it and stops it once no client is left.
    private func detachStream() {
        stream = nil
        foldTransition = nil
        panelMirror = nil
        framesPerSecond = nil
        stopWatchingFrames()
    }

    func frameArrived(at now: ContinuousClock.Instant = .now) {
        lastFrame = now
        guard isScreenOff else { return }
        isScreenOff = false
        Diagnostics.record("preview.screen.on")
    }

    /// Marks the screen off once frames have paused for `screenOffDelay`. Nothing is concluded
    /// before the first frame, while the stream may still be starting.
    func checkFrames(at now: ContinuousClock.Instant = .now) {
        guard let lastFrame, !isScreenOff, now - lastFrame >= Self.screenOffDelay else { return }
        isScreenOff = true
        // The last rate describes frames that stopped arriving.
        framesPerSecond = nil
        Diagnostics.record("preview.screen.off", ["lock": lockState.rawValue])
    }

    private func stopWatchingFrames() {
        frameWatch?.cancel()
        frameWatch = nil
        lastFrame = nil
        isScreenOff = false
    }

    /// A deliberate reset is required after Android changes display geometry. The view disables
    /// this action while automation owns this device, so an active gesture is never interrupted.
    func reconnect() async {
        guard isAndroid, let feed = lease?.feed, !isReconnecting else { return }
        let deviceID = feed.deviceID
        isReconnecting = true
        defer { isReconnecting = false }
        do {
            // Every client of the feed reconnects; the feed's events bring the new stream.
            try await feed.reset()
        } catch {
            guard currentDeviceID == deviceID else { return }
            show(String(describing: error))
        }
    }

    private func apply(_ geometry: ScreenFeedGeometry) {
        if frameOrientation != geometry.frameOrientation { frameOrientation = geometry.frameOrientation }
        if showsInnerPanel != geometry.showsInnerPanel { showsInnerPanel = geometry.showsInnerPanel }
        if screenCutouts != geometry.screenCutouts { screenCutouts = geometry.screenCutouts }
        if previewOrientation != geometry.previewOrientation { previewOrientation = geometry.previewOrientation }
        if screenSize != geometry.screenSize { screenSize = geometry.screenSize }
        if showsResizableScene != geometry.showsResizableScene { showsResizableScene = geometry.showsResizableScene }
        let next = geometry.display
        if display?.pixelWidth != next.pixelWidth || display?.pixelHeight != next.pixelHeight {
            display = next
            aspectRatio = next.pixelWidth / next.pixelHeight
        }
    }

    func endPreview() async {
        let saving = finishRecording()
        cancelConnection()
        await saving?.value
    }

    func setPosture(_ posture: SimulatorPosture) { requestGeometry(.posture(posture)) }

    func rotate(_ direction: DeviceRotationDirection) { requestGeometry(.rotation(direction)) }

    /// Nil restores the device's own size.
    func setScreenSize(_ size: DeviceScreenSize?) { requestGeometry(.screenSize(size)) }

    private func requestGeometry(_ change: SimulatorGeometryChange) {
        let generation = runGeneration
        Task {
            guard generation == runGeneration else { return }
            do { try await changeGeometry(change) }
            catch { if generation == runGeneration { show(String(describing: error)) } }
        }
    }

    /// Rotates, folds or resizes through the shared feed, which first ends this preview's touch and recording.
    func changeGeometry(_ change: SimulatorGeometryChange) async throws {
        guard let feed = lease?.feed, stream != nil, !isChangingGeometry else {
            throw DeviceHubError.deviceNotReady(L("Device screen is busy."))
        }
        try await feed.changeGeometry(change)
    }

    func sendKeystroke(_ key: DeviceKeystroke) {
        guard let session, requestedDeviceID == session.device.id, stream != nil,
              !isChangingGeometry, !isReconnecting, streamError == nil else { return }
        session.enqueueKeystroke(key)
    }

    func discardPendingKeystrokes() {
        session?.discardPendingKeystrokes()
    }

    func touch(_ phase: TouchPhase, at point: CGPoint) {
        guard !isChangingGeometry else { return }
        let point = previewOrientation.nativePoint(clamped(point))
        switch phase {
        case .began:
            releaseManualTouch()
            guard let session else { return }
            manualTouch = (session, point)
            session.touch(.began, x: point.x, y: point.y)
        case .moved:
            guard let held = manualTouch else { return }
            manualTouch = (held.session, point)
            held.session.touch(.moved, x: point.x, y: point.y)
        case .ended:
            guard let held = manualTouch else { return }
            manualTouch = nil
            held.session.touch(.ended, x: point.x, y: point.y)
        }
    }

    private func releaseManualTouch() {
        guard let held = manualTouch else { return }
        manualTouch = nil
        // Keep this release behind the manual gesture's queued events on its original session.
        held.session.touch(.ended, x: held.point.x, y: held.point.y)
    }

    private func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    func press(_ button: HardwareButton) {
        guard let session else { return }
        Task {
            do {
                try await session.press(button)
            } catch {
                show("\(error)")
            }
        }
    }

    /// Turns a sleeping display on without unlocking it.
    func wakeScreen() {
        guard let session else { return }
        Task {
            do {
                try await session.wakeScreen()
            } catch {
                show("\(error)")
            }
        }
    }

    /// Turns the phone's own display off, or back on, for every client of the device's feed. Android
    /// keeps running as if it were on, so the preview and its input carry on. It lights again when
    /// the device sleeps, the preview ends or the device disconnects.
    func setDisplayPanelOff(_ off: Bool) { changeDisplayPanel(off: off, reportsErrors: true) }

    private func changeDisplayPanel(off: Bool, reportsErrors: Bool) {
        guard let feed = lease?.feed, stream != nil, !isChangingDisplayPanel else { return }
        isChangingDisplayPanel = true
        let generation = runGeneration
        Task {
            defer { if generation == runGeneration { isChangingDisplayPanel = false } }
            do {
                try await feed.setDisplayPanelOff(off)
                if off, generation == runGeneration, feed.isDisplayPanelOff {
                    show(L("The phone's screen is off. Mirroring and control continue"))
                }
            } catch {
                if reportsErrors, generation == runGeneration { show(String(describing: error)) }
            }
        }
    }

    /// Saves a full-resolution PNG to the Desktop.
    func saveScreenshot() {
        guard let session else { return }
        let orientation = previewOrientation
        Task {
            do {
                let image = try await orientation.image(session.screenshot())
                guard let png = ImageEncoding.png(image) else { throw DeviceHubError.serviceFailed(L("PNG encoding failed")) }
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                let name = "\(session.device.name) \(formatter.string(from: Date())).png"
                let url = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
                try png.write(to: url)
                show(L("Saved \(name) to the Desktop"))
            } catch {
                show("\(error)")
            }
        }
    }

    /// Starts recording to the Desktop, or stops and saves the recording in progress.
    func toggleRecording() {
        if recording != nil {
            finishRecording()
            return
        }
        guard canRecord, let session else { return }
        let name = session.device.name
        let url = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("\(name) \(Self.timestamp()) \(UUID().uuidString.prefix(8)).mp4")
        do {
            if !session.device.isSimulator, let settings, settings.canRecord {
                recording = try settings.startRecording(to: url)
            } else if let stream, stream.canRecord {
                recording = try stream.startRecording(to: url)
            } else if let settings, settings.canRecord {
                recording = try settings.startRecording(to: url)
            } else { return }
            isRecording = true
        } catch {
            show("\(error)")
        }
    }

    /// Stops a recording in progress and saves it, also when the device goes away.
    @discardableResult
    private func finishRecording() -> Task<Void, Never>? {
        guard let recording else { return nil }
        self.recording = nil
        isRecording = false
        return Task {
            do {
                let url = try await recording.stop()
                show(L("Saved \(url.lastPathComponent) to the Desktop"))
            } catch {
                show("\(error)")
            }
        }
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: Date())
    }

    func launchApp(bundleID: String) {
        guard let session, !bundleID.isEmpty else { return }
        Task {
            do {
                try await session.launchApp(bundleID: bundleID)
                show(L("Launched \(bundleID)"))
            } catch {
                show("\(error)")
            }
        }
    }

    func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { notice = nil }
        }
    }
}
