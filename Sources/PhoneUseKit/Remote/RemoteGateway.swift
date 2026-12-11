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
    /// Native portrait coordinates, normalized.
    func touch(_ phase: TouchPhase, x: Double, y: Double)
    func enqueueKeystroke(_ key: DeviceKeystroke)
    func typeText(_ text: String) async throws
    func press(_ button: HardwareButton) async throws
    func rotate(_ direction: DeviceRotationDirection) async throws
    /// The upright screen.
    func screenshot() async throws -> CGImage
    func close()
}

/// Devices for remote clients: discovery and opening.
@MainActor
protocol RemoteDeviceBackend: AnyObject {
    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]>
    func open(_ device: DeviceSummary) async throws -> any RemoteScreen
}

/// A remote client and what it is showing, for the Mac's device list.
public struct RemoteClientActivity: Equatable, Sendable {
    public let clientID: String
    public let clientName: String
    public let deviceID: String?
}

/// Serves authenticated remote clients: device lists, live video from the shared screen feeds,
/// input, rotation and screenshots. Each client may show one device at a time.
@MainActor
public final class RemoteGateway {
    /// Upper bound for video frames per second; static screens send nothing.
    static let maximumFramesPerSecond = 60.0

    /// Called whenever a client connects, disconnects, opens or closes a device.
    public var onActivityChange: (([RemoteClientActivity]) -> Void)?
    public private(set) var activity: [RemoteClientActivity] = []

    private let backend: any RemoteDeviceBackend
    private var sessions: [UUID: RemoteClientSession] = [:]
    private(set) var devices: [DeviceSummary]?
    private var watch: Task<Void, Never>?
    private var deviceWaiters: [CheckedContinuation<Void, Never>] = []

    /// Serves `server`'s connections from the shared device hub and screen feeds. `prepare`
    /// runs before listing or opening devices, to make sure the daemon is up.
    public convenience init(server: RemoteServer, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.init(server: server, backend: FeedRemoteBackend(prepare: prepare))
    }

    init(server: RemoteServer, backend: any RemoteDeviceBackend) {
        self.backend = backend
        server.onConnection = { [weak self, weak server] connection in
            guard let self else { connection.connection.cancel(); return }
            self.serve(connection) { [weak server] in server?.sessionEnded(clientID: connection.client.id) }
        }
        server.onClientRemoved = { [weak self] id in self?.disconnect(clientID: id) }
    }

    /// Ends every session, for example when remote access is turned off.
    public func disconnectAll() {
        for session in sessions.values { session.end(reason: nil) }
    }

    /// Stops showing `deviceID` to every remote client, such as when the Mac takes the device back.
    public func closeDevice(_ deviceID: String, reason: String) {
        for session in sessions.values where session.deviceID == deviceID { session.closeDevice(reason: reason) }
    }

    func disconnect(clientID: String) {
        for session in sessions.values where session.client.id == clientID {
            session.end(reason: "这台 iPhone 已在 Mac 上被移除")
        }
    }

    private func serve(_ connection: RemoteServerConnection, onEnd: @escaping @MainActor () -> Void) {
        let session = RemoteClientSession(client: connection.client, connection: connection.connection, gateway: self)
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
            RemoteClientActivity(clientID: $0.client.id, clientName: $0.client.name, deviceID: $0.deviceID)
        }.sorted { ($0.clientName, $0.clientID) < ($1.clientName, $1.clientID) }
        guard next != activity else { return }
        activity = next
        onActivityChange?(next)
    }

    func open(_ device: DeviceSummary) async throws -> any RemoteScreen {
        try await backend.open(device)
    }

    // MARK: Devices

    /// One discovery subscription serves every client while any is connected.
    private func startWatchingDevices() {
        guard watch == nil else { return }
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
        devices = nil
    }

    private func publish(_ update: [DeviceSummary]) {
        devices = update
        for waiter in deviceWaiters { waiter.resume() }
        deviceWaiters.removeAll()
        let listed = update.compactMap(RemoteDevice.init)
        for session in sessions.values { session.devicesChanged(listed) }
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

    var listedDevices: [RemoteDevice]? { devices?.compactMap(RemoteDevice.init) }
}

extension RemoteDevice {
    /// Hibernated simulators are left out; a remote client cannot resume them.
    init?(_ device: DeviceSummary) {
        guard !device.isHibernated else { return nil }
        self.init(id: device.id, name: device.name, platform: device.isAndroid ? .android : .ios,
                  connection: device.connection, state: device.state.rawValue, productType: device.productType,
                  osVersion: device.productVersion, error: device.error)
    }
}

// MARK: - Client session

