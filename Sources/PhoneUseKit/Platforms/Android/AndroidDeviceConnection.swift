import CoreGraphics
import Foundation
import ImageIO
import os

/// High-level Android commands share the daemon connection but never use Apple device services.
/// The injectable request function also lets tests exercise failures without a physical device.
///
/// The preview and automation open separate sessions on one daemon worker. Touch requests carry
/// this session's `owner`, so releasing or closing one session never lifts another's held touch.
actor AndroidDeviceConnection: DeviceConnection {
    nonisolated let touchPolicy = TouchQueuePolicy(coalescesMoves: true, suppressesFailedGestures: true,
                                                   dropsPendingOnClose: true)
    typealias Request = @Sendable (String, [String: String]) async throws -> Data

    private struct Screenshot: Decodable {
        let png: String
        let width: Int
        let height: Int
    }

    private let geometry: OSAllocatedUnfairLock<DisplayInfo>
    nonisolated var display: DisplayInfo { geometry.withLock { $0 } }
    private let expired: OSAllocatedUnfairLock<Bool>
    /// The daemon's worker for this device has been replaced since this session opened, so it
    /// rejects this session's screenshots and coordinates. Only a newly opened session works.
    nonisolated var isExpired: Bool { expired.withLock { $0 } }
    /// Whether the worker holds a rotation or display size of this session to restore.
    private var ownsRotation = false
    /// Whether this session turned the panel off and lights it again when it is restored or closes.
    private var turnedDisplayOff = false
    private var rotating = false
    private let owner: String
    private let request: Request
    private var displayChanged = false
    private var closed = false

    init(display: DisplayInfo, owner: String = UUID().uuidString, request: @escaping Request) throws {
        guard let width = Int(exactly: display.pixelWidth), let height = Int(exactly: display.pixelHeight),
              width > 0, height > 0, display.pointScale.isFinite, display.pointScale > 0 else {
            throw DeviceHubError.serviceFailed(L("Android returned an invalid display size"))
        }
        self.geometry = OSAllocatedUnfairLock(initialState: display)
        self.owner = owner
        let expired = OSAllocatedUnfairLock(initialState: false)
        self.expired = expired
        self.request = { action, params in
            do {
                return try await request(action, params)
            } catch DeviceHubError.daemon(let code, let message) where code == "sessionExpired" {
                expired.withLock { $0 = true }
                throw DeviceHubError.daemon(code: code, message: message)
            }
        }
    }

    private struct GeometryReply: Decodable { let display: DisplayInfo }

    func rotate(_ direction: DeviceRotationDirection) async throws {
        try requireUsableDisplay()
        guard let token = display.geometryID else { throw DeviceHubError.capabilityUnavailable(L("Android rotation")) }
        rotating = true
        defer { rotating = false }
        let data = try await request("rotate", ["owner": owner, "geometryID": token, "direction": direction.rawValue])
        ownsRotation = true
        try adoptGeometry(data)
    }

    /// Overrides the logical display size (`wm size`), or restores it when `size` is nil. The
    /// worker puts the original size back when this session's rotation is restored or it closes.
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        try requireUsableDisplay()
        guard let token = display.geometryID else { throw DeviceHubError.capabilityUnavailable(L("Android display size")) }
        rotating = true
        defer { rotating = false }
        var params = ["owner": owner, "geometryID": token]
        if let size {
            params["width"] = String(size.width)
            params["height"] = String(size.height)
        } else {
            params["reset"] = "true"
        }
        let data = try await request("setDisplaySize", params)
        // The worker restores the size together with the rotation.
        if size != nil { ownsRotation = true }
        try adoptGeometry(data)
    }

    func restoreRotation() async throws {
        guard ownsRotation else { return }
        let data = try await request("restoreRotation", ["owner": owner])
        // Nothing was left to restore, for example after the display size was reset.
        if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], reply["display"] == nil {
            ownsRotation = false
            return
        }
        try adoptGeometry(data)
        ownsRotation = false
    }

    /// Turns the device's own panel off, or back on, while video and input continue (scrcpy's
    /// SET_DISPLAY_POWER). Android keeps running as if the display were on. Returns whether the
    /// panel is off. Lighting a panel while the device sleeps leaves it to light when it wakes.
    func setDisplayPanelOff(_ off: Bool) async throws -> Bool {
        try requireOpen()
        let data = try await request("setDisplayPower", ["owner": owner, "on": off ? "false" : "true"])
        let reply = try JSONDecoder().decode(DisplayPowerReply.self, from: data)
        turnedDisplayOff = reply.displayOff
        return reply.displayOff
    }

    func restoreDisplayPanel() async throws {
        guard turnedDisplayOff else { return }
        _ = try await request("setDisplayPower", ["owner": owner, "on": "true"])
        turnedDisplayOff = false
    }

    private struct DisplayPowerReply: Decodable { let displayOff: Bool }

    private func adoptGeometry(_ data: Data) throws {
        let next = try JSONDecoder().decode(GeometryReply.self, from: data).display
        guard next.androidFrameOrientation != nil, next.geometryID != nil,
              next.pixelWidth > 0, next.pixelHeight > 0, next.pointScale > 0 else {
            throw DeviceHubError.serviceFailed(L("Android returned invalid display geometry"))
        }
        geometry.withLock { $0 = next }
        displayChanged = false
    }

    static func coordinate(_ value: Double) throws -> String {
        guard value.isFinite, (0...1).contains(value) else {
            throw DeviceHubError.serviceFailed(L("Touch is outside the device screen"))
        }
        return String(value)
    }

    static func milliseconds(_ duration: Duration) throws -> String {
        let ms = duration.timeInterval * 1000
        guard ms.isFinite, ms > 0, ms <= 30_000 else {
            throw DeviceHubError.serviceFailed("Gesture duration must be greater than zero and at most 30 seconds")
        }
        return String(Int(ms.rounded(.up)))
    }

    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {
        if phase == .ended {
            // Release must remain possible after rotation or a failed screenshot.
            try await touchRequest("touch", ["phase": "ended", "x": "0", "y": "0"])
            return
        }
        try requireUsableDisplay()
        try await touchRequest("touch", ["phase": phase == .began ? "began" : "moved",
                                         "x": Self.coordinate(x), "y": Self.coordinate(y)])
    }

    func tap(x: Double, y: Double) async throws {
        try requireUsableDisplay()
        try await touchRequest("tap", ["x": Self.coordinate(x), "y": Self.coordinate(y)])
    }

    func longPress(x: Double, y: Double, duration: Duration) async throws {
        try await swipe(fromX: x, fromY: y, toX: x, toY: y, duration: duration)
    }

    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {
        try requireUsableDisplay()
        try await touchRequest("swipe", ["fromX": Self.coordinate(fromX), "fromY": Self.coordinate(fromY),
                                         "toX": Self.coordinate(toX), "toY": Self.coordinate(toY),
                                         "durationMs": Self.milliseconds(duration)])
    }

    /// The worker moves the fingers itself, like a swipe, so the daemon's round trips do not pace them.
    func touch(along paths: TouchPaths, duration: Duration) async throws {
        try requireUsableDisplay()
        let fingers = try paths.fingers.map { path in
            try path.map { try "\(Self.coordinate($0.x)),\(Self.coordinate($0.y))" }.joined(separator: " ")
        }
        try await touchRequest("touchPaths", ["paths": fingers.joined(separator: ";"),
                                              "durationMs": Self.milliseconds(duration)])
    }

    func press(_ buttons: [HardwareButton], duration: Duration?) async throws {
        if let button = buttons.first(where: { [.siri, .action, .cameraControl].contains($0) }) {
            throw DeviceHubError.capabilityUnavailable(L("\(button.rawValue) on Android"))
        }
        try requireOpen()
        var params = ["button": buttons.map(\.rawValue).joined(separator: "+")]
        if let duration { params["durationMs"] = try Self.milliseconds(duration) }
        _ = try await request("press", params)
    }

    /// KEYCODE_WAKEUP: turns a sleeping display on and does nothing to one that is on.
    func wake() async throws {
        try requireOpen()
        _ = try await request("press", ["button": "wake"])
    }

    /// The worker pastes the text through the device clipboard after reading it back, then presses
    /// any trailing Enter or Tab. A target is tapped first, so its field takes the focus.
    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery {
        let input = try ClipboardTextInput(text)
        try requireOpen()
        if let target {
            try await activate(target)
            // The field takes focus, and the keyboard opens, after the tap is delivered.
            try await Task.sleep(for: .milliseconds(300))
        }
        _ = try await request("typeText", ["text": text, "owner": owner])
        return input.body.isEmpty ? .keys : .paste
    }

    func sendKeystrokes(_ keys: [DeviceKeystroke]) async throws {
        try requireOpen()
        let payload = String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
        _ = try await request("keyboardInput", ["keys": payload, "owner": owner])
    }

    /// Read through the input channel; Android reports nothing when another app's privacy
    /// settings refuse the read.
    func clipboard() async throws -> DeviceClipboard {
        try requireOpen()
        return try JSONDecoder().decode(DeviceClipboard.self, from: await request("readClipboard", ["owner": owner]))
    }

    /// The input channel carries one text and no images.
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard {
        try requireOpen()
        guard clipboard.items.allSatisfy({ $0.image == nil }) else {
            throw DeviceHubError.capabilityUnavailable(L("images on the Android clipboard"))
        }
        let text = clipboard.joinedText
        try await DaemonClient.withPrivateFile(Data(text.utf8)) {
            _ = try await request("writeClipboard", ["file": $0, "owner": owner])
        }
        return DeviceClipboard(items: [.init(text: text)])
    }

    func uiTree() async throws -> UITree {
        try requireOpen()
        let data = try await request("describeUI", [:])
        return try JSONDecoder().decode(UITree.self, from: data)
    }

    /// Taps the centre of the one element the selector matches in a fresh UI dump. Android has no
    /// accessibility action channel here, so the tap goes through the same input as a coordinate tap.
    func activate(_ selector: UISelector) async throws {
        let point = try Self.tapPoint(for: selector, in: try await uiTree(), display: display)
        try await tap(x: point.x, y: point.y)
    }

    /// The visible centre of the selector's element, as a fraction of the display.
    static func tapPoint(for selector: UISelector, in tree: UITree, display: DisplayInfo) throws -> (x: Double, y: Double) {
        guard !tree.truncated else {
            throw DeviceHubError.serviceFailed("The UI tree is truncated, so the selector cannot be proven unique. Use a coordinate tap")
        }
        let element = tree.elements[try selector.index(in: tree.elements)]
        guard let frame = element.frame else {
            throw DeviceHubError.serviceFailed("The matching element reports no frame. Use a coordinate tap")
        }
        let left = max(frame.x, 0), top = max(frame.y, 0)
        let right = min(frame.x + frame.width, display.pixelWidth), bottom = min(frame.y + frame.height, display.pixelHeight)
        guard right > left, bottom > top else {
            throw DeviceHubError.serviceFailed("The matching element is off screen. Scroll it into view first")
        }
        return ((left + right) / 2 / display.pixelWidth, (top + bottom) / 2 / display.pixelHeight)
    }

    func screenshot() async throws -> CGImage {
        try requireUsableDisplay()
        let expected = display
        var params: [String: String] = [:]
        params["geometryID"] = expected.geometryID
        let data = try await request("screenshot", params)
        guard display.geometryID == expected.geometryID else { throw orientationError() }
        let screenshot = try JSONDecoder().decode(Screenshot.self, from: data)
        guard let png = Data(base64Encoded: screenshot.png),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == screenshot.width, image.height == screenshot.height else {
            throw DeviceHubError.serviceFailed(L("Android returned an invalid screenshot"))
        }
        guard Double(image.width) == display.pixelWidth, Double(image.height) == display.pixelHeight else {
            displayChanged = true
            throw orientationError()
        }
        return image
    }

    func unlockIdentity() async throws -> String {
        try requireOpen()
        let reply = try JSONDecoder().decode([String: String].self, from: await request("unlockIdentity", [:]))
        guard let identity = reply["identity"], identity.count == 16, identity.allSatisfy(\.isHexDigit) else {
            throw DeviceHubError.serviceFailed(L("Unknown Android user identity"))
        }
        return identity
    }

    func unlock(takePIN: @Sendable (String) async throws -> String?) async throws -> DeviceUnlockResult {
        try requireOpen()
        func perform(_ action: String, _ parameters: [String: String]) async throws -> DeviceUnlockResult {
            let data = try await request(action, parameters)
            let reply = try JSONDecoder().decode([String: String].self, from: data)
            guard let status = reply["status"].flatMap(DeviceUnlockResult.init(rawValue:)) else {
                throw DeviceHubError.serviceFailed(L("Unknown Android unlock result"))
            }
            return status
        }
        let result = try await perform("prepareUnlock", ["stage": "wake"])
        guard result == .needsPasscode else { return result }
        let identity = try await unlockIdentity()
        guard let pin = try await takePIN(identity) else {
            return try await perform("prepareUnlock", ["stage": "keypad"])
        }
        do {
            return try await perform("submitUnlockPIN", ["identity": identity, "pin": pin])
        } catch {
            // Without a reply we cannot know whether the worker started tapping.
            return .unconfirmed
        }
    }

    func launchApp(bundleID: String) async throws {
        try requireOpen()
        guard !bundleID.isEmpty else { throw DeviceHubError.serviceFailed(L("Missing Android package name")) }
        _ = try await request("launch", ["bundleID": bundleID])
    }

    func close() async {
        guard !closed else { return }
        closed = true
        try? await touchRequest("release", [:])
        try? await restoreDisplayPanel()
        try? await restoreRotation()
    }

    private func touchRequest(_ action: String, _ params: [String: String]) async throws {
        var params = params
        params["owner"] = owner
        params["geometryID"] = display.geometryID
        _ = try await request(action, params)
    }

    private func requireOpen() throws {
        if closed { throw DeviceHubError.connectionClosed }
    }

    private func requireUsableDisplay() throws {
        try requireOpen()
        if rotating || displayChanged { throw orientationError() }
    }

    private func orientationError() -> DeviceHubError {
        .serviceFailed("Android screen orientation or size changed; reconnect the device session before sending input")
    }
}
