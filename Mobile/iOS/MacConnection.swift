import Foundation
import Photos
import PhoneUseRemote
import UIKit

#if DEBUG
/// Live streaming telemetry shown in Debug builds over the remote screen.
struct DebugStreamStats: Equatable, Sendable {
    var fps: Double = 0
    var bitrateMbps: Double = 0
    var decodeMs: Double = 0
    var rttMs: Double?
    var encodeMs: Double?

    /// Estimated glass-to-glass pipeline latency: Mac encode + half-RTT + iPhone decode enqueue.
    var latencyMs: Double? {
        guard let rttMs else { return nil }
        return (encodeMs ?? 0) + rttMs * 0.5 + decodeMs
    }
}

/// The statistics change several times a second, so they publish apart from the connection:
/// otherwise every sample redraws the whole remote screen, and an open menu on it flickers.
@MainActor
final class DebugStreamStatsStore: ObservableObject {
    @Published var current = DebugStreamStats()
}
#endif

/// Receives one shown device's video straight from the network reader without hopping onto the main actor.
protocol VideoSink: AnyObject, Sendable {
    nonisolated func enqueue(_ packet: RemoteVideoPacket)
    @MainActor func reset()
}

/// Thread-safe bridge between `RemoteSession`'s network reader and what consumes its media: each
/// shown device's `VideoSink`, the recorder and the sound player.
private final class MediaRouter: @unchecked Sendable {
    private struct WeakSink { weak var sink: (any VideoSink)? }
    /// The key of video packets that carry no stream, from a device opened with `open`.
    private static let untagged = -1

    private let lock = NSLock()
    private var sinks: [String: WeakSink] = [:]
    /// The device each video stream belongs to, once the Mac opened it.
    private var streams: [Int: String] = [:]
    private var recorder: (any MovieRecorder)?
    private var audioStream: UInt8?
    private var audioConfiguration: Data?
    let player = DeviceAudioPlayer()

    /// Returns whether the device's video already flows, so the new sink needs a key frame.
    func setSink(_ sink: any VideoSink, for deviceID: String) -> Bool {
        lock.withLock {
            sinks[deviceID] = WeakSink(sink: sink)
            return streams.values.contains(deviceID)
        }
    }

    func removeSink(_ sink: any VideoSink, for deviceID: String) {
        lock.withLock {
            if sinks[deviceID]?.sink === sink { sinks[deviceID] = nil }
        }
    }

    func sink(for deviceID: String) -> (any VideoSink)? {
        lock.withLock { sinks[deviceID]?.sink }
    }

    /// The Mac opened the device; its packets carry `stream`.
    func accept(_ deviceID: String, stream: Int?) {
        lock.withLock {
            streams = streams.filter { $0.value != deviceID }
            streams[stream ?? Self.untagged] = deviceID
        }
    }

    func stop(_ deviceID: String) {
        lock.withLock { streams = streams.filter { $0.value != deviceID } }
    }

    func stopAll() {
        lock.withLock { streams = [:] }
    }

    func deliver(_ packet: RemoteVideoPacket) {
        let target: (String, (any VideoSink)?, (any MovieRecorder)?)? = lock.withLock {
            guard let deviceID = streams[packet.stream.map(Int.init) ?? Self.untagged] else { return nil }
            return (deviceID, sinks[deviceID]?.sink, recorder)
        }
        guard let (deviceID, sink, recorder) = target else { return }
        // Before the picture: a paused Picture in Picture window must not pause the recording.
        recorder?.append(packet, from: deviceID)
        sink?.enqueue(packet)
    }

    func setRecorder(_ recorder: (any MovieRecorder)?) {
        lock.withLock { self.recorder = recorder }
    }

    /// Plays the sound tagged `stream`; `nil` stops it.
    func playAudio(stream: UInt8?) {
        lock.withLock {
            audioStream = stream
            audioConfiguration = nil
        }
        if let stream { player.start(stream: stream) } else { player.stop() }
    }

    /// The playing sound's format, for a recording to copy the sound in.
    var playingAudioConfiguration: Data? { lock.withLock { audioConfiguration } }

    func deliver(audio packet: RemoteAudioPacket) {
        let recorder: (any MovieRecorder)?? = lock.withLock {
            guard packet.stream == audioStream else { return nil }
            if packet.config { audioConfiguration = packet.payload }
            return .some(recorder)
        }
        guard let recorder else { return }
        player.enqueue(packet)
        recorder?.append(audio: packet)
    }
}

/// One session with a paired Mac: its devices and the devices this iPhone shows, one or any
/// number at once.
@MainActor
final class MacConnection: ObservableObject {
    enum State: Equatable {
        case connecting
        case connected
        case failed(String)
    }

    /// Where the shown devices are, like a video call's speaker view, gallery and minimized call.
    enum Layout: Equatable {
        /// The focused device fills the screen; the others float in a stack of small windows over it.
        case focused
        /// The stage: every shown device on screen together, arranged by `stageStyle`.
        case stage
        /// None fills the screen. They float in a stack of small windows over the rest of the
        /// app, which stays usable, such as to start or open more devices.
        case windows
    }

