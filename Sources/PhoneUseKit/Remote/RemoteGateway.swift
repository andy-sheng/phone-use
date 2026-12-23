import CoreGraphics
import CoreVideo
import Foundation
import PhoneUseRemote

/// What happens to an opened device that a remote client should hear about.
enum RemoteScreenEvent {
    /// A new stream replaced the old one; the next video frame should be a key frame.
    case streamChanged
    case notice(String)
    /// The device can no longer be shown, for example because its session closed.
    case ended(String?)
}

/// A device opened for one remote client. The live implementation holds a lease on the
/// device's shared screen feed; tests substitute their own.
@MainActor
protocol RemoteScreen: AnyObject {
    var device: DeviceSummary { get }
    var capabilities: RemoteDeviceCapabilities { get }
    /// Pixel size of the upright screen, once known.
    var uprightSize: (width: Int, height: Int)? { get }
    /// The turn that makes the current frames upright.
    var frameRotation: DeviceOrientation { get }
    /// The foreground interface orientation, which maps upright touches to native ones.
    var previewOrientation: DeviceOrientation { get }
    /// Whether the device is rotating or folding; input waits until it finishes.
    var isChangingGeometry: Bool { get }
    var onEvent: (@MainActor (RemoteScreenEvent) -> Void)? { get set }
    func latestFrame() -> VideoFrameSource?
    /// Off-main-actor frame source with push notifications, when backed by a live screen stream.
    nonisolated func makeVideoFrameSource() -> RemoteVideoFrameSource?
    /// Native portrait coordinates, normalized.
    func touch(_ phase: TouchPhase, x: Double, y: Double)
    func enqueueKeystroke(_ key: DeviceKeystroke)
    func typeText(_ text: String) async throws
    /// The device clipboard's text, empty when it holds none.
    func clipboardText() async throws -> String
    func press(_ button: HardwareButton) async throws
    /// Turns the display on without unlocking, for devices whose capabilities say `wake`.
    func wake() async throws
    func rotate(_ direction: DeviceRotationDirection) async throws
    /// The upright screen.
    func screenshot() async throws -> CGImage
    /// The device's sound, shared with other listeners; ends with an error when it cannot be had.
    func audio() -> AsyncThrowingStream<DeviceAudioPacket, Error>
    func close()
}

extension RemoteScreen {
    nonisolated func makeVideoFrameSource() -> RemoteVideoFrameSource? { nil }

    func wake() async throws {
        throw DeviceHubError.capabilityUnavailable(L("Waking the screen of this device"))
    }

    func audio() -> AsyncThrowingStream<DeviceAudioPacket, Error> {
        AsyncThrowingStream { $0.finish(throwing: DeviceHubError.capabilityUnavailable("audio")) }
    }
}

/// Bridges a live `ScreenStream` and its upright rotation into a lock-protected, event-driven
/// source so the remote video encoder runs off the main actor with sub-millisecond wakeup.
final class RemoteVideoFrameSource: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: (any ScreenStream)?
    private var observerToken: UUID?
    private var rotation = DeviceOrientation.portrait
    private var stopped = false
    let signal = FrameWakeSignal()

    func update(stream: (any ScreenStream)?, rotation: DeviceOrientation) {
        var oldStream: (any ScreenStream)?
        var oldToken: UUID?
        var shouldWake = false
        lock.withLock {
            guard !stopped else { return }
            if self.rotation != rotation {
                self.rotation = rotation
                shouldWake = true
            }
            if self.stream !== stream {
                oldStream = self.stream
                oldToken = self.observerToken
                self.stream = stream
                self.observerToken = nil
                shouldWake = true
            }
        }
        if let oldStream, let oldToken { oldStream.removeNewFrameObserver(oldToken) }
        if let stream {
            let needsAttach = lock.withLock { !stopped && self.stream === stream && self.observerToken == nil }
            if needsAttach {
                let signal = signal
                let token = stream.addNewFrameObserver { signal.wake() }
                var removeImmediately = false
                lock.withLock {
                    if !stopped && self.stream === stream && self.observerToken == nil {
                        self.observerToken = token
                    } else {
                        removeImmediately = true
                    }
                }
                if removeImmediately, let token { stream.removeNewFrameObserver(token) }
            }
        }
        if shouldWake { signal.wake() }
    }

    func latest() -> (frame: VideoFrameSource, rotation: DeviceOrientation)? {
        let (currentStream, currentRotation) = lock.withLock { (stream, rotation) }
        guard let frame = currentStream?.copyLatestFrameSource() else { return nil }
        return (frame, currentRotation)
    }

    func stop() {
        let (oldStream, oldToken) = lock.withLock { () -> ((any ScreenStream)?, UUID?) in
            stopped = true
            let s = stream, t = observerToken
            stream = nil
            observerToken = nil
            return (s, t)
        }
        if let oldStream, let oldToken { oldStream.removeNewFrameObserver(oldToken) }
        signal.finish()
    }
}

/// Single-slot asynchronous wake signal so encoders wake immediately when a new frame arrives
/// instead of sleeping on a fixed 16 ms timer.
final class FrameWakeSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var finished = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wake() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            if let waiter {
                self.waiter = nil
                return waiter
            }
            signaled = true
            return nil
        }
        pending?.resume()
    }

    func finish() {
        let pending: CheckedContinuation<Void, Never>? = lock.withLock {
            finished = true
            let w = waiter
            waiter = nil
            return w
        }
        pending?.resume()
    }

    func wait(timeout: Duration) async {
        let alreadyReady = lock.withLock { () -> Bool in
            if finished { return true }
            if signaled { signaled = false; return true }
            return false
        }
        if alreadyReady { return }
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.wake()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if finished || Task.isCancelled { return true }
                    if signaled { signaled = false; return true }
                    waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            self.wake()
        }
        timer.cancel()
    }
}

