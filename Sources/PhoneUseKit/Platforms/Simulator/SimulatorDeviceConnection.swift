import AppKit
import CoreGraphics
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// How a shared control maps onto Simulator's Indigo HID messages. Pure, so tests can check it.
enum SimulatorInput {
    static func requiresModernHID(version: String?) -> Bool {
        version.map { $0.compare("1155.4", options: .numeric) != .orderedAscending } ?? false
    }
    enum Button: Equatable {
        /// `IndigoHIDMessageForButton` event source, as Simulator.app sends for Home and the side button.
        case source(UInt32)
        /// Any other consumer-page usage, sent through `IndigoHIDMessageForHIDArbitrary`.
        case usage(page: UInt32, code: UInt32)
    }

    /// The Indigo target of the built-in touchscreen and of hardware buttons.
    static let touchTarget: UInt32 = 0x32
    static let buttonTarget: UInt32 = 0x33
    static let down: UInt32 = 1
    static let up: UInt32 = 2

    /// AppKit mouse event types that SimulatorKit converts into a single-finger touch.
    static func eventType(for phase: TouchPhase) -> UInt {
        switch phase {
        case .began: 1 // NSEvent.EventType.leftMouseDown
        case .moved: 6 // leftMouseDragged
        case .ended: 2 // leftMouseUp
        }
    }

    static func button(_ button: HardwareButton) -> Button? {
        switch button {
        case .home: .source(0)
        case .lock: .source(1)
        case .back, .appSwitch, .cameraControl, .screenshot: nil
        case .volumeUp, .volumeDown, .siri, .action:
            button.usage.map { .usage(page: UInt32($0.page), code: UInt32($0.code)) }
        }
    }

    /// A long side-button hold is a different gesture on the simulator; a short press locks.
    static func defaultHold(_ buttons: [HardwareButton]) -> Duration {
        max(HardwareButton.defaultHold(buttons), .milliseconds(100))
    }

    static func coordinate(_ value: Double) throws -> Double {
        guard value.isFinite, (0...1).contains(value) else {
            throw DeviceHubError.serviceFailed(L("Touch is outside the device screen"))
        }
        return value
    }
}