    /// How the stage arranges the devices, like a video call's speaker and gallery views.
    enum StageStyle: String {
        /// The focused device large, the others in a strip of previews beside or below it.
        case primary
        /// Every device the same size, side by side.
        case grid
    }

    /// A shown device.
    struct Screen: Equatable, Identifiable {
        let deviceID: String
        let name: String
        let platform: RemoteDevice.Platform
        var capabilities: RemoteDeviceCapabilities?
        /// Set when the Mac stops showing the device, empty without a reason; the view offers to open it again.
        var closedReason: String?
        /// Tags the device's packets while the Mac shows devices with `show`.
        var stream: Int?

        var id: String { deviceID }
        var isOpening: Bool { capabilities == nil && closedReason == nil }
        var isOpen: Bool { capabilities != nil && closedReason == nil }
    }

    @Published private(set) var state = State.connecting
    @Published private(set) var hostName: String
    @Published private(set) var macKind: RemoteMacKind?
    @Published private(set) var devices: [RemoteDevice] = []
    @Published private(set) var hasDeviceList = false
    /// Whether the session runs over a USB cable.
    @Published private(set) var overUSB = false
    /// Shown devices, in order; with more than one, all at once in a grid.
    @Published private(set) var screens: [Screen] = [] {
        didSet { publishFocus() }
    }
    /// The shown device that input goes to, and the large one on the stage.
    @Published private(set) var focusedID: String? {
        didSet {
            // Choosing a preview swaps it with the large device, which takes the preview's place.
            if layout == .stage, stageStyle == .primary, let oldValue, let focusedID, oldValue != focusedID,
               let old = previewSlots.firstIndex(of: oldValue), let new = previewSlots.firstIndex(of: focusedID) {
                previewSlots.swapAt(old, new)
            }
            publishFocus()
        }
    }
    /// The focused device, which a single-device view shows. Its closed reason ends Picture in Picture.
    @Published private(set) var screen: Screen?
    @Published private(set) var layout = Layout.focused {
        didSet { updateThumbnails() }
    }
    /// The stage's arrangement, remembered for the next stage.
    @Published private(set) var stageStyle: StageStyle {
        didSet { updateThumbnails() }
    }
    /// Every shown device in the order of the stage's preview strip; the large one's place is
    /// where it goes back to.
    @Published private(set) var previewSlots: [String] = []
    /// The upright size of each shown device's picture once one has arrived, wherever it is drawn.
    @Published private(set) var videoSizes: [String: CGSize] = [:]
    /// The stack of small windows: its order and where it rests. Kept apart so moving it redraws
    /// only the stack; the device list and the device screen share it.
    let deck = FloatingDeckState()
    /// Whether the devices can shrink into small windows over the device list; a device window
    /// of its own has no list to return to.
    var allowsWindows = true
    /// `RemoteFeature` values the Mac offers on this connection.
    @Published private(set) var features: Set<String> = []
    /// The device whose sound this iPhone plays, and whether the Mac has started sending it.
    @Published private(set) var audioDeviceID: String?
    @Published private(set) var audioPlaying = false
    @Published private(set) var notice: String?
    /// Devices this iPhone asked the Mac to start, until the Mac answers.
    @Published private(set) var starting: Set<String> = []
    /// The device opened last from this iPhone, offered to continue with.
    @Published private(set) var lastDeviceID: String?
    /// When the current screen recording began.
    @Published private(set) var recordingStartedAt: Date? {
        didSet { updateThumbnails() }
    }
    /// A simulator started from this iPhone that is now ready; the device list opens it once
    /// nothing else is presented.
    @Published var readyToOpen: RemoteDevice?
#if DEBUG
    let debugStats = DebugStreamStatsStore()
    private var debugPingTask: Task<Void, Never>?
    private var lastVideoSampleAt: ContinuousClock.Instant?
#endif

    let host: RemoteHost
    private let router = MediaRouter()
    private var recorder: (any MovieRecorder)?
    private let store: HostStore
    private var session: RemoteSession?
    private var events: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    /// The devices the Mac was last told this iPhone draws small.
    private var sentThumbnails: [String]?
    /// While devices change together, the Mac hears which are small once, in the right order.
    private var holdsThumbnails = false
    private var keyFrameRequest: Task<Void, Never>?
    /// Started devices that the Mac reported ready before its device list had them.
    private var pendingReady: Set<String> = []

    /// Whether a simulator started from this iPhone opens as soon as it is ready.
    static let opensStartedDevicesKey = "opensStartedDevices"
    static let stageStyleKey = "remoteStageStyle"
    private var lastDeviceKey: String { "lastDevice.\(host.hostID)" }

    init(host: RemoteHost, store: HostStore) {
        self.host = host
        self.store = store
        hostName = host.hostName
        macKind = host.macKind
        lastDeviceID = UserDefaults.standard.string(forKey: "lastDevice.\(host.hostID)")
        stageStyle = UserDefaults.standard.string(forKey: Self.stageStyleKey).flatMap(StageStyle.init) ?? .grid
    }

