import CoreGraphics
import Foundation
import os

/// Apple device services, HID, screenshot and application control live entirely in this adapter.
/// The shared session never constructs or sends an Apple protocol message.
final class IOSDeviceConnection: DeviceConnection, Sendable {
    // Pending events survive close to preserve Apple channel-reopen behavior, including an
    // already queued final release.
    let touchPolicy = TouchQueuePolicy(coalescesMoves: false, suppressesFailedGestures: false,
                                       dropsPendingOnClose: false)
    private let channels: ServiceChannels
    private let displayState: OSAllocatedUnfairLock<PhysicalDisplay>
    private let touchServices: [String: UInt64]
    private let hasHomeButton: Bool

    var currentDisplay: DisplayInfo { displayState.withLock { $0.display } }
    var activeDisplayID: Int { displayState.withLock { $0.displayID } }
    var showsInnerPanel: Bool { displayState.withLock { $0.showsInnerPanel } }
    var isFoldable: Bool { displayState.withLock { $0.isFoldable } }

    private var touchTarget: (displayID: Int, serviceID: UInt64, digitizerTarget: UInt64) {
        let active = displayState.withLock { $0 }
        let serviceID = active.uniqueID.flatMap { touchServices[$0] } ?? HIDReports.mainTouchscreen
        let target = active.isFoldable ? UInt64(active.displayID) : 0
        return (active.displayID, serviceID, target)
    }

    private struct OrientationState {
        var preview: DeviceOrientation?
        /// Xcode can read and simulate the physical pose, which the rotation controls use.
        var canRotate = false
        /// SpringBoard reports the foreground interface orientation.
        var followsInterface = false
    }

    private let orientation = OSAllocatedUnfairLock(initialState: OrientationState())
    /// The foreground interface orientation. It differs from the physical pose while the device
    /// is held sideways in an app or screen that stays portrait. Falls back to the pose.
    var previewOrientation: DeviceOrientation? { orientation.withLock { $0.preview } }
    var canRotate: Bool { orientation.withLock { $0.canRotate } }

    func readOrientation(deviceID: String) async {
        async let pose = try? DeviceOrientation.read(deviceID: deviceID)
        let interface = try? await channels.interfaceOrientation()
        let physical = await pose
        let displayOrientation = displayState.withLock { $0.currentOrientation }
        orientation.withLock {
            $0 = OrientationState(preview: interface ?? displayOrientation ?? physical, canRotate: physical != nil,
                                  followsInterface: interface != nil)
        }
    }

    /// Re-queries `getdisplayinfo` on foldable devices to follow cover/inner panel switches.
    /// Returns whether the active display ID changed.
    @discardableResult
    func refreshDisplay() async -> Bool {
        let previous = displayState.withLock { $0 }
        guard previous.isFoldable,
              let reply = try? await channels.request(DeviceService.deviceInfo, DisplayQuery.request(),
                                                      timeout: .seconds(5), retriesTimeout: false),
              let updated = try? DisplayQuery.activeDisplay(from: reply, preferredDisplayID: previous.displayID) else {
            return false
        }
        displayState.withLock { $0 = updated }
        return updated.displayID != previous.displayID
    }

    /// Returns whether the interface orientation changed.
    @discardableResult
    func refreshInterfaceOrientation() async -> Bool {
        guard orientation.withLock({ $0.followsInterface }),
              let interface = try? await channels.interfaceOrientation() else { return false }
        return orientation.withLock { state in
            defer { state.preview = interface }
            return state.preview != interface
        }
    }

    /// Turns from what the preview shows rather than from the simulated pose. The pose keeps
    /// turning on screens that stay portrait, so a relative turn could land on a pose the next
    /// app ignores, such as upside down on iPhone, and the click would show nothing.
    func rotate(_ direction: DeviceRotationDirection, deviceID: String, allowsUpsideDown: Bool) async throws {
        let (displayed, followsInterface) = orientation.withLock { ($0.preview, $0.followsInterface) }
        let from: DeviceOrientation
        if let displayed { from = displayed } else { from = try await DeviceOrientation.read(deviceID: deviceID) }
        let channels = channels
        let result = try await Self.turn(
            from: from, to: from.rotated(direction, allowsUpsideDown: allowsUpsideDown),
            followsInterface: followsInterface,
            setPose: { try await DeviceOrientation.set($0, deviceID: deviceID) },
            readInterface: { try? await channels.interfaceOrientation() })
        orientation.withLock { $0.preview = result }
    }