/// Simulator control runs in this process through CoreSimulator; it never uses a daemon worker,
/// Apple device services or ADB. Coordinates follow the displayed screen orientation.
actor SimulatorDeviceConnection: DeviceConnection {
    nonisolated let touchPolicy = TouchQueuePolicy(coalescesMoves: true, suppressesFailedGestures: false,
                                                   dropsPendingOnClose: true)
    nonisolated let display: SimulatorDisplay
    nonisolated let canRotate: Bool
    private let hasHomeButton: Bool
    private let bridge: CoreSimulatorBridge
    private let identifier: String
    private var hid: AnyObject?
    private var modernInput: SimulatorHIDChannel?
    private var vendorInput: SimulatorHIDChannel?
    private var pasteLabels: Set<String>?
    private var isTypingText = false
    private var isChangingGeometry = false
    /// The fingers of the current gesture, where they were last sent.
    private var heldPoints: [CGPoint] = []
    private var lastMove = ContinuousClock.now
    private var appResize: (session: SimulatorAppResize, token: UUID)?
    private let sceneSize = OSAllocatedUnfairLock<DeviceScreenSize?>(initialState: nil)

    static func open(_ device: DeviceSummary) async throws -> (SimulatorDeviceConnection, DisplayInfo) {
        let bridge = try CoreSimulatorBridge.shared()
        let simulator = try bridge.bootedDevice(device.deviceIdentifier)
        let modernInput = try await bridge.modernInput(for: simulator)
        let hid = try modernInput == nil ? bridge.hidClient(for: simulator) : nil
        let display = SimulatorDisplay(panels: try bridge.mainDisplays(of: simulator),
                                       scenePanel: bridge.resizableDisplay(of: simulator))
        let parsedOrientation = try? await DeviceOrientation.read(deviceID: device.deviceIdentifier)
        if let parsedOrientation { display.setOrientation(parsedOrientation) }
        let size = try display.pixelSize()
        let info = DisplayInfo(pixelWidth: Double(size.width), pixelHeight: Double(size.height),
                               pointScale: bridge.pointScale(of: simulator))
        let connection = SimulatorDeviceConnection(bridge: bridge, identifier: device.deviceIdentifier,
                                                   hid: hid, modernInput: modernInput, display: display,
                                                   canRotate: parsedOrientation != nil, hasHomeButton: bridge.hasHomeButton(simulator))
        return (connection, info)
    }

    private init(bridge: CoreSimulatorBridge, identifier: String, hid: AnyObject?, modernInput: SimulatorHIDChannel?, display: SimulatorDisplay, canRotate: Bool, hasHomeButton: Bool) {
        self.bridge = bridge
        self.hasHomeButton = hasHomeButton
        self.identifier = identifier
        self.hid = hid
        self.modernInput = modernInput
        self.display = display
        self.canRotate = canRotate
    }

    nonisolated var canFold: Bool { display.isFoldable }
    /// Whether this runtime can host the foreground app in a resizable scene (Xcode 27 or later).
    nonisolated var canResizeScreen: Bool { display.hasResizableScene }
    /// The scene size last requested while the app is in a resizable scene.
    nonisolated var screenSize: DeviceScreenSize? { sceneSize.withLock { $0 } }

    private func requireDeviceScreen() throws {
        if display.showsResizableScene {
            throw DeviceHubError.deviceNotReady(L("The app is in a resizable scene. Restore the screen size first"))
        }
    }

    func rotate(_ direction: DeviceRotationDirection) async throws {
        guard canRotate else { throw DeviceHubError.capabilityUnavailable(L("rotation on this simulator")) }
        guard !isChangingGeometry else { throw DeviceHubError.deviceNotReady(L("The simulator is moving")) }
        try requireDeviceScreen()
        isChangingGeometry = true
        defer { isChangingGeometry = false }
        try await liftHeldTouches()
        let orientation: DeviceOrientation
        if canFold {
            orientation = display.orientation.rotated(direction)
            if vendorInput == nil {
                vendorInput = try await SimulatorHIDChannel.open(bridge.bootedDevice(identifier),
                                                                service: SimulatorHIDChannel.vendorService)
            }
            try await vendorInput?.setOrientation(orientation)
        } else {
            orientation = try await DeviceOrientation.rotate(direction, deviceID: identifier)
        }
        display.setOrientation(orientation)
        // Let the guest finish relayout before accepting the next gesture.
        try await Task.sleep(for: .milliseconds(500))
    }

    func setPosture(_ posture: SimulatorPosture) async throws {
        guard canFold else { throw DeviceHubError.capabilityUnavailable(L("folding on this simulator")) }
        guard !isChangingGeometry else { throw DeviceHubError.deviceNotReady(L("The simulator is moving")) }
        try requireDeviceScreen()
        isChangingGeometry = true
        defer { isChangingGeometry = false }
        try await liftHeldTouches()
        if vendorInput == nil {
            vendorInput = try await SimulatorHIDChannel.open(bridge.bootedDevice(identifier),
                                                            service: SimulatorHIDChannel.vendorService)
        }
        try await vendorInput?.setPosture(posture)
        // SpringBoard suppresses interaction until the hinge settles and moves the scene to its panel.
        try await Task.sleep(for: .milliseconds(1200))
        display.select(posture)
    }

    /// Moves the foreground app into a resizable scene of `size` points, like Resize Mode in
    /// Xcode's DeviceHub, or returns it to the device screen when `size` is nil. Preview,
    /// screenshots and touches follow the scene while it lasts.
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        guard canResizeScreen else { throw DeviceHubError.capabilityUnavailable(L("app resizing on this simulator")) }
        guard !isChangingGeometry else { throw DeviceHubError.deviceNotReady(L("The simulator is moving")) }
        isChangingGeometry = true
        defer { isChangingGeometry = false }
        try await liftHeldTouches()
        guard let size else {
            await endResizing()
            return
        }
        let before = display.showsResizableScene ? try? display.pixelSize() : nil
        if let current = appResize?.session, current.isActive {
            try await current.resize(to: size)
        } else {
            let token = UUID()
            let session = try await SimulatorAppResize.start(identifier: identifier, size: size) { [weak self] in
                Task { await self?.resizingEnded(token) }
            }
            appResize = (session, token)
        }
        sceneSize.withLock { $0 = size }
        display.showResizableScene(true)
        await settleScene(changingFrom: before)
        guard appResize != nil else { throw SimulatorAppResize.endedByDevice }
    }

    private func endResizing() async {
        guard let current = appResize else { return }
        appResize = nil
        await current.session.stop()
        sceneSize.withLock { $0 = nil }
        display.showResizableScene(false)
        // SpringBoard animates the app back onto the device screen.
        try? await Task.sleep(for: .milliseconds(600))
    }

    /// The session ended without being asked, for example because the app quit.
    private func resizingEnded(_ token: UUID) {
        guard appResize?.token == token else { return }
        appResize = nil
        sceneSize.withLock { $0 = nil }
        display.showResizableScene(false)
    }

    /// The scene's framebuffer follows the app's relayout; wait until its size stops changing.
    private func settleScene(changingFrom before: (width: Int, height: Int)?) async {
        let start = ContinuousClock.now
        var previous: (width: Int, height: Int)?
        while ContinuousClock.now - start < .milliseconds(2500) {
            try? await Task.sleep(for: .milliseconds(100))
            guard let current = try? display.pixelSize() else { continue }
            let changed = before.map { $0 != current } ?? true
            if let previous, previous == current, changed || ContinuousClock.now - start > .milliseconds(800) { return }
            previous = current
        }
    }

    // MARK: Touch

    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {
        try await sendTouches(phase, at: [CGPoint(x: try SimulatorInput.coordinate(x), y: try SimulatorInput.coordinate(y))])
    }

    func touch(along paths: TouchPaths, duration: Duration) async throws {
        try await paths.play(over: duration) { phase, points in
            try await self.sendTouches(phase, at: points)
        }
    }

    private func sendTouches(_ phase: TouchPhase, at points: [CGPoint]) async throws {
        guard !isChangingGeometry else { throw DeviceHubError.deviceNotReady(L("The simulator is moving")) }
        if phase == .moved {
            // Also skips the moves of a gesture that another one has replaced.
            guard heldPoints.count == points.count else { return }
            // SimulatorKit drops drags less than a frame apart; wait instead of losing the position.
            let elapsed = ContinuousClock.now - lastMove
            if elapsed < .milliseconds(17) { try await Task.sleep(for: .milliseconds(17) - elapsed) }
            lastMove = .now
        }
        // A new gesture starts from a lifted finger, as on the device.
        if phase == .began { try await liftHeldTouches() }
        try await sendTouchMessage(phase, at: points)
        heldPoints = phase == .ended ? [] : points
    }

    private func liftHeldTouches() async throws {
        guard !heldPoints.isEmpty else { return }
        let held = heldPoints
        heldPoints = []
        try await sendTouchMessage(.ended, at: held)
    }

    func tap(x: Double, y: Double) async throws {
        try await sendTouch(.began, x: x, y: y)
        try await Task.sleep(for: .milliseconds(50))
        try await sendTouch(.ended, x: x, y: y)
    }

    func longPress(x: Double, y: Double, duration: Duration) async throws {
        try await sendTouch(.began, x: x, y: y)
        try await Task.sleep(for: duration)
        try await sendTouch(.ended, x: x, y: y)
    }

    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {
        _ = try SimulatorInput.coordinate(toX)
        _ = try SimulatorInput.coordinate(toY)
        let steps = max(Int(duration.timeInterval * 60), 2)
        try await sendTouch(.began, x: fromX, y: fromY)
        for step in 1...steps {
            let t = Double(step) / Double(steps)
            try await sendTouch(.moved, x: fromX + (toX - fromX) * t, y: fromY + (toY - fromY) * t)
        }
        try await sendTouch(.ended, x: toX, y: toY)
    }

    /// A digitizer event has room for two points, which is what `DeviceSummary.maximumTouches` allows.
    private func sendTouchMessage(_ phase: TouchPhase, at points: [CGPoint]) async throws {
        let points = points.map { display.digitizerPoint(display.framebufferOrientation.nativePoint($0)) }
        if let modernInput {
            try await modernInput.touch(phase, at: points, target: display.digitizerTarget)
            if phase == .ended { try await modernInput.drain() }
            return
        }
        // With a unit size, SimulatorKit's ratio is the normalized coordinate itself.
        let event = points.withUnsafeBufferPointer { points in
            bridge.mouseMessage(points.baseAddress!, points.count > 1 ? points.baseAddress! + 1 : nil,
                                SimulatorInput.touchTarget, SimulatorInput.eventType(for: phase),
                                CGSize(width: 1, height: 1), 0)
        }
        guard let message = event else {
            if phase == .moved { return }
            throw DeviceHubError.serviceFailed("SimulatorKit could not create a touch event")
        }
        try await send(message)
    }

    // MARK: Buttons

    func press(_ buttons: [HardwareButton], duration: Duration?) async throws {
        let buttons = try HardwareButton.iOSButtons(buttons, duration: duration, hasHomeButton: hasHomeButton)
        let hold = duration ?? SimulatorInput.defaultHold(buttons)
        if let button = buttons.first(where: { SimulatorInput.button($0) == nil }) {
            throw DeviceHubError.capabilityUnavailable(L("\(button.rawValue) on iOS"))
        }
        if let modernInput {
            try await HardwareButton.hold(buttons, for: hold) { button, down in
                guard let usage = button.usage else { return }
                try await modernInput.button(page: usage.page, code: usage.code, down: down)
            }
            try await modernInput.drain()
            return
        }
        try await HardwareButton.hold(buttons, for: hold) { button, down in
            guard let route = SimulatorInput.button(button) else { return }
            try await sendButton(route, direction: down ? SimulatorInput.down : SimulatorInput.up)
        }
    }

    private func sendButton(_ route: SimulatorInput.Button, direction: UInt32) async throws {
        let message = switch route {
        case .source(let source):
            bridge.buttonMessage(source, direction, SimulatorInput.buttonTarget)
        case .usage(let page, let code):
            bridge.arbitraryMessage(SimulatorInput.buttonTarget, page, code, direction)
        }
        guard let message else { throw DeviceHubError.serviceFailed("SimulatorKit could not create a button event") }
        try await send(message)
    }

    // MARK: Screen and apps

    func uiTree() async throws -> UITree { try await bridge.accessibility(identifier) }

    func activate(_ selector: UISelector) async throws {
        _ = try await bridge.accessibility(identifier, target: selector)
    }

    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery {
        let input = try DeviceTextInput(text)
        guard !isTypingText else { throw DeviceHubError.serviceFailed(L("Another text input is in progress on this simulator")) }
        isTypingText = true
        defer { isTypingText = false }
        guard modernInput != nil || bridge.keyboardMessage != nil else { throw DeviceHubError.capabilityUnavailable(L("Simulator keyboard input in this Xcode")) }
        if let target {
            _ = try await bridge.accessibility(identifier, target: target, focus: true)
            try await Task.sleep(for: .milliseconds(150))
        }
        switch input {
        case .keyboard(let keys):
            try await sendKeystrokes(keys)
            return .keys
        case .paste(let string):
            do { try await stagePasteboard(string) } catch { throw DeviceHubError.serviceFailed("\(error). No paste action was sent") }
            try await pasteFromEditMenu()
            return .paste
        }
    }

    private func pasteFromEditMenu() async throws {
        // Some runtimes expose the native action only by its localized title.
        if pasteLabels == nil {
            let root = try await SimulatorTools.simctl(["getenv", identifier, "SIMULATOR_ROOT"],
                                                      developerDirectory: bridge.developerDirectory)
            let kit = URL(fileURLWithPath: root).appendingPathComponent("System/Library/PrivateFrameworks/UIKitCore.framework")
            var labels: Set<String> = ["Paste"]
            for locale in Bundle(url: kit)?.localizations ?? [] {
                if let strings = Bundle(url: kit.appendingPathComponent("\(locale).lproj")) {
                    labels.insert(strings.localizedString(forKey: "Paste", value: "Paste", table: nil))
                }
            }
            pasteLabels = labels
        }
        func isPaste(_ item: UIElement) -> Bool {
            guard item.type == "Button" || item.type == "MenuItem" else { return false }
            return item.id == "paste:" || item.id == "com.apple.menu.paste" || pasteLabels?.contains(item.label ?? "") == true
        }
        // Never activate an app's own similarly named button when the edit menu fails to open.
        let existing = try await uiTree().elements.filter(isPaste)
        try await sendKeystrokes([DeviceKeystroke(code: 101, shift: false)]) // USB HID Keyboard Application (context menu).
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            let candidates = try await uiTree().elements.filter(isPaste)
            if candidates.count == 1, let item = candidates.first,
               !existing.contains(where: { $0.type == item.type && $0.id == item.id && $0.label == item.label }) {
                let selector = try UISelector(id: item.id, label: item.id == nil ? item.label : nil, elementType: item.type)
                try await activate(selector)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now < deadline
        throw DeviceHubError.serviceFailed("No unique Paste action appeared. Focus an editable field and inspect its edit menu")
    }

    /// The simulator pasteboard commands: CoreDevice's where Xcode offers them, `simctl` otherwise.
    /// `items` has the types of each item it holds now, without loading any of them; `simctl` cannot tell.
    private func pasteboardCommands() async throws
        -> (environment: [String: String], copy: [String], read: [String], items: [[String]]?) {
        let environment = ["DEVELOPER_DIR": bridge.developerDirectory]
        let coreDevice = ["devicectl", "device", "pasteboard"]
        let device = ["--device", identifier, "--quiet", "--timeout", "5"]
        let info = try? await HostCommand.run("/usr/bin/xcrun", coreDevice + ["info"] + device + ["--json-output", "-"],
                                              environment: environment)
        try Task.checkCancellation()
        guard let info else {
            return (environment, ["simctl", "pbcopy", identifier], ["simctl", "pbpaste", identifier], nil)
        }
        return (environment, coreDevice + ["copy"] + device,
                coreDevice + ["paste", "--type", "public.utf8-plain-text"] + device, Self.pasteboardItems(info))
    }

    /// The types of each item in `devicectl device pasteboard info`'s JSON, or nil when it has another shape.
    static func pasteboardItems(_ info: Data) -> [[String]]? {
        struct Info: Decodable {
            struct Flavor: Decodable { let type: String }
            struct Item: Decodable { let flavors: [Flavor] }
            struct Result: Decodable { let items: [Item] }
            let result: Result
        }
        return try? JSONDecoder().decode(Info.self, from: info).result.items.map { $0.flavors.map(\.type) }
    }

    /// What to load of an item. A copied link may come without the plain text that iOS adds to
    /// other rich copies, and an image counts only when it is what the item mainly is.
    static func pasteboardContent(_ types: [String]) -> (text: String?, image: String?) {
        (["public.utf8-plain-text", "public.url"].first(where: types.contains),
         types.first.flatMap { UTType($0)?.conforms(to: .image) == true ? $0 : nil })
    }

    /// A link is its text, or the property list `[URL, base URL, …]` that UIKit writes for one.
    static func pasteboardURL(_ data: Data) -> String {
        guard data.starts(with: Data("bplist".utf8)) else { return String(decoding: data, as: UTF8.self) }
        guard let archived = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              let text = archived.first as? String else { return "" }
        let base = archived.dropFirst().first as? String ?? ""
        return base.isEmpty ? text : URL(string: text, relativeTo: URL(string: base))?.absoluteString ?? text
    }

    func clipboard() async throws -> DeviceClipboard {
        let (environment, _, read, items) = try await pasteboardCommands()
        guard let items else {
            let text = String(decoding: try await HostCommand.run("/usr/bin/xcrun", read, environment: environment), as: UTF8.self)
            return DeviceClipboard(items: text.isEmpty ? [] : [.init(text: text)])
        }
        func load(_ type: String?, of index: Int) async throws -> Data {
            guard let type else { return Data() }
            let arguments = read.map { $0 == "public.utf8-plain-text" ? type : $0 } + ["--item", String(index)]
            return try await HostCommand.run("/usr/bin/xcrun", arguments, environment: environment)
        }
        var contents: [DeviceClipboard.Item] = []
        for (index, types) in items.enumerated() {
            let content = Self.pasteboardContent(types)
            let data = try await load(content.text, of: index)
            let text = content.text == "public.url" ? Self.pasteboardURL(data) : String(decoding: data, as: UTF8.self)
            let image = try await load(content.image, of: index)
            contents.append(.init(text: text, types: types,
                                  image: image.isEmpty ? nil : content.image.map { .init(type: $0, data: image) }))
        }
        return DeviceClipboard(items: contents)
    }

    /// A pasteboard of its own hands every item over at once and leaves this Mac's clipboard alone.
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard {
        guard try await pasteboardCommands().items != nil else {
            guard clipboard.items.allSatisfy({ $0.image == nil }) else {
                throw DeviceHubError.capabilityUnavailable(L("images on the simulator clipboard in this Xcode"))
            }
            let text = clipboard.joinedText
            try await stagePasteboard(text)
            return DeviceClipboard(items: [.init(text: text)])
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects(clipboard.items.map(Self.pasteboardItem))
        _ = try await HostCommand.run("/usr/bin/xcrun", ["devicectl", "device", "pasteboard", "transfer", "to", "--device", identifier,
                                                         "--host-pasteboard", pasteboard.name.rawValue, "--data-policy", "all-resolved",
                                                         "--quiet", "--timeout", "30"],
                                      environment: ["DEVELOPER_DIR": bridge.developerDirectory])
        let sent = pasteboard.pasteboardItems?.map { $0.types.first?.rawValue }
        guard try await pasteboardCommands().items?.map(\.first) == sent else {
            throw DeviceHubError.serviceFailed(L("The simulator clipboard does not hold what was sent"))
        }
        return clipboard
    }

    /// The image comes first: it is what the item mainly is.
    static func pasteboardItem(_ item: DeviceClipboard.Item) -> NSPasteboardItem {
        let copy = NSPasteboardItem()
        if let image = item.image, let data = image.data { copy.setData(data, forType: .init(image.type)) }
        if !item.text.isEmpty { copy.setString(item.text, forType: .string) }
        return copy
    }

    private func stagePasteboard(_ text: String) async throws {
        let (environment, copy, read, _) = try await pasteboardCommands()
        // Anonymous stdin keeps text out of process arguments and has no pipe buffer limit.
        guard let file = tmpfile() else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { fclose(file) }
        let handle = FileHandle(fileDescriptor: fileno(file), closeOnDealloc: false)
        let data = Data(text.utf8)
        try handle.write(contentsOf: data)
        try handle.seek(toOffset: 0)
        _ = try await HostCommand.run("/usr/bin/xcrun", copy, environment: environment, standardInput: handle)
        let staged = try await HostCommand.run("/usr/bin/xcrun", read, environment: environment)
        guard staged == data else {
            throw DeviceHubError.serviceFailed("Simulator clipboard verification failed")
        }
    }

    func sendKeystrokes(_ keys: [DeviceKeystroke]) async throws {
        func key(_ code: UInt32, down: Bool) async throws {
            if let modernInput { try await modernInput.key(code, down: down); return }
            guard let message = bridge.keyboardMessage?(code, down ? 1 : 2) else { throw DeviceHubError.serviceFailed("SimulatorKit could not create a keyboard event") }
            try await send(message)
        }
        for keyStroke in keys {
            do {
                try Task.checkCancellation()
                if keyStroke.shift { try await key(225, down: true) }
                try await key(keyStroke.code, down: true)
                try await key(keyStroke.code, down: false)
                if keyStroke.shift { try await key(225, down: false) }
            } catch {
                // Release modifiers on partial failures, and never replay partially typed text.
                try? await key(keyStroke.code, down: false)
                if keyStroke.shift { try? await key(225, down: false) }
                throw DeviceHubError.serviceFailed("Text input may have been partially delivered. Inspect describe_ui before retrying. \(error)")
            }
        }
        try await modernInput?.drain()
    }

    func screenshot() async throws -> CGImage {
        if let image = display.liveImage() { return image }
        // Pixels from before this session's registration may be stale; ask simctl for a fresh capture.
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneusekit-simulator-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try await SimulatorTools.simctl(["io", identifier, "screenshot", "--type=png", "--display", display.identifier, file.path],
                                        developerDirectory: bridge.developerDirectory)
        // Decode now: an image source reads lazily, and the file is removed on return.
        guard let data = try? Data(contentsOf: file),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw DeviceHubError.serviceFailed(L("simctl returned an unreadable screenshot"))
        }
        return try display.simctlScreenshotCorrection.image(image)
    }

    func launchApp(bundleID: String) async throws {
        guard !bundleID.isEmpty, !bundleID.hasPrefix("-") else {
            throw DeviceHubError.serviceFailed(L("Missing bundle identifier"))
        }
        try await SimulatorTools.simctl(["launch", "--terminate-running-process", identifier, bundleID],
                                        developerDirectory: bridge.developerDirectory)
    }

    func close() async {
        try? await liftHeldTouches()
        if let current = appResize {
            appResize = nil
            await current.session.stop()
            sceneSize.withLock { $0 = nil }
            display.showResizableScene(false)
        }
        vendorInput?.close()
        vendorInput = nil
        hid = nil
        modernInput?.close()
        display.close()
    }

    private func send(_ message: UnsafeMutableRawPointer) async throws {
        guard let hid else {
            free(message)
            throw DeviceHubError.connectionClosed
        }
        try await bridge.send(message, through: hid)
    }
}