    /// Whether any device is shown.
    var isShowing: Bool { !screens.isEmpty }
    var showsSeveral: Bool { screens.count > 1 }
    /// Whether a device, or the stage, fills the screen.
    var isExpanded: Bool { isShowing && layout != .windows }
    /// Whether the screen shows every shown device together.
    var isStaged: Bool { layout == .stage && showsSeveral }
    var isPrimaryStage: Bool { isStaged && stageStyle == .primary }
    var isGridStage: Bool { isStaged && stageStyle == .grid }
    /// What fills the screen, as the layout menus name it.
    var layoutChoice: RemoteLayoutChoice {
        guard isStaged else { return .focused }
        return stageStyle == .primary ? .primary : .grid
    }
    /// Shown devices floating in the stack of small windows, the one in front first.
    var windowed: [Screen] {
        let members = switch layout {
        case .windows: screens
        case .focused: screens.filter { $0.deviceID != screen?.deviceID }
        case .stage: [Screen]()
        }
        return members.sorted { deck.rank(of: $0.deviceID) < deck.rank(of: $1.deviceID) }
    }
    /// The devices in the stage's preview strip, beside the large one.
    var stagePreviews: [Screen] {
        previewSlots.compactMap { id in
            id == screen?.deviceID ? nil : screens.first { $0.deviceID == id }
        }
    }
    /// The devices drawn small, in the order shown. A recording keeps every device at full size.
    private var thumbnailIDs: [String] {
        guard !isRecording else { return [] }
        let all = screens.map(\.deviceID)
        switch layout {
        case .windows: return all
        case .focused: return all.filter { $0 != screen?.deviceID }
        case .stage: return isPrimaryStage ? all.filter { $0 != screen?.deviceID } : []
        }
    }
    /// Whether the Mac can show several devices at once; older Macs cannot.
    var canShowSeveral: Bool { features.contains(RemoteFeature.multiview) }
    var canPlayAudio: Bool { features.contains(RemoteFeature.audio) }

    /// The last opened device, while it is ready and not on screen.
    var continuableDevice: RemoteDevice? {
        guard let lastDeviceID, screens.isEmpty else { return nil }
        return devices.first { $0.id == lastDeviceID && $0.isReady }
    }

    /// The AI agent operating a device on the Mac, from the latest device list.
    func occupant(of deviceID: String?) -> RemoteOccupant? {
        guard let deviceID else { return nil }
        return devices.first { $0.id == deviceID }?.occupant
    }

    /// Whether the Mac says the device's display is off. Its last picture is out of date then,
    /// and a cover stands in for it until the display is on again.
    func isDisplayOff(_ deviceID: String) -> Bool {
        devices.first { $0.id == deviceID }?.screenOff == true
    }

    /// Whether the Mac says the device's lock screen is up.
    func isLocked(_ deviceID: String) -> Bool {
        devices.first { $0.id == deviceID }?.locked == true
    }

    private func publishFocus() {
        let focused = screens.first { $0.deviceID == focusedID } ?? screens.first
        if screen != focused { screen = focused }
        updateThumbnails()
    }

    /// Tells the Mac which devices are drawn small, in small windows or previews, so their video
    /// is small and the large device keeps the link.
    private func updateThumbnails() {
        guard !holdsThumbnails, let session, features.contains(RemoteFeature.thumbnails), canShowSeveral else { return }
        let ids = thumbnailIDs
        guard ids != sentThumbnails else { return }
        sentThumbnails = ids
        session.post(.thumbnails(deviceIDs: ids))
    }

    deinit {
        events?.cancel()
        session?.close()
    }

    func connectIfNeeded() {
        if events == nil { connect() }
    }

    /// The Mac sends the current list on every subscription, even when it hasn't changed.
    func refreshDevices() async {
        if case .failed = state {
            connect()
            return
        }
        guard state == .connected, let session else { return }
        do {
            try await session.send(.subscribeDevices)
        } catch {
            if !Task.isCancelled, self.session === session, state == .connected { connect() }
        }
    }

    func connect() {
        connect(afterUSBDrop: false)
    }

    /// `afterUSBDrop` is the one automatic attempt after a cable session ended, which usually
    /// continues over the network.
    private func connect(afterUSBDrop: Bool) {
        events?.cancel()
        session?.close()
        session = nil
        router.stopAll()
        state = .connecting
        hasDeviceList = false
        // The Mac answers a start only on the connection that asked for it.
        starting = []
        pendingReady = []
        events = Task { [weak self, store, host] in
            do {
                let (session, overUSB) = try await store.connect(to: host)
                guard !Task.isCancelled, let events = self?.attach(session, overUSB: overUSB) else {
                    session.close()
                    return
                }
                for try await event in events {
                    guard !Task.isCancelled else { return }
                    self?.handle(event)
                }
                if !Task.isCancelled { self?.lost(L("The connection to \(session.hostName) was lost"), afterUSBDrop: afterUSBDrop) }
            } catch {
                if !Task.isCancelled { self?.lost(String(describing: error), afterUSBDrop: afterUSBDrop) }
            }
        }
    }