/// Devices for remote clients: discovery, starting and opening.
@MainActor
protocol RemoteDeviceBackend: AnyObject {
    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]>
    func open(_ device: DeviceSummary) async throws -> any RemoteScreen
    /// Boots a shut down or hibernated simulator, or an Android emulator, and returns the
    /// identifier it runs under.
    func start(_ device: DeviceSummary) async throws -> String
    /// Whether the device's lock screen is up and its display on, or `nil` when that cannot be
    /// read cheaply enough to check every second.
    func screenState(of device: DeviceSummary) async -> DeviceScreenState?
}

extension RemoteDeviceBackend {
    func screenState(of device: DeviceSummary) async -> DeviceScreenState? { nil }
}

/// A remote client and what it is showing, for the Mac's device list.
public struct RemoteClientActivity: Equatable, Sendable {
    public let clientID: String
    public let clientName: String
    /// Every device the client shows, in its order; several when it shows them at once.
    public let deviceIDs: [String]

    /// The first device the client shows.
    public var deviceID: String? { deviceIDs.first }

    public init(clientID: String, clientName: String, deviceIDs: [String]) {
        self.clientID = clientID
        self.clientName = clientName
        self.deviceIDs = deviceIDs
    }
}

/// Serves authenticated remote clients: device lists, live video from the shared screen feeds,
/// input, rotation, screenshots and sound. A client shows one device, or any number at once.
@MainActor
public final class RemoteGateway {
    /// Upper bound for video frames per second; static screens send nothing.
    nonisolated static let maximumFramesPerSecond = 60.0

    /// Called whenever a client connects, disconnects, opens or closes a device.
    public var onActivityChange: (([RemoteClientActivity]) -> Void)?
    public private(set) var activity: [RemoteClientActivity] = []

    private let backend: any RemoteDeviceBackend
    private var sessions: [UUID: RemoteClientSession] = [:]
    private(set) var devices: [DeviceSummary]?
    private var watch: Task<Void, Never>?
    private var deviceWaiters: [CheckedContinuation<Void, Never>] = []
    /// One boot per device, shared by every client that asks for it.
    private var starting: [String: Task<String, Error>] = [:]
    /// Agents operating devices, by device ID, which clients see on their device lists.
    private var occupants: [String: DeviceOccupant] = [:]
    /// Lock screens and displays, by device ID, which clients see on their device lists and
    /// over the pictures of devices whose display is off.
    private var screenStates: [String: DeviceScreenState] = [:]
    private var screenWatch: Task<Void, Never>?
    /// Reads of `screenStates` in the order they started; an older one never replaces a newer one.
    private var screenReads = 0
    private var lastScreenRead = 0
    /// How often screen states are read while any client is connected.
    private let screenStateInterval: Duration
    /// How long a started device may take to appear ready in discovery.
    var readyTimeout: Duration = .seconds(30)

    /// Serves `server`'s connections from the shared device hub and screen feeds. `prepare`
    /// runs before listing or opening devices, to make sure the daemon is up.
    public convenience init(server: RemoteServer, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.init(server: server, backend: FeedRemoteBackend(prepare: prepare))
    }

    init(server: RemoteServer, backend: any RemoteDeviceBackend, screenStateInterval: Duration = .seconds(1)) {
        self.backend = backend
        self.screenStateInterval = screenStateInterval
        server.features = [RemoteFeature.multiview, RemoteFeature.audio, RemoteFeature.thumbnails]
        server.onConnection = { [weak self, weak server] connection in
            guard let self else { connection.connection.cancel(); return }
            self.serve(connection) { [weak server] in server?.sessionEnded(clientID: connection.client.id, overUSB: connection.overUSB) }
        }
        server.onClientRemoved = { [weak self] id in self?.disconnect(clientID: id) }
    }

    /// Ends every session, for example when remote access is turned off.
    public func disconnectAll() {
        for session in sessions.values { session.end(reason: nil) }
    }

    /// Stops showing `deviceID` to every remote client, such as when the Mac takes the device back.
    public func closeDevice(_ deviceID: String, reason: String) {
        for session in sessions.values where session.deviceIDs.contains(deviceID) {
            session.closeDevice(deviceID, reason: reason)
        }
    }

    /// Shows which agent operates each device, keyed by device ID, on every client's device list.
    public func setOccupants(_ occupants: [String: DeviceOccupant]) {
        guard occupants != self.occupants else { return }
        self.occupants = occupants
        guard let list = listedDevices else { return }
        for session in sessions.values { session.devicesChanged(list) }
    }

    func disconnect(clientID: String) {
        for session in sessions.values where session.client.id == clientID {
            session.end(reason: L("This device was removed on the Mac"))
        }
    }

    private func serve(_ connection: RemoteServerConnection, onEnd: @escaping @MainActor () -> Void) {
        let session = RemoteClientSession(client: connection.client, connection: connection.connection,
                                          overUSB: connection.overUSB, gateway: self)
        sessions[session.id] = session
        startWatchingDevices()
        publishActivity()
        Task {
            await session.run()
            sessions[session.id] = nil
            onEnd()
            if sessions.isEmpty { stopWatchingDevices() }
            publishActivity()
        }
    }

    func publishActivity() {
        let next = sessions.values.map {
            RemoteClientActivity(clientID: $0.client.id, clientName: $0.client.name, deviceIDs: $0.deviceIDs)
        }.sorted { ($0.clientName, $0.clientID) < ($1.clientName, $1.clientID) }
        guard next != activity else { return }
        activity = next
        onActivityChange?(next)
    }

    func open(_ device: DeviceSummary) async throws -> any RemoteScreen {
        try await backend.open(device)
    }

    /// Boots the device and waits until discovery lists it as ready, so the client can open it at once.
    func start(_ device: DeviceSummary) async throws -> String {
        if let task = starting[device.id] { return try await task.value }
        let task = Task { [backend] in
            let readyID = try await backend.start(device)
            try await self.waitUntilReady(readyID)
            return readyID
        }
        starting[device.id] = task
        defer { starting[device.id] = nil }
        Diagnostics.record("remote.start", ["device": Diagnostics.deviceID(device.udid)])
        return try await task.value
    }