    /// Sets the pose, then waits for the foreground interface to follow. When nothing on screen
    /// turned, the pose returns to the displayed orientation, so a later app does not open
    /// sideways, and the caller learns why the click had no effect.
    static func turn(from: DeviceOrientation, to target: DeviceOrientation, followsInterface: Bool,
                     setPose: (DeviceOrientation) async throws -> DevicePose,
                     readInterface: () async -> DeviceOrientation?,
                     poll: Duration = .milliseconds(200), attempts: Int = 8) async throws -> DeviceOrientation {
        let pose = try await setPose(target)
        guard followsInterface else { return pose.orientation }
        var interface: DeviceOrientation?
        for _ in 0..<attempts {
            try await Task.sleep(for: poll)
            interface = await readInterface()
            if interface == target { break }
        }
        Diagnostics.record("preview.rotation", ["from": from.rawValue, "target": target.rawValue,
                                                "interface": interface?.rawValue ?? "",
                                                "locked": String(pose.isLocked)])
        guard let interface else { return pose.orientation }
        // Apps that support only some orientations may settle on another one.
        guard interface == from else { return interface }
        _ = try? await setPose(from)
        throw DeviceHubError.deviceNotReady(pose.isLocked
            ? L("Orientation lock is on. Turn it off in Control Center on the device, then rotate again")
            : L("The current screen does not support that orientation, so nothing changed"))
    }

    init(channels: ServiceChannels, display: PhysicalDisplay, touchServices: [String: UInt64] = [:],
         hasHomeButton: Bool = false) {
        self.channels = channels
        self.hasHomeButton = hasHomeButton
        self.displayState = OSAllocatedUnfairLock(initialState: display)
        self.touchServices = touchServices
    }