    private func attach(_ session: RemoteSession, overUSB: Bool) -> AsyncThrowingStream<RemoteSession.Event, Error> {
        let router = router
        session.setVideoHandler { router.deliver($0) }
        session.setAudioHandler { router.deliver(audio: $0) }
        self.session = session
        self.overUSB = overUSB
        features = session.features
        hostName = session.hostName
        macKind = session.host.macKind
        state = .connected
        session.post(.subscribeDevices)
        // Before the devices open again, so they start at their sizes.
        sentThumbnails = nil
        updateThumbnails()
        if !screens.isEmpty {
            // A Mac that no longer shows several devices keeps the focused one.
            if !canShowSeveral && screens.count > 1, let screen { screens = [screen] }
            if layout == .stage && screens.count < 2 { layout = .focused }
            reopen()
        }
        return session.events
    }

    /// A connection attempt or session that ended.
    private func lost(_ message: String, afterUSBDrop: Bool) {
        switch state {
        case .failed:
            // The Mac's fatal error says more than the closed connection that follows it.
            break
        case .connected where overUSB && !afterUSBDrop:
            // The cable was pulled or the Mac stopped serving USB: carry on over the network.
            connect(afterUSBDrop: true)
        default:
            state = .failed(message)
        }
    }

    func disconnect() {
        stopRecording()
        stopAudio(notify: false)
        events?.cancel()
        events = nil
        noticeTask?.cancel()
        notice = nil
        starting = []
        pendingReady = []
        router.stopAll()
#if DEBUG
        stopDebugTelemetry()
#endif
        session?.close()
        session = nil
    }

    /// Reconnects after the app returns to the foreground, when the system dropped the connection,
    /// or refreshes the picture when the session stayed open across backgrounding.
    func resume() {
        if case .failed = state {
            connect()
        } else if state == .connected, screen?.capabilities != nil {
            requestKeyFrame()
        }
    }

    /// Brings a device up to fill the screen. Devices shown already go on in small windows; a Mac
    /// that shows one device at a time replaces the one shown.
    func open(_ device: RemoteDevice) {
        show(canShowSeveral ? screens.map(\.deviceID) + [device.id] : [device.id], focus: device.id, layout: .focused)
    }

    /// Adds a device to the stack of small windows over the device list, which stays in front.
    func addToWindows(_ device: RemoteDevice) {
        guard canShowSeveral, allowsWindows, layout == .windows else { return open(device) }
        show(screens.map(\.deviceID) + [device.id])
    }

    /// Shows these devices together on the stage, with any shown already, in the stage's last style.
    func showOnStage(_ deviceIDs: [String]) {
        show(screens.map(\.deviceID) + deviceIDs, focus: screen?.deviceID ?? deviceIDs.first, layout: .stage)
    }

    /// Brings one shown device up to fill the screen, the others in the stack of small windows.
    func expand(_ deviceID: String) {
        guard screens.contains(where: { $0.deviceID == deviceID }) else { return }
        noteFocusMove(to: deviceID, layout: .focused)
        focus(deviceID)
        layout = .focused
    }

    /// Puts every shown device in the stack of small windows, to use the rest of the app. The
    /// device in front stays on top, to come back to.
    func minimize() {
        guard isShowing, allowsWindows else { return }
        if let deviceID = screen?.deviceID { deck.bringToFront(deviceID) }
        deck.placement.stashed = false
        layout = .windows
    }

    /// Fills the screen with the focused device or the stage in either style. `primaryID` comes
    /// up as the large device.
    func setLayout(_ choice: RemoteLayoutChoice, primaryID: String? = nil) {
        guard isShowing else { return }
        if let primaryID, screens.contains(where: { $0.deviceID == primaryID }) {
            noteFocusMove(to: primaryID, layout: choice == .focused ? .focused : .stage)
            focus(primaryID)
        }
        switch choice {
        case .focused:
            layout = .focused
        case .primary, .grid:
            guard showsSeveral else {
                layout = .focused
                return
            }
            let style: StageStyle = choice == .primary ? .primary : .grid
            if stageStyle != style {
                stageStyle = style
                UserDefaults.standard.set(style.rawValue, forKey: Self.stageStyleKey)
            }
            layout = .stage
        }
    }

    /// Enters the stage in its last style, or brings the focused device back up alone.
    func toggleStage() {
        setLayout(isStaged ? .focused : stageStyle == .primary ? .primary : .grid)
    }

    /// Switches the stage between its two styles, entering it if needed.
    func toggleStageStyle() {
        setLayout(isPrimaryStage ? .grid : isGridStage ? .primary : stageStyle == .primary ? .grid : .primary)
    }

    /// Brings a small window to the top of the stack, without controlling its device.
    func bringToFront(_ deviceID: String) {
        deck.bringToFront(deviceID)
    }

