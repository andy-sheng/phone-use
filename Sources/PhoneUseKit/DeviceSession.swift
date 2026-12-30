import CoreGraphics
import Foundation

public enum SimulatorGeometryChange: Sendable {
    case rotation(DeviceRotationDirection), posture(SimulatorPosture)
    /// A size of the device's choosing (see `DeviceScreenSize`), or nil for its own.
    case screenSize(DeviceScreenSize?)
}

/// A shared device facade backed by exactly one platform-specific control adapter.
///
/// Coordinates are normalized to the opened framebuffer (native portrait on physical iOS,
/// current displayed orientation on Simulator): (0, 0) is the
/// top-left corner and (1, 1) the bottom-right corner.
public final class DeviceSession: @unchecked Sendable {
    public let device: DeviceSummary
    private let initialDisplay: DisplayInfo
    public var display: DisplayInfo {
        if let android = connection as? AndroidDeviceConnection { return android.display }
        if let ios = connection as? IOSDeviceConnection { return ios.currentDisplay }
        guard let framebuffer = simulatorDisplay, let size = try? framebuffer.pixelSize() else { return initialDisplay }
        return DisplayInfo(pixelWidth: Double(size.width), pixelHeight: Double(size.height),
                           pointScale: initialDisplay.pointScale)
    }

    public var canFold: Bool { (connection as? SimulatorDeviceConnection)?.canFold == true }
    /// Physical iOS input and screenshots use native coordinates; this is the foreground interface
    /// orientation that maps them to the upright preview. Streams that already deliver upright
    /// frames report `presentsInterfaceOrientation` and are not rotated again.
    public var previewOrientation: DeviceOrientation {
        (connection as? IOSDeviceConnection)?.previewOrientation ?? .portrait
    }

    /// The bezel follows the selected panel, including a foldable simulator's mounting angle.
    public var frameOrientation: DeviceOrientation? {
        simulatorDisplay?.framebufferOrientation ?? (connection as? IOSDeviceConnection)?.previewOrientation
            ?? (connection as? AndroidDeviceConnection)?.display.androidFrameOrientation
    }

    /// Punch holes and notches the bezel draws over the upright screen, normalized to it.
    public var screenCutouts: [CGRect] {
        (connection as? AndroidDeviceConnection)?.display.uprightScreenCutouts ?? []
    }

    /// Whether a foldable device currently shows its inner panel, which has its own bezel.
    public var showsInnerPanel: Bool {
        simulatorDisplay?.showsInnerPanel == true || (connection as? IOSDeviceConnection)?.showsInnerPanel == true
    }

    /// Probe only when opening the interactive preview. Other consumers use native coordinates.
    public func preparePreviewRotation() async {
        await (connection as? IOSDeviceConnection)?.readOrientation(deviceID: device.deviceIdentifier)
    }

    /// Follows the foreground app on physical iOS. Returns whether the orientation changed.
    public func refreshPreviewOrientation() async -> Bool {
        await (connection as? IOSDeviceConnection)?.refreshInterfaceOrientation() ?? false
    }

    /// Follows cover/inner panel changes on foldable physical iOS devices.
    /// Returns whether the active display changed.
    public func refreshPhysicalDisplay() async -> Bool {
        await (connection as? IOSDeviceConnection)?.refreshDisplay() ?? false
    }

    /// Android screenshots and coordinates carry a token from the daemon worker that opened this
    /// session. When that worker exits, for example after the phone briefly drops off ADB, the next
    /// command starts a replacement worker that rejects them all. Such a session must be opened
    /// again instead of being reused. `device` is the daemon's current listing of this device.
    func hasOutlivedWorker(listedAs device: DeviceSummary) -> Bool {
        guard let android = connection as? AndroidDeviceConnection else { return false }
        return android.isExpired || device.session != "open"
    }

    public var canRotate: Bool {
        (connection as? SimulatorDeviceConnection)?.canRotate == true ||
            (connection as? IOSDeviceConnection)?.canRotate == true ||
            (connection as? AndroidDeviceConnection)?.display.geometryID != nil
    }

    public func unlockCredentialID() async throws -> String {
        guard let android = connection as? AndroidDeviceConnection else { return device.id }
        return device.unlockCredentialID(androidUser: try await android.unlockIdentity())
    }

    func unlockAndroid(takePIN: @Sendable (String) async throws -> String?) async throws -> DeviceUnlockResult {
        guard let android = connection as? AndroidDeviceConnection else {
            throw DeviceHubError.capabilityUnavailable(L("Android keyguard"))
        }
        return try await android.unlock { identity in try await takePIN(self.device.unlockCredentialID(androidUser: identity)) }
    }