    static func open(_ device: DeviceSummary, daemon: DaemonClient) async throws -> (IOSDeviceConnection, DisplayInfo) {
        let channels = ServiceChannels(udid: device.udid, daemon: daemon, needsTouchAuth: device.osMajorVersion >= 27)
        let reply = try await channels.request(DeviceService.deviceInfo, DisplayQuery.request())
        let active = try DisplayQuery.activeDisplay(from: reply)
        var touchServices: [String: UInt64] = [:]
        if active.isFoldable,
           let servicesReply = try? await channels.request(
               DeviceService.universalHID, HIDReports.connectedServicesRequest(),
               timeout: .seconds(5), retriesTimeout: false) {
            touchServices = HIDReports.touchscreenServiceIDs(from: servicesReply)
        }
        return (IOSDeviceConnection(channels: channels, display: active, touchServices: touchServices,
                                    hasHomeButton: device.hasHomeButton), active.display)
    }

    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {
        let target = touchTarget
        try await channels.sendTouch(phase, x: x, y: y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
    }

    func tap(x: Double, y: Double) async throws {
        let target = touchTarget
        try await channels.sendTouch(.began, x: x, y: y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
        try await Task.sleep(for: .milliseconds(50))
        try await channels.sendTouch(.ended, x: x, y: y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
    }

    func tapPasscodeKey(_ point: CGPoint) async throws {
        let target = touchTarget
        // A write failure may occur after the device received the contact. Never replay a digit.
        do {
            try await channels.sendTouch(.began, x: point.x, y: point.y, displayID: target.displayID,
                                         serviceID: target.serviceID, digitizerTarget: target.digitizerTarget,
                                         replayOnDisconnect: false)
            try await Task.sleep(for: .milliseconds(50))
        } catch {
            try? await channels.sendTouch(.ended, x: point.x, y: point.y, displayID: target.displayID,
                                          serviceID: target.serviceID, digitizerTarget: target.digitizerTarget,
                                          replayOnDisconnect: false)
            throw error
        }
        try await channels.sendTouch(.ended, x: point.x, y: point.y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget,
                                     replayOnDisconnect: false)
    }

    func longPress(x: Double, y: Double, duration: Duration) async throws {
        let target = touchTarget
        try await channels.sendTouch(.began, x: x, y: y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
        try await Task.sleep(for: duration)
        try await channels.sendTouch(.ended, x: x, y: y, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
    }

    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {
        let target = touchTarget
        let steps = max(Int(duration.timeInterval * 60), 2)
        let interval = duration / steps
        try await channels.sendTouch(.began, x: fromX, y: fromY, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
        for step in 1...steps {
            try await Task.sleep(for: interval)
            let t = Double(step) / Double(steps)
            try await channels.sendTouch(.moved, x: fromX + (toX - fromX) * t, y: fromY + (toY - fromY) * t,
                                         displayID: target.displayID, serviceID: target.serviceID,
                                         digitizerTarget: target.digitizerTarget)
        }
        try await channels.sendTouch(.ended, x: toX, y: toY, displayID: target.displayID,
                                     serviceID: target.serviceID, digitizerTarget: target.digitizerTarget)
    }

    func touch(along paths: TouchPaths, duration: Duration) async throws {
        let target = touchTarget, channels = channels
        try await paths.play(over: duration) { phase, points in
            try await channels.sendTouches(phase, at: points, displayID: target.displayID, serviceID: target.serviceID)
        }
    }

    // MARK: Buttons

    func press(_ buttons: [HardwareButton], duration: Duration?) async throws {
        let buttons = try HardwareButton.iOSButtons(buttons, duration: duration, hasHomeButton: hasHomeButton)
        if let button = buttons.first(where: { $0.usage == nil }) {
            throw DeviceHubError.capabilityUnavailable(L("\(button.rawValue) on iOS"))
        }
        try await HardwareButton.hold(buttons, for: duration ?? HardwareButton.defaultHold(buttons)) { button, down in
            guard let usage = button.usage else { return }
            try await channels.send(DeviceService.indigoHID,
                                    HIDReports.buttonMessage(page: usage.page, code: usage.code, down: down))
        }
        // The device dispatches HID asynchronously; keep the channel alive through the release.
        try await Task.sleep(for: .milliseconds(100))
    }

    // MARK: Screen and apps

    func screenLocked() async throws -> Bool {
        let name = "com.apple.springboard.lockstate"
        let reply = try await channels.request("com.apple.mobile.notification_proxy.remote",
                                               ["Command": "GetNotificationState", "Name": .string(name)],
                                               timeout: .seconds(3), retriesTimeout: false)
        guard reply["Command"]?.stringValue == "RelayNotificationState", reply["Name"]?.stringValue == name,
              (reply["Status"]?.intValue ?? 0) == 0, let state = reply["State"]?.intValue else {
            throw DeviceHubError.serviceFailed(L("Cannot read the SpringBoard lock state"))
        }
        return state != 0
    }

    func screenshot() async throws -> CGImage {
        let active = displayState.withLock { $0 }
        let request = ScreenCapture.request(displayUniqueID: active.isFoldable ? active.uniqueID : nil)
        let image = try ScreenCapture.image(from: try await channels.request(DeviceService.screenCapture, request))
        return Self.normalizeScreenshot(image, for: active)
    }

    /// One reply wait of at most `replyTimeout`; a timeout is reported rather than retried.
    func screenshot(replyTimeout: Duration) async throws -> CGImage {
        let active = displayState.withLock { $0 }
        let request = ScreenCapture.request(displayUniqueID: active.isFoldable ? active.uniqueID : nil)
        let image = try ScreenCapture.image(from: try await channels.request(
            DeviceService.screenCapture, request, timeout: replyTimeout, retriesTimeout: false))
        return Self.normalizeScreenshot(image, for: active)
    }

    /// CoreDevice returns foldable inner-panel screenshots already rotated by `currentOrientation`,
    /// while the session contract and touch coordinates stay in native portrait.
    static func normalizeScreenshot(_ image: CGImage, for physical: PhysicalDisplay) -> CGImage {
        let imageLandscape = image.width > image.height
        let displayLandscape = physical.display.pixelWidth > physical.display.pixelHeight
        guard imageLandscape != displayLandscape else { return image }
        let correction = physical.currentOrientation?.inverse ?? .landscapeLeft
        return (try? correction.image(image)) ?? image
    }

    func launchApp(bundleID: String) async throws {
        let reply = try await channels.request(DeviceService.appService, AppLaunch.request(bundleID: bundleID))
        _ = try CoreDeviceInvocation.output(of: reply, feature: AppLaunch.feature)
    }

    func uiTree() async throws -> UITree { try await channels.uiTree() }

    func activate(_ selector: UISelector) async throws { try await channels.uiAction(selector: selector) }

    func clipboard() async throws -> DeviceClipboard { try await channels.pasteboard() }

    /// The pasteboard service of iOS 26.5 takes larger content without an error and then drops it.
    static let pasteboardLimit = 1 << 20

    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard {
        let items = try clipboard.items.map { item in
            guard item.text.utf8.count <= Self.pasteboardLimit else { throw DeviceHubError.serviceFailed(L("The text is too long for the clipboard of an iPhone or iPad (1 MB)")) }
            guard let image = item.image else { return item }
            guard let fitted = image.fitted(to: Self.pasteboardLimit) else { throw DeviceHubError.serviceFailed(L("The image could not be compressed to 1 MB")) }
            return DeviceClipboard.Item(text: item.text, types: item.types, image: fitted)
        }
        try await channels.setPasteboard(items)
        return DeviceClipboard(items: items)
    }

    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery {
        let channels = channels
        return try await Self.deliver(text,
            paste: { try await channels.uiAction(selector: target, text: $1.isEmpty ? nil : $1, clipboard: $0) },
            type: { try await channels.uiAction(selector: target, text: $0) })
    }

    /// Hardware key text above this length is rejected before anything is sent.
    static let keyboardTextLimit = 500

    /// Has the daemon put the text on the device pasteboard and read it back, then focus the
    /// target and press Command-V and any trailing Return or Tab, all in one request. The paste is
    /// independent of the active input method.
    ///
    /// When the device exposes no CoreDevice pasteboard, the daemon refuses before any input and
    /// US keyboard text is typed as hardware keys instead, so input is never repeated.
    static func deliver(_ text: String, paste: (_ body: String, _ trailing: String) async throws -> Void,
                        type: (String) async throws -> Void) async throws -> TextDelivery {
        let input = try ClipboardTextInput(text)
        guard !input.body.isEmpty else {
            try await type(input.trailingText)
            return .keys
        }
        do {
            try await paste(input.body, input.trailingText)
            return .paste
        } catch DeviceHubError.daemon(code: "pasteboardUnavailable", let message) {
            try Task.checkCancellation()
            guard text.count <= keyboardTextLimit, case .keyboard = try DeviceTextInput(text) else {
                throw DeviceHubError.capabilityUnavailable("Text input through the device pasteboard (\(message)). "
                    + "Without it, up to \(keyboardTextLimit) US keyboard characters are typed as hardware keys")
            }
            try await type(text)
            return .keys
        }
    }

    func sendKeystrokes(_ keys: [DeviceKeystroke]) async throws {
        try await channels.sendKeystrokes(keys)
    }

    func close() async {
        await channels.closeAll()
    }
}

/// One RemoteXPC connection per device service, reopened through the daemon when it drops
/// (for example after the device re-enumerates on USB and its tunnel is rebuilt).
actor ServiceChannels {
    private let udid: String
    private let daemon: DaemonClient
    private var connections: [String: RemoteXPCConnection] = [:]
    private var authenticatedDisplayID: Int?
    /// The edge the current touch started on. Edge gestures go through the Indigo digitizer,
    /// because raw touchscreen reports cannot carry edge information.
    private var touchEdge = DigitizerEdge.none
    private let needsTouchAuth: Bool
    /// How long a channel may be silent before it has to answer a ping to be used again.
    private let idleCheck: Duration

    init(udid: String, daemon: DaemonClient, needsTouchAuth: Bool = false, idleCheck: Duration = .seconds(5)) {
        self.udid = udid
        self.daemon = daemon
        self.needsTouchAuth = needsTouchAuth
        self.idleCheck = idleCheck
    }

    func send(_ service: String, _ message: XPCDictionary) async throws {
        try await withConnection(service) { try await $0.send(message) }
    }

    /// `retriesTimeout: false` still reopens a dead channel once, but returns a reply timeout to the
    /// caller instead of waiting a second full `timeout`.
    func request(_ service: String, _ message: XPCDictionary, timeout: Duration = .seconds(20),
                 retriesTimeout: Bool = true) async throws -> XPCDictionary {
        try await Diagnostics.operation("ios.request", ["service": service, "device": Diagnostics.deviceID(udid),
            "attempt_timeout_ms": String(Int(timeout.timeInterval * 1000)), "max_attempts": "2",
            "retries_timeout": String(retriesTimeout)]) {
            try await withConnection(service, retriesTimeout: retriesTimeout) { try await $0.request(message, timeout: timeout) }
        }
    }

    func sendTouch(_ phase: TouchPhase, x: Double, y: Double, displayID: Int = 1,
                   serviceID: UInt64 = HIDReports.mainTouchscreen, digitizerTarget: UInt64 = 0,
                   replayOnDisconnect: Bool = true) async throws {
        if phase == .began { touchEdge = DigitizerEdge(x: x, y: y) }
        let edge = touchEdge
        if phase == .ended { touchEdge = .none }
        let service = edge == .none ? DeviceService.universalHID : DeviceService.indigoHID
        if phase == .began {
            // Replace a dead channel before the contact is timestamped. Done later, the wait would
            // fall between contact and release and could turn a tap into a long press. A failure
            // here comes up again in the send below, which reports it.
            _ = try? await connection(for: service)
        }
        try await authenticateTouch(displayID)
        let message: XPCDictionary
        if edge != .none {
            message = HIDReports.digitizerMessage(phase, x: x, y: y, edge: edge, target: digitizerTarget)
        } else {
            let state = phase == .ended ? HIDReports.release : HIDReports.contact
            message = HIDReports.touchMessage(HIDReports.touchscreen(state: state, x: x, y: y), service: serviceID)
        }
        if replayOnDisconnect {
            try await send(service, message)
        } else {
            try await connection(for: service).send(message)
        }
    }

    /// Several fingers in one report. It carries no screen edge, so a gesture of several fingers
    /// that starts on one is an ordinary touch to SpringBoard.
    func sendTouches(_ phase: TouchPhase, at points: [CGPoint], displayID: Int = 1,
                     serviceID: UInt64 = HIDReports.mainTouchscreen) async throws {
        let service = DeviceService.universalHID
        // As for one finger: a dead channel is replaced before the contacts are timestamped.
        if phase == .began { _ = try? await connection(for: service) }
        try await authenticateTouch(displayID)
        try await send(service, HIDReports.touchMessage(HIDReports.touchscreen(phase, at: points), service: serviceID))
    }

    /// iOS 27 drops host touches unless a media stream is running; the daemon keeps one.
    private func authenticateTouch(_ displayID: Int) async throws {
        guard needsTouchAuth && authenticatedDisplayID != displayID else { return }
        _ = try await daemon.startMirror(udid, displayID: displayID)
        try await Task.sleep(for: .milliseconds(500))
        authenticatedDisplayID = displayID
    }

    func interfaceOrientation() async throws -> DeviceOrientation {
        try await daemon.iosInterfaceOrientation(udid)
    }

    func uiTree() async throws -> UITree { try await daemon.iosUITree(udid) }

    func uiAction(selector: UISelector?, text: String? = nil, clipboard: String? = nil) async throws {
        try await daemon.iosUIAction(udid, selector: selector, text: text, clipboard: clipboard)
    }

    func pasteboard() async throws -> DeviceClipboard { try await daemon.iosPasteboard(udid) }
    func setPasteboard(_ items: [DeviceClipboard.Item]) async throws { try await daemon.setIOSPasteboard(udid, items: items) }

    func sendKeystrokes(_ keys: [DeviceKeystroke]) async throws {
        try await daemon.iosKeystrokes(udid, keys: keys)
    }

    func closeAll() async {
        for connection in connections.values { await connection.close() }
        connections.removeAll()
    }

    private func withConnection<T>(_ service: String, retriesTimeout: Bool = true,
                                   _ body: (RemoteXPCConnection) async throws -> T) async throws -> T {
        do {
            return try await body(try await connection(for: service))
        } catch {
            // A timed-out request has already failed its channel; the next use reopens it.
            if !retriesTimeout, case DeviceHubError.timeout = error {
                Diagnostics.record("ios.channel.timeout", ["device": Diagnostics.deviceID(udid), "service": service])
                await connections.removeValue(forKey: service)?.close()
                authenticatedDisplayID = nil
                throw error
            }
            Diagnostics.record("ios.channel.retry", ["device": Diagnostics.deviceID(udid), "service": service, "error": String(describing: error)])
            // A dead channel fails its first use; open a fresh one once before giving up.
            await connections.removeValue(forKey: service)?.close()
            authenticatedDisplayID = nil
            return try await body(try await connection(for: service))
        }
    }

    private func connection(for service: String) async throws -> RemoteXPCConnection {
        // Checked before every use: the device can have dropped an idle channel, and touches and
        // buttons get no reply that would show they went nowhere.
        while let existing = connections[service] {
            if await existing.answers(afterIdle: idleCheck) { return existing }
            // Another caller may have replaced it during the check.
            guard connections[service] === existing else { continue }
            connections[service] = nil
            authenticatedDisplayID = nil
            Diagnostics.record("ios.channel.stale", ["device": Diagnostics.deviceID(udid), "service": service])
        }
        let port: UInt16
        do {
            port = try await daemon.openService(udid, service: service)
        } catch {
            // The worker may have exited; reopening the device restarts it.
            _ = try await daemon.openDevice(udid)
            port = try await daemon.openService(udid, service: service)
        }
        let connection = RemoteXPCConnection(port: port)
        try await Diagnostics.operation("ios.channel.connect", ["device": Diagnostics.deviceID(udid), "service": service, "port": String(port)]) {
            try await connection.connect()
        }
        if let other = connections[service], await other.isOpen {
            // Two callers opened the service at once; keep the one already in use.
            await connection.close()
            return other
        }
        connections[service] = connection
        return connection
    }
}