    /// Coming up from the stack over another large device, that device takes the top of the
    /// stack, to tap back to.
    private func noteFocusMove(to deviceID: String, layout target: Layout) {
        if layout == .focused, target == .focused, let current = screen?.deviceID, current != deviceID {
            deck.bringToFront(current)
        }
    }

    /// Shows these devices at once, or the first alone when the Mac cannot show several.
    /// Devices already shown go on without opening again; new ones join the top of the stack of
    /// small windows and the end of the stage's previews. `focus` and `layout` change with them.
    func show(_ deviceIDs: [String], focus target: String? = nil, layout targetLayout: Layout? = nil) {
        var ids: [String] = []
        for id in deviceIDs where !ids.contains(id) { ids.append(id) }
        ids = Array(ids.prefix(canShowSeveral ? remoteMaximumShownDevices : 1))
        guard !ids.isEmpty else { return closeScreen() }
        let previous = screens
        let previousIDs = previous.map(\.deviceID)
        let previousFocus = screen?.deviceID
        // On the stage with previews, the first preview comes up when the large device goes.
        let successors = isPrimaryStage ? previewSlots.filter { $0 != previousFocus } : previousIDs
        holdsThumbnails = true
        if isRecording, Set(ids) != Set(previousIDs) {
            stopRecording(reason: L("The devices shown have changed, so recording ended"))
        }
        for screen in previous where !ids.contains(screen.deviceID) {
            router.stop(screen.deviceID)
            if audioDeviceID == screen.deviceID { stopAudio(notify: false) }
        }
        deck.sync(ids)
        previewSlots = previewSlots.filter(ids.contains) + ids.filter { !previewSlots.contains($0) }
        screens = ids.map { id in
            previous.first { $0.deviceID == id } ?? {
                let device = devices.first { $0.id == id }
                return Screen(deviceID: id, name: device?.name ?? id, platform: device?.platform ?? .ios)
            }()
        }
        var newLayout = targetLayout ?? layout
        if newLayout == .windows && !allowsWindows { newLayout = .focused }
        if newLayout == .stage && ids.count < 2 { newLayout = .focused }
        if let target, ids.contains(target) {
            noteFocusMove(to: target, layout: newLayout)
            focusedID = target
        } else if !(focusedID.map(ids.contains) ?? false) {
            focusedID = previousFocus.flatMap { successor(of: $0, in: successors, among: ids) } ?? ids.first
        }
        layout = newLayout
        if videoSizes.keys.contains(where: { !ids.contains($0) }) { videoSizes = videoSizes.filter { ids.contains($0.key) } }
        remember(focusedID)
        holdsThumbnails = false
        guard canShowSeveral else {
            session?.post(.open(deviceID: ids[0]))
            return
        }
        // New devices start at their final size; a large device that leaves frees the link first.
        let adds = !Set(ids).isSubset(of: previousIDs)
        if adds { updateThumbnails() }
        session?.post(.show(deviceIDs: ids))
        if let focusedID { session?.post(.focus(deviceID: focusedID)) }
        if !adds { updateThumbnails() }
    }

    /// The device to control once `deviceID` goes: the next one along `order`, or else the one before.
    private func successor(of deviceID: String, in order: [String], among remaining: [String]) -> String? {
        guard let index = order.firstIndex(of: deviceID) else { return order.first(where: remaining.contains) }
        return order[(index + 1)...].first(where: remaining.contains) ?? order[..<index].last(where: remaining.contains)
    }

    /// Shows these devices too, after those already shown, keeping the layout.
    func add(_ devices: [RemoteDevice]) {
        show(screens.map(\.deviceID) + devices.map(\.id))
    }

    /// Stops showing one of several devices. Closing the device that fills the screen returns to
    /// the device list with the others in their windows; on the stage, or in a window of its
    /// own, the next device comes up.
    func stopShowing(_ deviceID: String) {
        let rest = screens.map(\.deviceID).filter { $0 != deviceID }
        if layout == .focused, deviceID == screen?.deviceID, !rest.isEmpty, allowsWindows {
            show(rest, layout: .windows)
        } else {
            show(rest)
        }
    }

    /// A trackpad's or mouse's secondary click on a device's picture goes back, as in scrcpy, on
    /// devices with a back button.
    func secondaryClick(on deviceID: String) {
        guard let screen = screens.first(where: { $0.deviceID == deviceID }),
              screen.capabilities?.buttons.contains("back") == true else { return }
        focus(deviceID)
        send(.press(button: "back"))
    }

    /// Turns a shown device's display on while the Mac says it is off. Only Macs that
    /// take `wake` for the device are asked.
    func wake(_ deviceID: String) {
        guard let screen = screens.first(where: { $0.deviceID == deviceID }),
              screen.capabilities?.wake == true else { return }
        focus(deviceID)
        send(.wake)
    }

    /// Sends input to `deviceID`, one of the shown devices.
    func focus(_ deviceID: String) {
        guard focusedID != deviceID, screens.contains(where: { $0.deviceID == deviceID }) else { return }
        focusedID = deviceID
        remember(deviceID)
        session?.post(.focus(deviceID: deviceID))
    }