    private func waitUntilReady(_ deviceID: String) async throws {
        let deadline = ContinuousClock.now + readyTimeout
        while devices?.contains(where: { $0.id == deviceID && $0.isReady }) != true {
            guard ContinuousClock.now < deadline else {
                throw DeviceHubError.deviceNotReady(L("The simulator started, but the Mac has not recognized it yet. Open it from the device list in a moment."))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: Devices

    /// One discovery subscription serves every client while any is connected.
    private func startWatchingDevices() {
        guard watch == nil else { return }
        screenWatch = Task { [weak self] in
            while !Task.isCancelled {
                await self?.readScreenStates()
                guard let interval = self?.screenStateInterval else { return }
                try? await Task.sleep(for: interval)
            }
        }
        watch = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let updates = try await self?.backend.deviceUpdates() else { return }
                    for await update in updates {
                        self?.publish(update)
                    }
                } catch {
                    Diagnostics.record("remote.devices.failed", ["error": String(describing: error)])
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stopWatchingDevices() {
        watch?.cancel()
        watch = nil
        screenWatch?.cancel()
        screenWatch = nil
        screenStates = [:]
        devices = nil
    }

    /// Reads every ready Android device, which costs one quick ADB call, and any other device a
    /// client shows, whose session already reads its lock. Clients see the list again on a change.
    func readScreenStates() async {
        guard let devices else { return }
        screenReads += 1
        let read = screenReads
        let shown = Set(sessions.values.flatMap(\.deviceIDs))
        var states: [String: DeviceScreenState] = [:]
        for device in devices where device.isReady && (device.isAndroid || shown.contains(device.id)) {
            if let state = await backend.screenState(of: device) { states[device.id] = state }
        }
        // Discovery or a later read may have moved on while this one waited.
        guard read > lastScreenRead, self.devices != nil else { return }
        lastScreenRead = read
        let listedIDs = Set(self.devices?.map(\.id) ?? [])
        states = states.filter { listedIDs.contains($0.key) }
        guard states != screenStates else { return }
        screenStates = states
        guard let list = listedDevices else { return }
        for session in sessions.values { session.devicesChanged(list) }
    }

    /// Reads screen states soon after input that may turn a display on or off, rather than at
    /// the next regular read.
    func screenMayHaveChanged() {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            await self?.readScreenStates()
        }
    }

    private func publish(_ update: [DeviceSummary]) {
        devices = update
        for waiter in deviceWaiters { waiter.resume() }
        deviceWaiters.removeAll()
        let list = update.map(listed)
        for session in sessions.values { session.devicesChanged(list) }
    }

    /// The device list, waiting briefly for the first discovery update.
    func device(id: String) async -> DeviceSummary? {
        if devices == nil {
            let timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.resumeDeviceWaiters()
            }
            await withCheckedContinuation { deviceWaiters.append($0) }
            timeout.cancel()
        }
        return devices?.first { $0.id == id }
    }

    private func resumeDeviceWaiters() {
        for waiter in deviceWaiters { waiter.resume() }
        deviceWaiters.removeAll()
    }

    var listedDevices: [RemoteDevice]? { devices?.map(listed) }

    private func listed(_ device: DeviceSummary) -> RemoteDevice {
        RemoteDevice(device, occupant: occupants[device.id].map(RemoteOccupant.init), screen: screenStates[device.id])
    }
}

extension RemoteDevice {
    /// Shut down and hibernated simulators and stopped Android emulators are listed so a remote
    /// client can start them.
    init(_ device: DeviceSummary, occupant: RemoteOccupant? = nil, screen: DeviceScreenState? = nil) {
        let locked: Bool? = switch screen?.lock {
        case .locked: true
        case .unlocked: false
        case .unknown, nil: nil
        }
        self.init(id: device.id, name: device.name, platform: device.isAndroid ? .android : .ios,
                  connection: device.connection, state: device.state.rawValue, productType: device.productType,
                  osVersion: device.productVersion, error: device.error,
                  canStart: device.canStartSimulator || device.isHibernated || device.stoppedAVDName != nil,
                  occupant: occupant, locked: locked, screenOff: screen?.displayOn.map { !$0 })
    }
}

extension RemoteOccupant {
    init(_ occupant: DeviceOccupant) {
        self.init(name: occupant.name, detail: occupant.detail, since: occupant.since, lastActive: occupant.lastActive,
                  expires: occupant.expires, brand: occupant.brand.map {
                      Brand(mark: $0.mark?.rawValue, background: $0.background, foreground: $0.foreground,
                            darkBackground: $0.darkBackground, darkForeground: $0.darkForeground)
                  })
    }
}

// MARK: - Client session

/// How large a client draws a shown device, which sizes the device's encoder.
private enum RemotePaneSize: Equatable {
    /// One of `panes` devices drawn large, which share the client's screen and link.
    case large(panes: Int)
    /// A small window beside them.
    case thumbnail
}

/// One device a client shows, with its own encoder, key frames and latency.
@MainActor
private final class RemotePane {
    let deviceID: String
    /// Tags the device's video and audio packets; `nil` for a device opened with `open`.
    let stream: UInt8?
    var screen: (any RemoteScreen)?
    var opening: Task<Void, Never>?
    var pump: Task<Void, Never>?
    /// What the running encoder was sized for.
    var pumpSize: RemotePaneSize?
    let keyFrameState = KeyFrameFlag()
    let encodeLatency = AtomicDouble()
    var wakeSignal: FrameWakeSignal?

    init(deviceID: String, stream: UInt8?) {
        self.deviceID = deviceID
        self.stream = stream
    }

    func requestKeyFrame() {
        keyFrameState.request()
        wakeSignal?.wake()
    }
}

@MainActor
final class RemoteClientSession {
    let id = UUID()
    let client: RemoteClientRecord
    private let connection: RemoteMessageConnection
    private let outbox: RemoteOutbox
    private let overUSB: Bool
    private unowned let gateway: RemoteGateway
    private var subscribed = false
    /// Shown devices, in the client's order.
    private var panes: [RemotePane] = []
    /// The device input goes to; the first pane when unset or gone.
    private var focusedID: String?
    /// Shown devices the client draws small.
    private var thumbnailIDs: Set<String> = []
    private var lastStream: UInt8 = 0
    /// The client's finger, in native coordinates, on the screen it went down on, so it can be
    /// lifted when that screen goes away or input moves to another device.
    private var heldTouch: (screen: any RemoteScreen, point: CGPoint)?
    /// Presses and pasted text run one at a time, in the order they arrived.
    private var inputs: Task<Void, Never>?
    /// Boots this client asked for, so each is answered once.
    private var starts: Set<String> = []
    /// The device whose sound is forwarded.
    private var audio: (deviceID: String, task: Task<Void, Never>)?
    private var ended = false

    var deviceIDs: [String] { panes.map(\.deviceID) }
    private var focused: RemotePane? { panes.first { $0.deviceID == focusedID } ?? panes.first }
    /// The focused device's screen, which input goes to.
    private var screen: (any RemoteScreen)? { focused?.screen }

    init(client: RemoteClientRecord, connection: RemoteMessageConnection, overUSB: Bool = false, gateway: RemoteGateway) {
        self.client = client
        self.connection = connection
        self.overUSB = overUSB
        outbox = RemoteOutbox(connection: connection)
        self.gateway = gateway
    }

    func run() async {
        Diagnostics.record("remote.session.start", ["client": String(client.id.prefix(8))])
        do {
            while !ended {
                guard case .json(let data) = try await connection.receive() else {
                    throw RemoteError.protocolViolation(L("the client must not send binary data"))
                }
                try handle(RemoteCoding.decode(ClientMessage.self, from: data))
            }
        } catch {
            if !ended, case RemoteError.protocolViolation = error {
                send(.error(String(describing: error), fatal: true))
            }
        }
        end(reason: nil)
        Diagnostics.record("remote.session.end", ["client": String(client.id.prefix(8))])
    }

    func end(reason: String?) {
        guard !ended else { return }
        stopAudio(notify: false)
        closeAll(notify: false)
        ended = true
        let connection = connection, outbox = outbox
        guard let reason else {
            outbox.finish()
            connection.cancel()
            return
        }
        // Tell the client why, after what is already queued, before closing.
        Task {
            try? await outbox.send(json: ServerMessage.error(reason, fatal: true))
            outbox.finish()
            connection.cancel()
        }
    }

    func closeDevice(_ deviceID: String, reason: String) {
        guard let pane = panes.first(where: { $0.deviceID == deviceID }) else { return }
        close(pane, reason: reason, notify: true)
    }

    func devicesChanged(_ devices: [RemoteDevice]) {
        guard subscribed, !ended else { return }
        send(.devices(devices))
        // A device that went away or stopped being ready closes for this client.
        for pane in panes {
            guard let screen = pane.screen, !devices.contains(where: { $0.id == screen.device.id && $0.isReady }) else {
                continue
            }
            close(pane, reason: L("\(screen.device.name) disconnected"), notify: true)
        }
    }

    private func handle(_ message: ClientMessage) throws {
        switch message {
        case .hello, .pair:
            throw RemoteError.protocolViolation(L("the session has already completed its handshake"))
        case .subscribeDevices:
            subscribed = true
            if let devices = gateway.listedDevices { send(.devices(devices)) }
        case .start(let deviceID):
            start(deviceID)
        case .open(let deviceID):
            open(deviceID)
        case .show(let deviceIDs):
            show(deviceIDs)
        case .focus(let deviceID):
            focus(deviceID)
        case .thumbnails(let deviceIDs):
            thumbnailIDs = Set(deviceIDs)
            resizeEncoders()
        case .audio(let deviceID):
            forwardAudio(of: deviceID)
        case .close:
            closeAll(notify: true)
        case let .touch(phase, x, y):
            touch(phase.touchPhase, x: x, y: y)
        case .press(let name):
            guard let screen else { return }
            guard let button = HardwareButton(rawValue: name), screen.capabilities.buttons.contains(name) else {
                send(.notice(L("Unsupported button: \(name)")))
                return
            }
            runInput(on: screen) { [gateway] in
                try await $0.press(button)
                gateway.screenMayHaveChanged()
            }
        case .wake:
            guard let screen else { return }
            guard screen.capabilities.wake else { send(.notice(L("This device's screen cannot be woken remotely"))); return }
            runInput(on: screen) { [gateway] in
                try await $0.wake()
                gateway.screenMayHaveChanged()
            }
        case .text(let text):
            type(text)
        case .paste(let text):
            guard let screen, keyboardAllowed(on: screen) else { return }
            runInput(on: screen) { try await $0.typeText(text) }
        case .readClipboard:
            guard let screen else { return }
            runInput(on: screen) { [weak self] screen in
                let text = String(try await screen.clipboardText().prefix(remoteClipboardLimit))
                self?.send(.clipboard(deviceID: screen.device.id, text: text))
            }
        case .key(let key):
            guard let screen, keyboardAllowed(on: screen) else { return }
            screen.enqueueKeystroke(DeviceKeystroke(key.editingKey))
        case .rotate(let rotation):
            guard let screen else { return }
            guard screen.capabilities.canRotate else { send(.notice(L("This device cannot be rotated"))); return }
            let direction: DeviceRotationDirection = rotation == .left ? .left : .right
            releaseTouch()
            runInput(on: screen) { try await $0.rotate(direction) }
        case .screenshot:
            guard let screen else { return }
            runInput(on: screen) { [weak self] screen in
                let image = try await screen.screenshot()
                guard let png = ImageEncoding.png(image) else { throw DeviceHubError.serviceFailed(L("The PNG could not be encoded")) }
                self?.send(binary: RemoteScreenshot(png: png).encoded())
            }
        case .keyframe:
            for pane in panes { pane.requestKeyFrame() }
        case .ping(let sentAt):
            send(.pong(sentAt: sentAt, encodeMs: focused?.encodeLatency.value))
        }
    }

    // MARK: Starting

    private func start(_ deviceID: String) {
        guard !starts.contains(deviceID) else { return }
        starts.insert(deviceID)
        Task { [weak self] in
            guard let self else { return }
            defer { starts.remove(deviceID) }
            do {
                guard let device = await gateway.device(id: deviceID) else {
                    throw DeviceHubError.deviceNotReady(L("The Mac no longer has this device"))
                }
                if device.isReady {
                    send(.started(deviceID: deviceID, readyID: deviceID))
                    return
                }
                guard device.canStartSimulator || device.isHibernated || device.stoppedAVDName != nil else {
                    throw DeviceHubError.deviceNotReady(L("Only simulators that are not running on the Mac can be started remotely"))
                }
                let readyID = try await gateway.start(device)
                guard !ended else { return }
                send(.started(deviceID: deviceID, readyID: readyID))
            } catch {
                guard !ended else { return }
                send(.startFailed(deviceID: deviceID, reason: String(describing: error)))
            }
        }
    }

    // MARK: Opening

    /// Shows one device in place of everything shown before. Its packets carry no stream.
    private func open(_ deviceID: String) {
        if panes.count == 1, let pane = panes.first, pane.deviceID == deviceID, pane.stream == nil {
            // Already showing or opening it; a shown device starts over with a key frame.
            if pane.screen != nil {
                sendOpened(pane)
                pane.requestKeyFrame()
            }
            return
        }
        closeAll(notify: false)
        panes = [makePane(deviceID, stream: nil)]
        focusedID = deviceID
        gateway.publishActivity()
    }

    /// Shows exactly `deviceIDs`, keeping devices already shown, so they go on without a new key frame.
    private func show(_ deviceIDs: [String]) {
        // Devices opened with `open` carry no stream and are opened again with one.
        for pane in panes where !deviceIDs.contains(pane.deviceID) || pane.stream == nil {
            close(pane, reason: nil, notify: false)
        }
        panes = deviceIDs.map { id in panes.first { $0.deviceID == id } ?? makePane(id, stream: allocateStream()) }
        if !(focusedID.map(deviceIDs.contains) ?? false) { focus(deviceIDs.first) }
        resizeEncoders()
        gateway.publishActivity()
    }

    /// Encoders are sized for how many devices share the iPhone's screen and link, and for
    /// which of them it draws small.
    private func resizeEncoders() {
        for pane in panes where pane.screen != nil && pane.pumpSize != size(of: pane) { startPump(pane) }
    }

    private func size(of pane: RemotePane) -> RemotePaneSize {
        // A device opened with `open` is shown alone.
        let isThumbnail = { (pane: RemotePane) in pane.stream != nil && self.thumbnailIDs.contains(pane.deviceID) }
        if isThumbnail(pane) { return .thumbnail }
        // Small windows take little of the link, so the devices drawn large share it as if alone.
        return .large(panes: panes.filter { !isThumbnail($0) }.count)
    }

    private func focus(_ deviceID: String?) {
        guard focusedID != deviceID else { return }
        if let deviceID, !panes.contains(where: { $0.deviceID == deviceID }) { return }
        releaseTouch()
        focusedID = deviceID
    }

    private func allocateStream() -> UInt8 {
        let used = Set(panes.compactMap(\.stream))
        repeat { lastStream &+= 1 } while used.contains(lastStream)
        return lastStream
    }

    private func makePane(_ deviceID: String, stream: UInt8?) -> RemotePane {
        let pane = RemotePane(deviceID: deviceID, stream: stream)
        pane.opening = Task { [weak self, weak pane] in
            guard let self, let pane else { return }
            do {
                guard let device = await gateway.device(id: deviceID), device.isReady else {
                    throw DeviceHubError.deviceNotReady(L("The device is unavailable or not ready yet"))
                }
                try Task.checkCancellation()
                let screen = try await gateway.open(device)
                guard !Task.isCancelled, !ended, isShowing(pane) else {
                    screen.close()
                    return
                }
                pane.opening = nil
                attach(screen, to: pane)
            } catch {
                guard !Task.isCancelled, !ended, isShowing(pane) else { return }
                pane.opening = nil
                close(pane, reason: String(describing: error), notify: true)
            }
        }
        return pane
    }

    private func isShowing(_ pane: RemotePane) -> Bool {
        panes.contains { $0 === pane }
    }

    private func isShowing(_ screen: any RemoteScreen) -> Bool {
        panes.contains { $0.screen === screen }
    }

    private func attach(_ screen: any RemoteScreen, to pane: RemotePane) {
        pane.screen = screen
        pane.wakeSignal = screen.makeVideoFrameSource()?.signal ?? FrameWakeSignal()
        screen.onEvent = { [weak self, weak pane, weak screen] event in
            guard let self, let pane, let screen, pane.screen === screen else { return }
            switch event {
            case .streamChanged: pane.requestKeyFrame()
            case .notice(let message):
                // With several devices shown, say which one the message is about.
                self.send(.notice(self.panes.count > 1 ? L("\(screen.device.name): \(message)") : message))
            case .ended(let reason): self.close(pane, reason: reason ?? L("The device screen has ended"), notify: true)
            }
        }
        sendOpened(pane)
        startPump(pane)
        gateway.publishActivity()
        Diagnostics.record("remote.open", ["client": String(client.id.prefix(8)), "device": Diagnostics.deviceID(screen.device.udid),
                                           "panes": String(panes.count)])
    }

    /// Starts the pane's encoder, replacing a running one after it has stopped.
    private func startPump(_ pane: RemotePane) {
        guard let screen = pane.screen, let wakeSignal = pane.wakeSignal else { return }
        let previous = pane.pump
        previous?.cancel()
        let size = size(of: pane)
        pane.pumpSize = size
        pane.keyFrameState.request()
        pane.encodeLatency.set(nil)
        let videoSource = screen.makeVideoFrameSource()
        let configuration = switch size {
        case .large(let panes): H264FrameEncoder.Configuration.remote(overUSB: overUSB, panes: panes)
        case .thumbnail: H264FrameEncoder.Configuration.remoteThumbnail(overUSB: overUSB)
        }
        let outbox = outbox, stream = pane.stream
        let keyFrameState = pane.keyFrameState, encodeLatency = pane.encodeLatency
        pane.pump = Task.detached(priority: .high) { [weak self, weak screen] in
            // Two encoders waiting on one wake signal would strand one of them.
            await previous?.value
            guard let screen, !Task.isCancelled else { return }
            await Self.streamVideo(from: screen, videoSource: videoSource, wakeSignal: wakeSignal,
                                   outbox: outbox, configuration: configuration, stream: stream,
                                   keyFrameState: keyFrameState, encodeLatency: encodeLatency,
                                   onEncodeError: { [weak self] message in
                                       Task { @MainActor in self?.send(.notice(message)) }
                                   })
        }
    }

    private func sendOpened(_ pane: RemotePane) {
        guard let screen = pane.screen else { return }
        let size = screen.uprightSize
        send(.opened(deviceID: screen.device.id, width: size?.width ?? 0, height: size?.height ?? 0,
                     capabilities: screen.capabilities, stream: pane.stream.map(Int.init)))
    }

    private func closeAll(notify: Bool) {
        for pane in panes { close(pane, reason: nil, notify: notify) }
    }

    private func close(_ pane: RemotePane, reason: String?, notify: Bool) {
        panes.removeAll { $0 === pane }
        pane.opening?.cancel()
        pane.opening = nil
        pane.pump?.cancel()
        pane.pump = nil
        pane.encodeLatency.set(nil)
        pane.wakeSignal?.finish()
        pane.wakeSignal = nil
        if let screen = pane.screen {
            if heldTouch?.screen === screen { releaseTouch() }
            screen.onEvent = nil
            screen.close()
            pane.screen = nil
        }
        if focusedID == pane.deviceID { focusedID = panes.first?.deviceID }
        if audio?.deviceID == pane.deviceID { stopAudio(notify: notify) }
        if notify, !ended { send(.closed(deviceID: pane.deviceID, reason: reason)) }
        gateway.publishActivity()
    }

    // MARK: Audio

    /// Forwards one shown device's sound, in place of any forwarded before; `nil` stops it.
    private func forwardAudio(of deviceID: String?) {
        guard audio?.deviceID != deviceID else { return }
        stopAudio(notify: false)
        guard let deviceID else { return }
        guard let pane = panes.first(where: { $0.deviceID == deviceID }), let screen = pane.screen else {
            send(.audio(deviceID: deviceID, playing: false, reason: L("The device screen is not open yet")))
            return
        }
        guard screen.capabilities.audio else {
            send(.audio(deviceID: deviceID, playing: false, reason: L("Sound cannot be forwarded from this device")))
            return
        }
        let packets = screen.audio()
        let outbox = outbox, stream = pane.stream ?? 0
        let task = Task { [weak self] in
            var playing = false
            var clock = AudioClock()
            do {
                for try await packet in packets {
                    if !playing {
                        playing = true
                        self?.send(.audio(deviceID: deviceID, playing: true, reason: nil))
                    }
                    let timestamp = packet.isConfiguration ? AudioClock.now : clock.timestamp(packet.presentationTime)
                    outbox.post(.binary(RemoteAudioPacket(stream: stream, config: packet.isConfiguration,
                                                          timestamp: timestamp, payload: packet.data).encoded()))
                }
                guard !Task.isCancelled else { return }
                self?.audioEnded(deviceID, reason: L("Sound from the device stopped"))
            } catch {
                guard !Task.isCancelled else { return }
                self?.audioEnded(deviceID, reason: Self.audioFailure(error))
            }
        }
        audio = (deviceID, task)
        Diagnostics.record("remote.audio", ["client": String(client.id.prefix(8)), "device": Diagnostics.deviceID(screen.device.udid)])
    }

    private func audioEnded(_ deviceID: String, reason: String) {
        guard audio?.deviceID == deviceID else { return }
        audio = nil
        if !ended { send(.audio(deviceID: deviceID, playing: false, reason: reason)) }
    }

    private func stopAudio(notify: Bool) {
        guard let audio else { return }
        self.audio = nil
        audio.task.cancel()
        if notify, !ended { send(.audio(deviceID: audio.deviceID, playing: false, reason: nil)) }
    }

    nonisolated static func audioFailure(_ error: Error) -> String {
        switch error {
        case DeviceHubError.daemon(code: "androidAudioUnsupported", message: _): L("Forwarding sound requires Android 11 or later")
        case DeviceHubError.daemon(code: "androidAudioUnavailable", message: _): L("The device could not capture sound. Unlock it and try again")
        case DeviceHubError.capabilityUnavailable: L("Sound cannot be forwarded from this device")
        default: L("Sound forwarding stopped: \(String(describing: error))")
        }
    }

    // MARK: Video

    /// Event-driven, off-main-actor 2-stage video pipeline: encodes frame N+1 while frame N is
    /// being transmitted, drops stale frames before encoding (never corrupting P-frame chains),
    /// and adapts encoder bitrate smoothly to measured link throughput.
    private nonisolated static func streamVideo(from screen: any RemoteScreen,
                                                videoSource: RemoteVideoFrameSource?,
                                                wakeSignal: FrameWakeSignal,
                                                outbox: RemoteOutbox,
                                                configuration: H264FrameEncoder.Configuration,
                                                stream: UInt8?,
                                                keyFrameState: KeyFrameFlag,
                                                encodeLatency: AtomicDouble,
                                                onEncodeError: @escaping @Sendable (String) -> Void) async {
        let encoder = H264FrameEncoder(configuration: configuration)
        let handoff = SinglePacketHandoff()
        let senderTask = Task.detached(priority: .high) {
            var ewmaMs = 0.0
            var bitRateScale = 1.0
            while let payload = await handoff.take() {
                let sendStarted = ContinuousClock.now
                do {
                    try await outbox.send(.binary(payload))
                } catch {
                    Diagnostics.record("remote.video.send.failed", ["error": String(describing: error)])
                    handoff.fail()
                    return
                }
                let ms = (ContinuousClock.now - sendStarted).seconds * 1000.0
                ewmaMs = ewmaMs == 0 ? ms : ewmaMs * 0.75 + ms * 0.25
                if ms > 15.0 {
                    bitRateScale = max(0.2, bitRateScale * 0.75)
                    await encoder.setBitRateScale(bitRateScale)
                } else if ewmaMs > 10.0 {
                    bitRateScale = max(0.2, bitRateScale * 0.90)
                    await encoder.setBitRateScale(bitRateScale)
                } else if ewmaMs < 4.0 && bitRateScale < 1.0 {
                    bitRateScale = min(1.0, bitRateScale * 1.05)
                    await encoder.setBitRateScale(bitRateScale)
                }
            }
        }
        defer {
            handoff.finish()
            senderTask.cancel()
        }

        var last: (frame: AnyObject, rotation: DeviceOrientation)?
        var failures = 0
        // Many devices shown at once are encoded at a lower frame rate; one alone sends a new
        // frame as soon as it arrives.
        let frameInterval: Duration = .seconds(1 / min(Double(max(1, configuration.expectedFrameRate)),
                                                        RemoteGateway.maximumFramesPerSecond))
        let pollInterval: Duration = videoSource != nil ? .milliseconds(50) : frameInterval
        let minEventFrameInterval: Duration = configuration.expectedFrameRate < 60 ? frameInterval : .milliseconds(8)
        var lastEncodeStarted: ContinuousClock.Instant?

        while !Task.isCancelled && !handoff.hasFailed {
            // Wait for the 1-slot handoff before sampling the latest frame so any frames that
            // arrived while the link was busy are skipped cleanly before encoding.
            guard await handoff.waitForSpace() else { return }
            guard !Task.isCancelled && !handoff.hasFailed else { return }

            let sample: (frame: VideoFrameSource, rotation: DeviceOrientation)?
            if let videoSource {
                sample = videoSource.latest()
            } else {
                sample = await MainActor.run {
                    screen.latestFrame().map { ($0, screen.frameRotation) }
                }
            }

            if let (frame, rotation) = sample {
                let object = frame.object
                let changed = last.map { $0.frame !== object || $0.rotation != rotation } ?? true
                if changed || keyFrameState.isRequested {
                    if let lastEncodeStarted, videoSource != nil {
                        let elapsed = ContinuousClock.now - lastEncodeStarted
                        if elapsed < minEventFrameInterval {
                            try? await Task.sleep(for: minEventFrameInterval - elapsed)
                            guard !Task.isCancelled && !handoff.hasFailed else { return }
                        }
                    }
                    let key = keyFrameState.consume()
                    // Holding the frame keeps a decoder from reusing its buffer for the next one.
                    last = (object, rotation)
                    lastEncodeStarted = .now
                    let encodeStarted = ContinuousClock.now
                    do {
                        if let encoded = try await encoder.encode(frame, rotation: rotation, forceKey: key) {
                            encodeLatency.set((ContinuousClock.now - encodeStarted).seconds * 1000.0)
                            failures = 0
                            guard !Task.isCancelled && !handoff.hasFailed else { return }
                            let packet = RemoteVideoPacket(key: encoded.key, width: encoded.width, height: encoded.height,
                                                           timestamp: encoded.timestamp, parameterSets: encoded.parameterSets,
                                                           nalUnits: encoded.avcc, stream: stream)
                            guard await handoff.put(packet.encoded()) else { return }
                            continue
                        } else if key {
                            keyFrameState.request()
                        }
                    } catch {
                        failures += 1
                        keyFrameState.request()
                        if failures == 3 {
                            Diagnostics.record("remote.video.encode.failed", ["error": String(describing: error)])
                            onEncodeError(L("Video encoding failed: \(String(describing: error))"))
                        }
                    }
                }
            }
            await wakeSignal.wait(timeout: pollInterval)
        }
    }

    // MARK: Input

    private func touch(_ phase: TouchPhase, x: Double, y: Double) {
        guard let screen, !screen.isChangingGeometry else { return }
        let point = screen.previewOrientation.nativePoint(CGPoint(x: x, y: y))
        switch phase {
        case .began:
            releaseTouch()
            heldTouch = (screen, point)
            screen.touch(.began, x: point.x, y: point.y)
        case .moved:
            guard heldTouch?.screen === screen else { return }
            heldTouch = (screen, point)
            screen.touch(.moved, x: point.x, y: point.y)
        case .ended:
            guard heldTouch?.screen === screen else { return }
            heldTouch = nil
            screen.touch(.ended, x: point.x, y: point.y)
        }
    }

    private func releaseTouch() {
        guard let held = heldTouch else { return }
        heldTouch = nil
        held.screen.touch(.ended, x: held.point.x, y: held.point.y)
    }

    private func keyboardAllowed(on screen: any RemoteScreen) -> Bool {
        guard screen.capabilities.keyboard else {
            send(.notice(screen.capabilities.keyboardUnavailableReason ?? L("This device does not support keyboard input")))
            return false
        }
        return true
    }

    private func type(_ text: String) {
        guard let screen, !text.isEmpty, keyboardAllowed(on: screen) else { return }
        let keys = text.compactMap(DeviceKeystroke.init(character:))
        if keys.count == text.count {
            // US-keyboard text shares the touch queue, so it lands after the tap that focused the field.
            keys.forEach(screen.enqueueKeystroke)
        } else {
            runInput(on: screen) { try await $0.typeText(text) }
        }
    }

    private func runInput(on screen: any RemoteScreen, _ action: @escaping @MainActor (any RemoteScreen) async throws -> Void) {
        let previous = inputs
        inputs = Task { [weak self] in
            await previous?.value
            guard let self, self.isShowing(screen) else { return }
            do { try await action(screen) }
            catch { if self.isShowing(screen) { self.send(.notice(String(describing: error))) } }
        }
    }

    // MARK: Sending

    /// Queued behind earlier messages and video, so the client sees them in order.
    private func send(_ message: ServerMessage) {
        outbox.post(json: message)
    }

    private func send(binary: Data) {
        outbox.post(.binary(binary))
    }
}

extension RemoteTouchPhase {
    var touchPhase: TouchPhase {
        switch self {
        case .began: .began
        case .moved: .moved
        case .ended: .ended
        }
    }
}

extension RemoteEditingKey {
    var editingKey: DeviceKeystroke.EditingKey {
        switch self {
        case .enter: .enter
        case .backspace: .backspace
        case .tab: .tab
        case .escape: .escape
        case .left: .left
        case .right: .right
        case .up: .up
        case .down: .down
        }
    }
}

/// Puts the device's audio timestamps on the clock of the video timestamps, the Mac's uptime in
/// microseconds, so a client can line sound up with the picture. Steady from the device's own
/// timing, and re-anchored when the two clocks drift apart.
struct AudioClock {
    static var now: UInt64 { UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000) }
    private var anchor: (mac: UInt64, device: UInt64)?

    mutating func timestamp(_ device: UInt64, now: UInt64 = AudioClock.now) -> UInt64 {
        if let anchor, device >= anchor.device {
            let mapped = anchor.mac + (device - anchor.device)
            if mapped > now ? mapped - now < 250_000 : now - mapped < 250_000 { return mapped }
        }
        anchor = (now, device)
        return now
    }
}

extension VideoFrameSource {
    /// The frame's identity; a stream hands out a new object for each new frame.
    var object: AnyObject {
        switch self {
        case .pixels(let pixels): pixels
        case .image(let image): image
        }
    }
}

private final class AtomicDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Double?