    func tapPasscodeKey(_ point: CGPoint) async throws {
        if let ios = connection as? IOSDeviceConnection {
            try await ios.tapPasscodeKey(point)
        } else {
            try await connection.tap(x: point.x, y: point.y)
        }
    }

    func physicalScreenLock() async throws -> Bool? {
        guard let ios = connection as? IOSDeviceConnection,
              let version = device.productVersion,
              version.compare("27.2", options: .numeric) != .orderedAscending else { return nil }
        return try await ios.screenLocked()
    }

    public func rotate(_ direction: DeviceRotationDirection) async throws {
        if let android = connection as? AndroidDeviceConnection {
            try await android.rotate(direction)
            return
        }
        if let physical = connection as? IOSDeviceConnection, canRotate {
            try await physical.rotate(direction, deviceID: device.deviceIdentifier,
                                      allowsUpsideDown: device.isPad || physical.showsInnerPanel)
            return
        }
        guard let simulator = connection as? SimulatorDeviceConnection else {
            throw DeviceHubError.capabilityUnavailable(L("screen rotation on this connection"))
        }
        try await simulator.rotate(direction)
    }

    /// Undoes what the preview changed for the time it was open: Android's rotation, display
    /// size and panel power, and a simulator app's resizable scene.
    public func restorePreviewRotation() async throws {
        if let simulator = connection as? SimulatorDeviceConnection, simulator.screenSize != nil {
            try await simulator.setScreenSize(nil)
        }
        guard let android = connection as? AndroidDeviceConnection else { return }
        // Light the panel even when the rotation cannot be restored.
        var panelError: Error?
        do { try await android.restoreDisplayPanel() } catch { panelError = error }
        try await android.restoreRotation()
        if let panelError { throw panelError }
    }

    /// Whether the device's own display can be turned off while its screen is shown and controlled
    /// here. Only Android can: an iPhone stops sending frames once its display sleeps.
    public var canTurnOffDisplay: Bool { connection is AndroidDeviceConnection }

    /// Turns the device's own display off, or back on, while the preview, video and input carry on.
    /// Returns whether it is off. `restorePreviewRotation` and closing the session light it again.
    public func setDisplayPanelOff(_ off: Bool) async throws -> Bool {
        guard let android = connection as? AndroidDeviceConnection else {
            throw DeviceHubError.capabilityUnavailable(device.isSimulator
                ? "turning off a simulator's display"
                : "turning off an iPhone or iPad display while its screen is shown")
        }
        return try await android.setDisplayPanelOff(off)
    }

    public func setPosture(_ posture: SimulatorPosture) async throws {
        guard let simulator = connection as? SimulatorDeviceConnection else {
            throw DeviceHubError.capabilityUnavailable(L("simulator folding on this connection"))
        }
        try await simulator.setPosture(posture)
    }

    /// Whether `setScreenSize` works here: Android, or an iOS simulator whose runtime can host
    /// the foreground app in a resizable scene. Physical iOS devices have no such display.
    public var canResizeScreen: Bool {
        (connection as? SimulatorDeviceConnection)?.canResizeScreen == true
            || (connection as? AndroidDeviceConnection)?.display.geometryID != nil
    }

    /// The size this session chose with `setScreenSize`, or nil for the device's own.
    public var screenSize: DeviceScreenSize? {
        if let simulator = connection as? SimulatorDeviceConnection { return simulator.screenSize }
        return (connection as? AndroidDeviceConnection)?.display.androidScreenSize
    }

    /// Whether the screen shows the foreground app's resizable scene instead of the device screen.
    public var showsResizableScene: Bool { simulatorDisplay?.showsResizableScene == true }

    /// See `DeviceScreenSize`. Nil restores the device's own size; closing the session does too.
    public func setScreenSize(_ size: DeviceScreenSize?) async throws {
        if let android = connection as? AndroidDeviceConnection {
            try await android.setScreenSize(size)
            return
        }
        guard let simulator = connection as? SimulatorDeviceConnection, simulator.canResizeScreen else {
            throw DeviceHubError.capabilityUnavailable(device.isSimulator
                ? "app resizing on this simulator (needs an iOS 27 or later runtime and Xcode 27)"
                : "screen resizing on a physical iPhone or iPad")
        }
        try await simulator.setScreenSize(size)
    }
    public let services: Set<String>

    private let daemon: DaemonClient
    private let connection: any DeviceConnection
    private let touches: TouchEventQueue
    private let touchErrors: TouchErrorHandlerBox
    private let touchTask: Task<Void, Never>

    /// Interactive queued touch failures. Called off the main actor; UI owners should hop to it.
    /// Callers that await `sendTouch` still receive its errors directly.
    public var onTouchError: (@Sendable (String) -> Void)? {
        get { touchErrors.handler }
        set { touchErrors.handler = newValue }
    }