    private func remember(_ deviceID: String?) {
        guard let deviceID, lastDeviceID != deviceID else { return }
        lastDeviceID = deviceID
        UserDefaults.standard.set(deviceID, forKey: lastDeviceKey)
    }

    /// Boots a shut down or hibernated simulator or an Android emulator on the Mac.
    func start(_ device: RemoteDevice) {
        guard device.canStart, state == .connected, !starting.contains(device.id) else { return }
        starting.insert(device.id)
        session?.post(.start(deviceID: device.id))
    }

    /// Opens one shown device again, or every one after reconnecting.
    func reopen(_ deviceID: String? = nil) {
        let targets = deviceID.map { [$0] } ?? screens.map(\.deviceID)
        for id in targets {
            guard let index = screens.firstIndex(where: { $0.deviceID == id }) else { continue }
            router.stop(id)
            router.sink(for: id)?.reset()
            screens[index].closedReason = nil
            screens[index].capabilities = nil
            screens[index].stream = nil
        }
        guard let session else { return }
        if canShowSeveral {
            let ids = screens.map(\.deviceID)
            // The Mac keeps the devices it still shows and sends them no `opened`, so a device
            // reopened while shown would wait for it forever; leaving them out first opens them
            // anew. After reconnecting the Mac shows nothing yet and this changes nothing.
            session.post(.show(deviceIDs: ids.filter { !targets.contains($0) }))
            session.post(.show(deviceIDs: ids))
            if let focusedID { session.post(.focus(deviceID: focusedID)) }
        } else if let id = screens.first?.deviceID {
            session.post(.open(deviceID: id))
        }
    }

    func closeScreen() {
        stopRecording()
        stopAudio()
        router.stopAll()
#if DEBUG
        stopDebugTelemetry()
#endif
        if !screens.isEmpty { session?.post(.close) }
        pendingReady = []
        screens = []
        focusedID = nil
        layout = .focused
        previewSlots = []
        videoSizes = [:]
        deck.reset()
    }

    /// Connects a shown device's video view.
    func setVideo(_ sink: any VideoSink, for deviceID: String) {
        if router.setSink(sink, for: deviceID) { requestKeyFrame() }
    }

    func removeVideo(_ sink: any VideoSink, for deviceID: String) {
        router.removeSink(sink, for: deviceID)
    }

    /// Notes the size of a shown device's picture, for its window and recordings.
    func noteVideoSize(_ size: CGSize, of deviceID: String) {
        guard size != .zero, videoSizes[deviceID] != size, screens.contains(where: { $0.deviceID == deviceID }) else { return }
        videoSizes[deviceID] = size
    }

    // MARK: Sound

    /// Plays the focused device's sound, or stops it.
    func toggleAudio() {
        if let audioDeviceID, audioDeviceID == screen?.deviceID {
            stopAudio()
        } else if let screen {
            startAudio(screen.deviceID)
        }
    }

    func startAudio(_ deviceID: String) {
        guard let screen = screens.first(where: { $0.deviceID == deviceID }), screen.isOpen else { return }
        guard canPlayAudio, let stream = screen.stream else {
            show(L("Update PhoneUse on the Mac to the latest version to play device sound"))
            return
        }
        guard screen.capabilities?.audio == true else {
            show(screen.platform == .android ? L("Forwarding sound requires Android 11 or later") : L("Sound from this device cannot be played yet"))
            return
        }
        if audioDeviceID == nil { PlaybackAudioSession.acquire() }
        audioDeviceID = deviceID
        audioPlaying = false
        router.playAudio(stream: UInt8(clamping: stream))
        session?.post(.audio(deviceID: deviceID))
    }

    /// `notify` tells the Mac, which it already knows when it stopped the sound itself.
    func stopAudio(notify: Bool = true) {
        guard audioDeviceID != nil else { return }
        audioDeviceID = nil
        audioPlaying = false
        router.playAudio(stream: nil)
        PlaybackAudioSession.release()
        if notify { session?.post(.audio(deviceID: nil)) }
    }

#if DEBUG
    func updateDebugVideo(fps: Double, bitrateMbps: Double, decodeMs: Double) {
        lastVideoSampleAt = .now
        debugStats.current.fps = fps
        debugStats.current.bitrateMbps = bitrateMbps
        debugStats.current.decodeMs = decodeMs
    }