@MainActor
final class RemoteClientSession {
    let id = UUID()
    let client: RemoteClientRecord
    private let connection: RemoteMessageConnection
    private let outbox: RemoteOutbox
    private unowned let gateway: RemoteGateway
    private var subscribed = false
    private var screen: (any RemoteScreen)?
    private var opening: (deviceID: String, task: Task<Void, Never>)?
    private var pump: Task<Void, Never>?
    private var needsKeyFrame = true
    /// The client's finger, in native coordinates, so it can be lifted when the screen goes away.
    private var heldTouch: CGPoint?
    /// Presses and pasted text run one at a time, in the order they arrived.
    private var inputs: Task<Void, Never>?
    private var ended = false

    var deviceID: String? { screen?.device.id ?? opening?.deviceID }

    init(client: RemoteClientRecord, connection: RemoteMessageConnection, gateway: RemoteGateway) {
        self.client = client
        self.connection = connection
        outbox = RemoteOutbox(connection: connection)
        self.gateway = gateway
    }

    func run() async {
        Diagnostics.record("remote.session.start", ["client": String(client.id.prefix(8))])
        do {
            while !ended {
                guard case .json(let data) = try await connection.receive() else {
                    throw RemoteError.protocolViolation("客户端不应发送二进制数据")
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
        closeScreen(reason: nil, notify: false)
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

    func closeDevice(reason: String) {
        closeScreen(reason: reason, notify: true)
    }

    func devicesChanged(_ devices: [RemoteDevice]) {
        guard subscribed, !ended else { return }
        send(.devices(devices))
        // A device that went away or stopped being ready closes for this client.
        if let screen, !devices.contains(where: { $0.id == screen.device.id && $0.isReady }) {
            closeScreen(reason: "\(screen.device.name) 已断开", notify: true)
        }
    }

    private func handle(_ message: ClientMessage) throws {
        switch message {
        case .hello, .pair:
            throw RemoteError.protocolViolation("会话中不应再次握手")
        case .subscribeDevices:
            subscribed = true
            if let devices = gateway.listedDevices { send(.devices(devices)) }
        case .open(let deviceID):
            open(deviceID)
        case .close:
            if let deviceID { closeScreen(reason: nil, notify: true, deviceID: deviceID) }
        case let .touch(phase, x, y):
            touch(phase.touchPhase, x: x, y: y)
        case .press(let name):
            guard let screen else { return }
            guard let button = HardwareButton(rawValue: name), screen.capabilities.buttons.contains(name) else {
                send(.notice("不支持的按键：\(name)"))
                return
            }
            runInput(on: screen) { try await $0.press(button) }
        case .text(let text):
            type(text)
        case .key(let key):
            guard let screen, keyboardAllowed(on: screen) else { return }
            screen.enqueueKeystroke(DeviceKeystroke(key.editingKey))
        case .rotate(let rotation):
            guard let screen else { return }
            guard screen.capabilities.canRotate else { send(.notice("这台设备不能旋转")); return }
            let direction: DeviceRotationDirection = rotation == .left ? .left : .right
            releaseTouch()
            runInput(on: screen) { try await $0.rotate(direction) }
        case .screenshot:
            guard let screen else { return }
            runInput(on: screen) { [weak self] screen in
                let image = try await screen.screenshot()
                guard let png = ImageEncoding.png(image) else { throw DeviceHubError.serviceFailed("PNG 编码失败") }
                self?.send(binary: RemoteScreenshot(png: png).encoded())
            }
        case .keyframe:
            needsKeyFrame = true
        }
    }

    // MARK: Opening

    private func open(_ deviceID: String) {
        if self.deviceID == deviceID {
            // Already showing or opening it; a shown device starts over with a key frame.
            if screen != nil {
                sendOpened()
                needsKeyFrame = true
            }
            return
        }
        closeScreen(reason: nil, notify: false)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                guard let device = await gateway.device(id: deviceID), device.isReady else {
                    throw DeviceHubError.deviceNotReady("设备不可用，或尚未就绪")
                }
                try Task.checkCancellation()
                let screen = try await gateway.open(device)
                guard !Task.isCancelled, !ended, opening?.deviceID == deviceID else {
                    screen.close()
                    return
                }
                opening = nil
                attach(screen)
            } catch {
                guard !Task.isCancelled, !ended, opening?.deviceID == deviceID else { return }
                opening = nil
                gateway.publishActivity()
                send(.closed(deviceID: deviceID, reason: String(describing: error)))
            }
        }
        opening = (deviceID, task)
        gateway.publishActivity()
    }

    private func attach(_ screen: any RemoteScreen) {
        self.screen = screen
        needsKeyFrame = true
        screen.onEvent = { [weak self, weak screen] event in
            guard let self, let screen, self.screen === screen else { return }
            switch event {
            case .streamChanged: self.needsKeyFrame = true
            case .notice(let message): self.send(.notice(message))
            case .ended(let reason): self.closeScreen(reason: reason ?? "设备画面已结束", notify: true)
            }
        }
        sendOpened()
        gateway.publishActivity()
        Diagnostics.record("remote.open", ["client": String(client.id.prefix(8)), "device": Diagnostics.deviceID(screen.device.udid)])
        pump = Task { [weak self, weak screen] in
            guard let self, let screen else { return }
            await self.streamVideo(from: screen)
        }
    }

    private func sendOpened() {
        guard let screen else { return }
        let size = screen.uprightSize
        send(.opened(deviceID: screen.device.id, width: size?.width ?? 0, height: size?.height ?? 0,
                     capabilities: screen.capabilities))
    }

    private func closeScreen(reason: String?, notify: Bool, deviceID: String? = nil) {
        let closing = deviceID ?? self.deviceID
        opening?.task.cancel()
        opening = nil
        pump?.cancel()
        pump = nil
        if let screen {
            releaseTouch()
            screen.onEvent = nil
            screen.close()
            self.screen = nil
        }
        if notify, !ended, let closing { send(.closed(deviceID: closing, reason: reason)) }
        gateway.publishActivity()
    }

    // MARK: Video

    /// Encodes the feed's newest frame whenever it changes, upright, at most 60 times a second.
    /// One frame is in flight at a time, so a slow link drops frames instead of queueing them.
    private func streamVideo(from screen: any RemoteScreen) async {
        let encoder = H264FrameEncoder()
        var last: (frame: AnyObject, rotation: DeviceOrientation)?
        var failures = 0
        while !Task.isCancelled, self.screen === screen {
            let started = ContinuousClock.now
            if let frame = screen.latestFrame() {
                let rotation = screen.frameRotation
                let object = frame.object
                let changed = last.map { $0.frame !== object || $0.rotation != rotation } ?? true
                if changed || needsKeyFrame {
                    let key = needsKeyFrame
                    needsKeyFrame = false
                    // Holding the frame keeps a decoder from reusing its buffer for the next one.
                    last = (object, rotation)
                    do {
                        if let encoded = try await encoder.encode(frame, rotation: rotation, forceKey: key) {
                            failures = 0
                            guard !Task.isCancelled, self.screen === screen else { return }
                            let packet = RemoteVideoPacket(key: encoded.key, width: encoded.width, height: encoded.height,
                                                           timestamp: encoded.timestamp, parameterSets: encoded.parameterSets,
                                                           nalUnits: encoded.avcc)
                            // Waiting for the network keeps a single frame in flight.
                            try await outbox.send(.binary(packet.encoded()))
                        } else if key {
                            needsKeyFrame = true
                        }
                    } catch let error as RemoteError {
                        Diagnostics.record("remote.video.send.failed", ["error": String(describing: error)])
                        return
                    } catch {
                        failures += 1
                        needsKeyFrame = true
                        if failures == 3 {
                            Diagnostics.record("remote.video.encode.failed", ["error": String(describing: error)])
                            send(.notice("视频编码失败：\(error)"))
                        }
                    }
                }
            }
            let interval = Duration.seconds(1 / RemoteGateway.maximumFramesPerSecond)
            let remaining = interval - (ContinuousClock.now - started)
            do { try await Task.sleep(for: remaining > .zero ? remaining : .milliseconds(1)) } catch { return }
        }
    }

    // MARK: Input

    private func touch(_ phase: TouchPhase, x: Double, y: Double) {
        guard let screen, !screen.isChangingGeometry else { return }
        let point = screen.previewOrientation.nativePoint(CGPoint(x: x, y: y))
        switch phase {
        case .began:
            releaseTouch()
            heldTouch = point
            screen.touch(.began, x: point.x, y: point.y)
        case .moved:
            guard heldTouch != nil else { return }
            heldTouch = point
            screen.touch(.moved, x: point.x, y: point.y)
        case .ended:
            guard heldTouch != nil else { return }
            heldTouch = nil
            screen.touch(.ended, x: point.x, y: point.y)
        }
    }

    private func releaseTouch() {
        guard let point = heldTouch, let screen else { return }
        heldTouch = nil
        screen.touch(.ended, x: point.x, y: point.y)
    }

    private func keyboardAllowed(on screen: any RemoteScreen) -> Bool {
        guard screen.capabilities.keyboard else {
            send(.notice(screen.capabilities.keyboardUnavailableReason ?? "这台设备不支持键盘输入"))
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
            guard let self, self.screen === screen else { return }
            do { try await action(screen) }
            catch { if self.screen === screen { self.send(.notice(String(describing: error))) } }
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

extension VideoFrameSource {
    /// The frame's identity; a stream hands out a new object for each new frame.
    var object: AnyObject {
        switch self {
        case .pixels(let pixels): pixels
        case .image(let image): image
        }
    }
}