    static func open(_ initialDevice: DeviceSummary, daemon: DaemonClient) async throws -> DeviceSession {
        try await Diagnostics.operation("device.open", ["device": Diagnostics.deviceID(initialDevice.udid),
            "platform": initialDevice.platform.rawValue, "connection": initialDevice.connection,
            "os": initialDevice.productVersion ?? "unknown"]) {
            try await openConnection(initialDevice, daemon: daemon)
        }
    }

    private static func openConnection(_ initialDevice: DeviceSummary, daemon: DaemonClient) async throws -> DeviceSession {
        if initialDevice.isSimulator {
            // The daemon only lists simulators; control and display stay in this process.
            let (connection, display) = try await SimulatorDeviceConnection.open(initialDevice)
            return DeviceSession(device: initialDevice, display: display, services: [],
                                 daemon: daemon, connection: connection)
        }
        let opened = try await daemon.openDevice(initialDevice.udid)
        let device = initialDevice.withProductVersion(opened.productVersion)
        let connection: any DeviceConnection
        let display: DisplayInfo
        switch device.platform {
        case .android:
            guard let reportedDisplay = opened.display else {
                throw DeviceHubError.serviceFailed(L("Android did not report a display size"))
            }
            display = reportedDisplay
            connection = try AndroidDeviceConnection(display: display) { action, params in
                try await daemon.androidCommand(device.udid, action: action, params: params)
            }
        case .ios:
            (connection, display) = try await IOSDeviceConnection.open(device, daemon: daemon)
        }
        return DeviceSession(device: device, display: display, services: Set(opened.services),
                             daemon: daemon, connection: connection)
    }

    private init(device: DeviceSummary, display: DisplayInfo, services: Set<String>,
                 daemon: DaemonClient, connection: any DeviceConnection) {
        self.device = device
        self.initialDisplay = display
        self.services = services
        self.daemon = daemon
        self.connection = connection
        let policy = connection.touchPolicy
        let touches = TouchEventQueue(coalesceMoves: policy.coalescesMoves)
        self.touches = touches
        let touchErrors = TouchErrorHandlerBox()
        self.touchErrors = touchErrors
        touchTask = Task {
            var delivery = QueuedTouchDelivery(suppressFailedGestures: policy.suppressesFailedGestures) { event in
                try await connection.sendTouch(event.phase, x: event.x, y: event.y)
            } reportError: { message in
                Diagnostics.record("touch.failed", ["error": message])
                touchErrors.report(message)
            }
            for await _ in touches.notifications {
                while !Task.isCancelled, let event = touches.next() {
                    switch event {
                    case .touch(let touch):
                        await delivery.deliver(touch)
                    case .keyboard(let keys):
                        do { try await connection.sendKeystrokes(keys) }
                        catch {
                            touches.discardKeystrokes()
                            touchErrors.report(String(describing: error))
                        }
                    }
                }
            }
        }
    }

    deinit {
        touches.finish()
        touchTask.cancel()
    }

    // MARK: Touch

    /// Queues one touch event. Events are delivered in order.
    public func touch(_ phase: TouchPhase, x: Double, y: Double) {
        touches.enqueue(phase, x: x, y: y)
    }

    /// Keyboard and touch share a queue so a click that focuses a field precedes typing.
    public func enqueueKeystroke(_ key: DeviceKeystroke) {
        touches.enqueue(key)
    }

    public func discardPendingKeystrokes() {
        touches.discardKeystrokes()
    }

    /// Sends a touch and waits for delivery. Scripted callers need failures to propagate,
    /// rather than enqueueing events through the interactive preview's fire-and-forget API.
    public func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {
        try await connection.sendTouch(phase, x: x, y: y)
    }

    public func tap(x: Double, y: Double) async throws {
        try await connection.tap(x: x, y: y)
    }