    private func startDebugTelemetry() {
        debugPingTask?.cancel()
        debugStats.current = DebugStreamStats()
        lastVideoSampleAt = nil
        debugPingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.state == .connected, self.screen?.capabilities != nil else { return }
                let nowUs = DispatchTime.now().uptimeNanoseconds / 1000
                self.session?.post(.ping(sentAt: nowUs))
                if let last = self.lastVideoSampleAt, ContinuousClock.now - last > .seconds(1) {
                    if self.debugStats.current.fps != 0 || self.debugStats.current.bitrateMbps != 0 {
                        self.debugStats.current.fps = 0
                        self.debugStats.current.bitrateMbps = 0
                    }
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func stopDebugTelemetry() {
        debugPingTask?.cancel()
        debugPingTask = nil
        lastVideoSampleAt = nil
        debugStats.current = DebugStreamStats()
    }
#endif

    func send(_ message: ClientMessage) {
        switch message {
        case .touch, .text, .key:
            // This iPhone itself: what it sends would land on this screen, here, and go out again.
            if let focusedID, ThisDevice.isThis(focusedID) { return refuseControllingThisDevice() }
        default:
            break
        }
        session?.post(message)
    }

    private var refusedControlAt: ContinuousClock.Instant?

    private func refuseControllingThisDevice() {
        let now = ContinuousClock.now
        if let refusedControlAt, now - refusedControlAt < .seconds(3) { return }
        refusedControlAt = now
        show(L("This is the \(ThisDevice.name) you are using. You can view its screen, but not control it from here"))
    }

    // MARK: Clipboard

    /// Whether the Mac can read the open device's clipboard; older Macs cannot.
    var canCopyFromDevice: Bool { screen?.capabilities?.clipboard == true }

    /// Asks for the open device's clipboard; the reply goes onto this iPhone's clipboard.
    func copyFromDevice() {
        guard screen?.capabilities != nil else { return }
        guard canCopyFromDevice else {
            show(L("Update PhoneUse on the Mac to the latest version to copy text from the device"))
            return
        }
        session?.post(.readClipboard)
    }

    /// Pastes this iPhone's or iPad's clipboard text into the focused field on the device.
    func pasteToDevice() {
        guard screen?.capabilities != nil else { return }
        guard UIPasteboard.general.hasStrings, let text = UIPasteboard.general.string, !text.isEmpty else {
            show(L("The \(ThisDevice.name) clipboard has no text"))
            return
        }
        paste(text)
    }

    /// Pastes text into the focused field on the focused device, such as text dropped on its picture.
    func paste(_ text: String) {
        guard let screen, let capabilities = screen.capabilities, !text.isEmpty else { return }
        // Pasted on this iPhone, it would land in the picture here and be pasted again.
        guard !ThisDevice.isThis(screen.deviceID) else { return refuseControllingThisDevice() }
        // Older Macs take only short text, typed rather than pasted.
        let limit = capabilities.clipboard ? remoteClipboardLimit : 1000
        guard text.count <= limit else {
            show(L("The text is longer than \(limit) characters and cannot be pasted"))
            return
        }
        session?.post(capabilities.clipboard ? .paste(text) : .text(text))
        show(L("Pasted to \(screen.name)"))
    }

    private func receivedClipboard(_ text: String, from deviceID: String) {
        guard let screen = screens.first(where: { $0.deviceID == deviceID }) else { return }
        guard !text.isEmpty else {
            show(L("The clipboard of \(screen.name) has no text"))
            return
        }
        UIPasteboard.general.string = text
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let preview = line.count > 24 ? String(line.prefix(24)) + "…" : line
        show(L("Copied to \(ThisDevice.name): \(preview)"))
    }

    // MARK: Recording

    var isRecording: Bool { recordingStartedAt != nil }

    /// Records the shown devices until stopped, then saves the movie to Photos. Several devices
    /// are drawn together in a grid at their picture sizes; the sound playing now is recorded too.
    func startRecording() {
        guard !isRecording, screen?.isOpen == true else { return }
        let audio = router.playingAudioConfiguration
        let recorder: any MovieRecorder = screens.count > 1
            ? CompositeRecorder(deviceIDs: screens.map(\.deviceID), sizes: videoSizes, audioConfiguration: audio)
            : ScreenRecorder(deviceID: screens[0].deviceID, audioConfiguration: audio)
        recorder.onNeedsKeyFrame = { [weak self] in
            Task { @MainActor in self?.requestKeyFrame() }
        }
        recorder.onInterrupted = { [weak self] message in
            Task { @MainActor in self?.stopRecording(reason: message) }
        }
        guard recorder.start() else {
            show(L("Recording could not start"))
            return
        }
        self.recorder = recorder
        router.setRecorder(recorder)
        recordingStartedAt = .now
    }

    /// `reason` explains a recording that ended on its own.
    func stopRecording(reason: String? = nil) {
        guard let recorder else { return }
        self.recorder = nil
        router.setRecorder(nil)
        recordingStartedAt = nil
        Task {
            switch await recorder.finish() {
            case .saved(let file):
                await saveToPhotos(.video, file: file, success: reason.map { L("\($0). Saved to Photos") } ?? L("Recording saved to Photos"))
            case .empty:
                show(reason ?? L("Nothing was recorded"))
            case .failed(let message):
                show(L("The recording could not be saved: \(message)"))
            }
        }
    }

    /// The Mac sends every shown device a key frame, so requests from views that appear
    /// together, such as a stack of small windows, go as one.
    func requestKeyFrame() {
        guard keyFrameRequest == nil else { return }
        keyFrameRequest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            keyFrameRequest = nil
            session?.post(.keyframe)
        }
    }

    func show(_ message: String) {
        notice = message
        UIAccessibility.post(notification: .announcement, argument: message)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func handle(_ event: RemoteSession.Event) {
        switch event {
        case .message(let message):
            switch message {
            case .devices(let list):
                devices = list
                hasDeviceList = true
                for id in pendingReady where list.contains(where: { $0.id == id }) {
                    startFinished(id, readyID: id)
                }
            case let .opened(deviceID, _, _, capabilities, stream):
                guard let index = screens.firstIndex(where: { $0.deviceID == deviceID }) else { return }
                let previousStream = screens[index].stream
                screens[index].capabilities = capabilities
                screens[index].closedReason = nil
                screens[index].stream = stream
                router.accept(deviceID, stream: stream)
                if audioDeviceID == deviceID, let stream, stream != previousStream {
                    // Opened anew, such as after reconnecting: ask for the sound again.
                    audioPlaying = false
                    router.playAudio(stream: UInt8(clamping: stream))
                    session?.post(.audio(deviceID: deviceID))
                }
#if DEBUG
                if deviceID == screen?.deviceID { startDebugTelemetry() }
#endif
            case let .closed(deviceID, reason):
                guard let index = screens.firstIndex(where: { $0.deviceID == deviceID }) else { return }
                router.stop(deviceID)
#if DEBUG
                if deviceID == screen?.deviceID { stopDebugTelemetry() }
#endif
                screens[index].closedReason = reason ?? ""
                // Side by side, the other devices go on being recorded.
                if screens.count == 1 { stopRecording() }
                if audioDeviceID == deviceID { stopAudio(notify: false) }
            case let .audio(deviceID, playing, reason):
                guard audioDeviceID == deviceID else { return }
                if playing {
                    audioPlaying = true
                } else {
                    stopAudio(notify: false)
                    if let reason { show(reason) }
                }
            case let .started(deviceID, readyID):
                starting.remove(deviceID)
                startFinished(deviceID, readyID: readyID)
            case let .startFailed(deviceID, reason):
                starting.remove(deviceID)
                let name = devices.first { $0.id == deviceID }?.name ?? L("Simulator")
                show(L("\(name) could not be started: \(reason)"))
            case let .clipboard(deviceID, text):
                receivedClipboard(text, from: deviceID)
            case .notice(let text):
                show(text)
            case let .error(text, fatal):
                if fatal { state = .failed(text) } else { show(text) }
            case let .pong(sentAt, encodeMs):
#if DEBUG
                let nowUs = DispatchTime.now().uptimeNanoseconds / 1000
                if nowUs >= sentAt {
                    let rtt = Double(nowUs - sentAt) / 1000.0
                    debugStats.current.rttMs = debugStats.current.rttMs.map { $0 * 0.5 + rtt * 0.5 } ?? rtt
                }
                if let encodeMs {
                    debugStats.current.encodeMs = encodeMs
                }
#else
                _ = (sentAt, encodeMs)
#endif
            case .challenge, .welcome, .paired:
                break
            }
        case .video(let packet):
            router.deliver(packet)
        case .audio(let packet):
            router.deliver(audio: packet)
        case .screenshot(let screenshot):
            Task { await saveToPhotos(.photo, data: screenshot.png, success: L("Screenshot saved to Photos")) }
        }
    }

    private func startFinished(_ deviceID: String, readyID: String) {
        guard let device = devices.first(where: { $0.id == readyID }) else {
            // The ready device may differ from the one started, as an Android emulator's does;
            // it opens once the device list has it.
            pendingReady.insert(readyID)
            return
        }
        pendingReady.remove(readyID)
        let opens = UserDefaults.standard.object(forKey: Self.opensStartedDevicesKey) as? Bool ?? true
        if opens && screens.isEmpty {
            readyToOpen = device
        } else if opens && canShowSeveral && !screens.contains(where: { $0.deviceID == device.id }) {
            guard !isRecording else {
                // Adding it would end the recording.
                show(L("\(device.name) is ready. You can add it when the recording ends"))
                return
            }
            // Joins the devices shown where they are: the stack of small windows, or the stage.
            add([device])
            show(L("\(device.name) has started"))
        } else {
            show(L("\(device.name) has started"))
        }
    }

    /// Takes a movie file's ownership, removing it once saved or refused.
    private func saveToPhotos(_ type: PHAssetResourceType, data: Data? = nil, file: URL? = nil, success: String) async {
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            show(type == .video ? L("PhoneUse may not add to Photos. Allow it in Settings to save recordings")
                 : L("PhoneUse may not add to Photos. Allow it in Settings to save screenshots"))
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                if let data { request.addResource(with: type, data: data, options: nil) }
                if let file { request.addResource(with: type, fileURL: file, options: nil) }
            }
            show(success)
        } catch {
            show(type == .video ? L("The recording could not be saved: \(error.localizedDescription)") : L("The screenshot could not be saved: \(error.localizedDescription)"))
        }
    }
}