    var value: Double? { lock.withLock { stored } }
    func set(_ next: Double?) { lock.withLock { stored = next } }
}

private final class KeyFrameFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = true

    var isRequested: Bool { lock.withLock { requested } }

    func request() { lock.withLock { requested = true } }

    func consume() -> Bool {
        lock.withLock {
            let value = requested
            requested = false
            return value
        }
    }
}

/// 1-slot asynchronous handoff between the H.264 encoder and the network sender: overlaps encoding
/// frame N+1 with transmitting frame N while bounding wire backlog to at most one waiting frame.
private final class SinglePacketHandoff: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Data?
    private var closed = false
    private var failed = false
    private var spaceWaiter: CheckedContinuation<Bool, Never>?
    private var takeWaiter: CheckedContinuation<Data?, Never>?

    var hasFailed: Bool { lock.withLock { failed } }

    func waitForSpace() async -> Bool {
        if let ready = lock.withLock({ () -> Bool? in
            if closed || failed { return false }
            if pending == nil { return true }
            return nil
        }) {
            return ready
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                let immediate: Bool? = lock.withLock {
                    if closed || failed || Task.isCancelled { return false }
                    if pending == nil { return true }
                    spaceWaiter = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            self.finish()
        }
    }

    func put(_ data: Data) async -> Bool {
        guard await waitForSpace() else { return false }
        var toDeliver: CheckedContinuation<Data?, Never>?
        let accepted = lock.withLock { () -> Bool in
            guard !closed, !failed else { return false }
            if let takeWaiter {
                self.takeWaiter = nil
                toDeliver = takeWaiter
                return true
            }
            pending = data
            return true
        }
        toDeliver?.resume(returning: data)
        return accepted
    }

    func take() async -> Data? {
        var spaceToResume: CheckedContinuation<Bool, Never>?
        if let immediate = lock.withLock({ () -> Data? in
            guard let data = pending else { return nil }
            pending = nil
            spaceToResume = spaceWaiter
            spaceWaiter = nil
            return data
        }) {
            spaceToResume?.resume(returning: true)
            return immediate
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                var spaceToWake: CheckedContinuation<Bool, Never>?
                enum Decision { case data(Data), done, wait }
                let decision: Decision = lock.withLock {
                    if let data = pending {
                        pending = nil
                        spaceToWake = spaceWaiter
                        spaceWaiter = nil
                        return .data(data)
                    }
                    if closed || failed || Task.isCancelled { return .done }
                    takeWaiter = continuation
                    return .wait
                }
                spaceToWake?.resume(returning: true)
                switch decision {
                case .data(let data): continuation.resume(returning: data)
                case .done: continuation.resume(returning: nil)
                case .wait: break
                }
            }
        } onCancel: {
            self.finish()
        }
    }

    func fail() {
        let (space, take) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, CheckedContinuation<Data?, Never>?) in
            failed = true
            closed = true
            pending = nil
            let s = spaceWaiter, t = takeWaiter
            spaceWaiter = nil
            takeWaiter = nil
            return (s, t)
        }
        space?.resume(returning: false)
        take?.resume(returning: nil)
    }

    func finish() {
        let (space, take) = lock.withLock { () -> (CheckedContinuation<Bool, Never>?, CheckedContinuation<Data?, Never>?) in
            closed = true
            pending = nil
            let s = spaceWaiter, t = takeWaiter
            spaceWaiter = nil
            takeWaiter = nil
            return (s, t)
        }
        space?.resume(returning: false)
        take?.resume(returning: nil)
    }
}

private extension Duration {
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