    public func longPress(x: Double, y: Double, duration: Duration = .milliseconds(800)) async throws {
        try await connection.longPress(x: x, y: y, duration: duration)
    }

    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double,
                      duration: Duration = .milliseconds(300)) async throws {
        try await connection.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
    }

    /// Several fingers at once, as for a pinch or a rotation.
    public func touch(along paths: TouchPaths, duration: Duration) async throws {
        guard paths.fingers.count <= device.maximumTouches else {
            throw DeviceHubError.capabilityUnavailable(L("gestures of more than \(device.maximumTouches) fingers"))
        }
        try await connection.touch(along: paths, duration: duration)
    }

    public func press(_ button: HardwareButton, duration: Duration? = nil) async throws {
        try await press([button], duration: duration)
    }

    /// Holds several buttons together, as with Lock and Volume Up. They go down in the given order.
    public func press(_ buttons: [HardwareButton], duration: Duration? = nil) async throws {
        try HardwareButton.check(buttons, duration: duration)
        if let missing = buttons.first(where: { !device.buttons.contains($0) }) {
            throw DeviceHubError.capabilityUnavailable(L("\(missing.rawValue) on \(device.modelName ?? device.platformName)"))
        }
        try await connection.press(buttons, duration: duration)
    }

    /// Turns the display on without unlocking. Android takes KEYCODE_WAKEUP, which leaves a
    /// display that is on as it is, because Home does not wake it; other devices wake with Home.
    public func wakeScreen() async throws {
        if let android = connection as? AndroidDeviceConnection {
            try await android.wake()
        } else {
            try await press(.home)
        }
    }

    public func screenshot() async throws -> CGImage {
        try await Diagnostics.operation("screenshot", ["device": Diagnostics.deviceID(device.udid), "connection": device.connection]) {
            try await connection.screenshot()
        }
    }

    /// A physical iOS screenshot whose reply wait is bounded and not retried after a timeout.
    /// Other platforms take their usual screenshot.
    func screenshot(replyTimeout: Duration) async throws -> CGImage {
        guard let ios = connection as? IOSDeviceConnection else { return try await screenshot() }
        return try await Diagnostics.operation("screenshot", ["device": Diagnostics.deviceID(device.udid),
            "connection": device.connection, "reply_timeout_ms": String(Int(replyTimeout.timeInterval * 1000))]) {
            try await ios.screenshot(replyTimeout: replyTimeout)
        }
    }

    public func launchApp(bundleID: String) async throws {
        try await connection.launchApp(bundleID: bundleID)
    }

    public func uiTree() async throws -> UITree { try await connection.uiTree() }
    public func activate(_ selector: UISelector) async throws { try await connection.activate(selector) }
    /// Types into the focused field, or into `target` after focusing it (iOS only).
    @discardableResult
    public func typeText(_ text: String, target: UISelector? = nil) async throws -> TextDelivery {
        try await connection.typeText(text, target: target)
    }

    /// Reads the device clipboard, which changes nothing on the device.
    public func clipboard() async throws -> DeviceClipboard {
        try await connection.clipboard()
    }

    /// Replaces the device clipboard without pasting it, and returns what it holds now: a physical
    /// iPhone or iPad takes at most 1 MB per image, so larger ones are compressed.
    @discardableResult
    public func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard {
        let items = clipboard.items.filter { !$0.text.isEmpty || $0.image?.data != nil }
        guard !items.isEmpty else { throw DeviceHubError.serviceFailed(L("There is no text or image to put on the clipboard")) }
        return try await connection.setClipboard(DeviceClipboard(items: items))
    }

    /// The simulator's framebuffer, shared by its preview stream and screenshots.
    var simulatorDisplay: SimulatorDisplay? {
        (connection as? SimulatorDeviceConnection)?.display
    }

    /// Mirror stream URL (iOS 27+). On those systems the stream is also what authenticates touches.
    public func mirrorURL() async throws -> URL {
        guard !device.isAndroid else { throw DeviceHubError.capabilityUnavailable("Apple screen mirroring on Android") }
        guard !device.isSimulator else { throw DeviceHubError.capabilityUnavailable("Apple screen mirroring on a simulator") }
        let displayID = (connection as? IOSDeviceConnection)?.activeDisplayID
        return try await daemon.startMirror(device.udid, displayID: displayID)
    }

    /// Android preview has its own lifetime; stopping it never releases automation input.
    public func startAndroidVideo() async throws -> AndroidVideoEndpoint {
        guard device.isAndroid else { throw DeviceHubError.capabilityUnavailable("Android video on iOS") }
        return try await daemon.startAndroidVideo(device.udid)
    }

    public func stopAndroidVideo(token: String) async {
        guard device.isAndroid else { return }
        try? await daemon.stopAndroidVideo(device.udid, token: token)
    }

    /// The device's sound as AAC, until the returned stream is stopped. Android 11 or later;
    /// the device stops playing sound itself while it is captured.
    public func androidAudio() async throws -> DeviceAudioStream {
        guard device.isAndroid else { throw DeviceHubError.capabilityUnavailable("Android audio on iOS") }
        let udid = device.udid, daemon = daemon
        let endpoint = try await daemon.startAndroidAudio(udid)
        return AndroidAudioRelay.stream(endpoint: endpoint) {
            try? await daemon.stopAndroidAudio(udid, token: endpoint.token)
        }
    }

    public func close() async {
        Diagnostics.record("device.close", ["device": Diagnostics.deviceID(device.udid)])
        touches.discardKeystrokes()
        if connection.touchPolicy.dropsPendingOnClose {
            touches.finish()
            touchTask.cancel()
        }
        await connection.close()
    }
}
