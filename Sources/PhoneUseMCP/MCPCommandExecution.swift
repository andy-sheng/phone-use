import CoreGraphics
import Foundation
import PhoneUseKit

/// Test seam at the existing shared-session boundary; production still uses DeviceHub.shared.
protocol MCPDeviceSession: Sendable {
    var device: DeviceSummary { get }
    var display: DisplayInfo { get }
    @MainActor func startScreenRecording(to destination: URL) async throws -> any ScreenRecordingSession
    var canRotate: Bool { get }
    var canFold: Bool { get }
    func rotate(_ direction: DeviceRotationDirection) async throws
    func setPosture(_ posture: SimulatorPosture) async throws
    var canResizeScreen: Bool { get }
    var screenSize: DeviceScreenSize? { get }
    func setScreenSize(_ size: DeviceScreenSize?) async throws
    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws
    func screenshot() async throws -> CGImage
    func tap(x: Double, y: Double) async throws
    func longPress(x: Double, y: Double, duration: Duration) async throws
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws
    func touch(along paths: TouchPaths, duration: Duration) async throws
    func press(_ buttons: [HardwareButton], duration: Duration?) async throws
    func launchApp(bundleID: String) async throws
    func uiTree() async throws -> UITree
    func activate(_ selector: UISelector) async throws
    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery
    func clipboard() async throws -> DeviceClipboard
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard
}

extension DeviceSession: MCPDeviceSession {}

struct MCPDeviceAccess: Sendable {
    let devices: @Sendable () async throws -> [DeviceSummary]
    let session: @Sendable (String) async throws -> any MCPDeviceSession
    var lockStatus: @Sendable (DeviceSummary) async -> DeviceLockStatus = { _ in DeviceLockStatus(.unknown) }
    var files: @Sendable (DeviceSummary) throws -> any DeviceFileAccess = { try DeviceFiles(device: $0) }
    var performance: @Sendable (DeviceSummary) async throws -> DevicePerformance = { try await $0.performance() }
    var diagnostics = MCPDiagnosticsAccess()
    var accessibilityTest: @Sendable (String, DaemonClient.AccessibilityRequest) async throws -> Data = { id, request in
        try await DeviceHub.shared.daemon().accessibilityTest(id, request)
    }
    var settings: @Sendable (DeviceSummary) async -> (any MCPAccessibilitySettings)? = { device in
        await DeviceSettings.resolve(for: device).map(LiveMCPAccessibilitySettings.init)
    }
    var webInspector: @Sendable (String, DaemonClient.WebInspectorRequest) async throws -> Data = { id, request in
        try await DeviceHub.shared.daemon().webInspector(id, request)
    }
    var webPreview: @Sendable (String, UInt16) async throws -> URL = { _, _ in
        throw ToolFailure(message: "Web preview discovery is not configured")
    }
    var installApp: @Sendable (URL, DeviceSummary) async throws -> Void = { file, device in
        try await DeviceHub.shared.installApp(from: file, on: device)
    }
    var simulatorDeveloper: @Sendable (SimulatorDeveloperAction, DeviceSummary) async throws -> Void = { command, device in
        try await command.run(on: device)
    }
    var operations = MCPDeviceOperations()
    var recordings = MCPRecordings()
    var previewWorkflow = MCPWebPreviewWorkflow()

    static let live = MCPDeviceAccess(devices: { try await DeviceHub.shared.devices() },
                                     session: { try await DeviceHub.shared.session(for: $0) },
                                     lockStatus: { await DeviceHub.shared.lockStatus(for: $0) },
                                     webPreview: { try await MCPWebPreview.url(deviceID: $0, port: $1) })

    func lockStatuses(for devices: [DeviceSummary]) async -> [DeviceLockStatus] {
        await withTaskGroup(of: (Int, DeviceLockStatus).self) { group in
            var statuses = Array(repeating: DeviceLockStatus(.unknown), count: devices.count)
            var pending = 0
            for (index, device) in devices.enumerated() where device.isReady {
                if pending == 4, let (finished, status) = await group.next() {
                    statuses[finished] = status
                    pending -= 1
                }
                group.addTask { (index, await lockStatus(device)) }
                pending += 1
            }
            for await (index, status) in group { statuses[index] = status }
            return statuses
        }
    }
}

private extension DeviceClipboard.Image {
    var mcpFields: [String: Any] {
        var fields: [String: Any] = ["type": type]
        fields["bytes"] = bytes
        if let size = pixelSize { fields.merge(["width": size.width, "height": size.height]) { _, new in new } }
        return fields
    }

    /// Scaled to a size agents can read text in; PNG keeps the transparency JPEG would paint black.
    var mcpContent: [String: Any]? {
        guard let preview = preview(maxPixels: 1280) else { return nil }
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(preview.alphaInfo)
        guard let data = isOpaque ? ImageEncoding.jpeg(preview) : ImageEncoding.png(preview) else { return nil }
        return ["type": "image", "data": data.base64EncodedString(), "mimeType": isOpaque ? "image/jpeg" : "image/png"]
    }
}

private extension DeviceLockStatus {
    func fields(canUnlock: Bool) -> [String: Any] {
        var fields: [String: Any] = ["lock_state": state.rawValue]
        if let passcodeRequired { fields["passcode_required"] = passcodeRequired }
        if let unlockedSinceBoot { fields["unlocked_since_boot"] = unlockedSinceBoot }
        if state == .locked {
            fields["unlock_hint"] = canUnlock && unlockedSinceBoot != false
                ? "Call unlock_device and check unlock_verified before launching apps or sending input."
                : "Ask the user to unlock the device before launching apps or sending input."
        }
        return fields
    }
}

extension MCPCommand {
    /// The most clipboard text one `read_clipboard` returns, as much as `type_text` accepts.
    static let clipboardLimit = 10_000
    /// The most clipboard images it shows.
    static let clipboardImages = 4
    /// The most images one `write_clipboard` takes.
    static let clipboardWrittenImages = 10

    static func resolve(_ query: String?, in devices: [DeviceSummary], requiresReady: Bool = true) throws -> DeviceSummary {
        let candidates: [DeviceSummary]
        if let query {
            let needle = query.lowercased()
            let exact = devices.filter { $0.hasIdentifier(query) || $0.name.lowercased() == needle }
            candidates = exact.isEmpty ? devices.filter { $0.name.lowercased().contains(needle) } : exact
        } else {
            candidates = devices.filter(\.isReady)
            if candidates.isEmpty, let attached = devices.first(where: \.isAttached) {
                throw DeviceHubError.deviceNotReady("\(attached.name) is not ready (\(attached.state.rawValue))")
            }
        }
        guard !candidates.isEmpty else { throw DeviceHubError.deviceNotFound(query ?? "<any ready device>") }
        guard candidates.count == 1 else {
            throw ToolFailure(message: "More than one device matches. Call list_devices and pass an explicit device identifier: \(candidates.map(\.udid).joined(separator: ", ")).")
        }
        guard !requiresReady || candidates[0].isReady else { throw DeviceHubError.deviceNotReady("\(candidates[0].name) is not ready (\(candidates[0].state.rawValue))") }
        return candidates[0]
    }

    func execute(access: MCPDeviceAccess, workspace: MCPWorkspaceAccess? = nil, caller: MCPCaller? = nil) async throws -> [String: Any] {
        switch action {
        case .listSimulatorOptions:
            let options = await SimulatorCreation.options()
            var output: [String: Any] = ["runtimes": try JSONSerialization.jsonObject(with: JSONEncoder().encode(options.runtimes))]
            if !options.problems.isEmpty {
                output["unavailable"] = options.problems.map { ["platform": $0.platform, "reason": $0.reason] }
            }
            return try mcpObject(output)
        case .createSimulator(let name, let deviceType, let runtime):
            let id = try await SimulatorCreation.create(name: name, deviceType: deviceType, runtime: runtime)
            return try mcpObject(["device": id])
        default: break
        }
        let devices = try await access.devices()
        let selection = await workspace?.selectedDevice()
        if case .listDevices = action {
            guard let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(devices)) as? [[String: Any]],
                  encoded.count == devices.count else { throw ToolFailure(message: "Could not encode device list") }
            let statuses = await access.lockStatuses(for: devices)
            let snapshots = SimulatorSnapshots.list()
            let rows = devices.enumerated().map { index, device in
                var occupancy: [String: Any] = [:]
                if let caller, let holder = caller.claims.occupant(of: device.id, for: caller.connection) {
                    occupancy["occupied_by"] = [holder.occupant.name, holder.occupant.detail].compactMap { $0 }.joined(separator: " · ")
                    occupancy["occupied_by_you"] = holder.isCaller
                }
                return Self.listRow(device, index: index, encoded: encoded, statuses: statuses, snapshots: snapshots,
                                    selection: selection, workspace: workspace).merging(occupancy) { _, new in new }
            }
            return ["content": [mcpText(try json(rows))], "structuredContent": ["devices": rows]]
        }
        let query = device ?? selection
        if case .selectDevice = action {
            let selected = try Self.resolve(device, in: devices, requiresReady: false)
            guard let workspace else { throw ToolFailure(message: "Device selection requires the PhoneUse app host.") }
            let activity = caller?.begin(selected)
            defer { activity?.end() }
            try await workspace.select(selected)
            return ["content": [mcpText("Selected \(selected.name). Call connect_device to connect.")],
                    "structuredContent": ["device": selected.udid, "selected": true, "state": selected.state.rawValue]]
        }
        if case .releaseDevice = action {
            let target = try Self.resolve(query, in: devices, requiresReady: false)
            guard let caller else { throw ToolFailure(message: "Device claims require the PhoneUse app host.") }
            let cleared = caller.claims.release(target.id, for: caller.connection)
            let message = cleared ? "Cleared your activity on \(target.name)." : "No activity to clear for this agent on \(target.name)."
            return ["content": [mcpText(message)], "structuredContent": ["device": target.udid, "released": cleared]]
        }
        let management: MCPManagement?
        if case .management(let op, _, _) = action { management = op } else { management = nil }
        let selected = try Self.resolve(query, in: devices, requiresReady: management == nil)
        if management?.needsIdentifier == true {
            guard let device, selected.hasIdentifier(device) else {
                throw ToolFailure(message: "Pass the exact target device identifier from list_devices.")
            }
        }
        let activity = caller?.begin(selected)
        var destination: String?
        defer { activity?.end(movingTo: destination) }
        let result = try await perform(selected: selected, access: access, workspace: workspace)
        if let caller, let management {
            switch management {
            case .remove, .deleteSnapshot:
                caller.claims.release(selected.id)
            default:
                // Resuming or hibernating a simulator, or booting or shutting down an emulator, gives it
                // a new identifier.
                destination = (result["structuredContent"] as? [String: Any])?["device"] as? String
            }
        }
        return result
    }

    private static func listRow(_ device: DeviceSummary, index: Int, encoded: [[String: Any]], statuses: [DeviceLockStatus],
                                snapshots: [SimulatorSnapshot], selection: String?, workspace: MCPWorkspaceAccess?) -> [String: Any] {
        if device.isHibernated {
            var row = encoded[index]
            if let snapshot = snapshots.first(where: { $0.id == device.deviceIdentifier }) {
                row.merge(MCPManagement.fields(snapshot)) { _, new in new }
                if snapshot.isBusy { row["busy"] = true }
            }
            return row.merging(["capabilities": ["start_simulator", "list_management_actions"],
                                "selected": device.udid == selection, "lock_state": "unknown"]) { _, new in new }
        }
        if device.stoppedAVDName != nil {
            return encoded[index].merging(["capabilities": (device.canStartSimulator ? ["start_simulator"] : []) + ["list_management_actions"],
                                           "selected": device.udid == selection, "lock_state": "unknown"]) { _, new in new }
        }
        var row = encoded[index].merging(statuses[index].fields(canUnlock: workspace?.unlock != nil)) { _, new in new }
        let source = snapshots.first { $0.resumedDevice?.caseInsensitiveCompare(device.udid) == .orderedSame }
        if let source { row["resumed_from"] = source.deviceID }
        var capabilities = ["screenshot", "describe_ui", "tap", "long_press", "swipe", "touch_path", "gesture", "button", "launch_app", "install_app",
                            "start_recording", "element_targeting"]
        if workspace?.unlock != nil { capabilities.append("unlock_device") }
        if device.isSimulator || device.isAndroid { capabilities += ["set_simulator_status_bar", "open_simulator_url"] }
        if device.isSimulator {
            capabilities.append("send_simulator_push")
            if SimulatorSnapshots.isEnabled { capabilities.append("hibernate_simulator") }
        }
        capabilities += ["list_management_actions", "run_accessibility_regression"]
        if !device.isAndroid { capabilities.append("voiceover_accessibility") }
        if !device.isAndroid && !device.isSimulator { capabilities += ["inspect_accessibility", "audit_accessibility", "navigate_accessibility"] }
        capabilities += ["type_text", "read_clipboard", "write_clipboard"]
        return row.merging(["capabilities": capabilities, "buttons": device.buttons.map(\.mcpName),
            "max_touches": device.maximumTouches, "selected": device.udid == selection,
            "ui_scope": device.isAndroid ? "active window accessibility" : device.isSimulator ? "accessibility" : "development-signed foreground app (get-task-allow=true); no element geometry",
            "coordinate_unit": device.isAndroid ? "pixels" : "points"]) { _, new in new }
    }

    private func perform(selected: DeviceSummary, access: MCPDeviceAccess, workspace: MCPWorkspaceAccess?) async throws -> [String: Any] {
        let exclusive: Bool
        switch action {
        case .touchPath, .touchPaths, .pinch, .geometry, .unlockDevice, .installApp, .accessibility: exclusive = true
        case .management(let op, _, _): exclusive = op != .available
        default: exclusive = false
        }
        try access.operations.enter(selected.id, exclusive: exclusive)
        defer { access.operations.leave(selected.id) }
        switch action {
        case .management(let op, let name, let directory):
            return try await op.execute(selected, name: name, directory: directory, recordings: access.recordings, workspace: workspace)
        case .unlockDevice:
            guard let unlock = workspace?.unlock else {
                throw ToolFailure(message: "Device unlock requires the PhoneUse app host.")
            }
            let result = try await unlock(selected)
            return try mcpObject(["device": selected.udid, "status": result.rawValue,
                                  "unlock_verified": result == .unlocked || result == .alreadyUnlocked])
        case .installApp(let file):
            try await access.installApp(file, selected)
            return try mcpObject(["device": selected.udid, "package": file.lastPathComponent, "installed": true])
        case .accessibility(let command):
            return try await command.execute(selected: selected, access: access)
        case .webInspector(let request):
            guard selected.isAndroid || !selected.isSimulator else {
                throw ToolFailure(message: "Web Inspector requires a physical iPhone or iPad, or an Android device or emulator.")
            }
            let data = try await access.webInspector(selected.udid, request)
            guard var result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ToolFailure(message: "Invalid Web Inspector reply.")
            }
            result["device"] = selected.udid
            return try mcpObject(result)
        case .settings(let command): return try await command.execute(selected)
        case .diagnostics(let command): return try await command.execute(selected, access: access.diagnostics)
        case .performance:
            let sample = try await access.performance(selected)
            guard var output = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any] else {
                throw ToolFailure(message: "Could not encode the performance sample.")
            }
            output["device"] = selected.udid
            return try mcpObject(output)
        case .simulatorDeveloper(let command):
            try await access.simulatorDeveloper(command, selected)
            return try mcpObject(["device": selected.udid, "applied": true])
        case .geometry(let change):
            switch change {
            case .screenSize:
                guard selected.isSimulator || selected.isAndroid else {
                    throw DeviceHubError.capabilityUnavailable("screen resizing on a physical iPhone or iPad")
                }
            case .posture:
                guard selected.isSimulator else { throw DeviceHubError.capabilityUnavailable("Folding on this device") }
            case .rotation: break
            }
            let session = try await access.session(selected.udid)
            switch change {
            case .rotation where !session.canRotate:
                throw DeviceHubError.capabilityUnavailable("Rotation on this device (physical iPhones and iPads need Xcode to read their orientation)")
            case .posture where !session.canFold: throw DeviceHubError.capabilityUnavailable("Folding on this simulator")
            case .screenSize where !session.canResizeScreen:
                throw DeviceHubError.capabilityUnavailable("app resizing on this simulator (needs an iOS 27 or later runtime and Xcode 27)")
            default: break
            }
            var output: [String: Any] = ["device": selected.udid]
            if let movie = try await access.recordings.finish(for: selected.id) { output["saved_recording"] = movie.metadata }
            let handled = try await workspace?.changeGeometry(selected, change) ?? false
            switch change {
            case .rotation(let direction):
                if !handled { try await session.rotate(direction) }
                output["direction"] = direction.rawValue
            case .posture(let posture):
                if !handled { try await session.setPosture(posture) }
                output["posture"] = posture.rawValue
            case .screenSize(let size):
                if !handled { try await session.setScreenSize(size) }
                if let size = session.screenSize ?? size {
                    output["requested_width"] = size.width
                    output["requested_height"] = size.height
                }
                output["resized"] = session.screenSize != nil
            }
            if selected.isAndroid {
                // Android coordinates and screenshots are display pixels.
                output["width"] = session.display.pixelWidth.rounded()
                output["height"] = session.display.pixelHeight.rounded()
                output["unit"] = "pixels"
                return try mcpObject(output)
            }
            output["width"] = session.display.pointWidth.rounded()
            output["height"] = session.display.pointHeight.rounded()
            output["unit"] = "points"
            return try mcpObject(output)
        default: break
        }
        if case .startRecording = action {
            let movie = try await access.recordings.start(device: selected.udid) { url in
                let session = try await access.session(selected.udid)
                return try await session.startScreenRecording(to: url)
            }
            return ["content": [mcpText("Started recording on \(selected.name). Call stop_recording with recording_id \(movie.id).")],
                    "structuredContent": movie.metadata]
        }
        if case .webPreview(let port) = action {
            let preview = await access.previewWorkflow.lookup(deviceID: selected.udid, port: port, probe: access.webPreview)
            guard let url = preview.url else { throw ToolFailure(message: preview.error ?? "Web preview unavailable") }
            return ["content": [mcpText("Live web preview for \(selected.name) at \(url.absoluteString)")],
                    "structuredContent": ["device": selected.udid, "url": url.absoluteString, "available": true,
                                          "browser_opened": false, "same_host_required": true,
                                          "web_preview": preview.status, "web_preview_pending": false]]
        }
        if let result = try await executeFiles(selected: selected, access: access) { return result }
        if case .connectDevice = action {
            guard let workspace else { throw ToolFailure(message: "Explicit device connection requires the PhoneUse app host.") }
            try await workspace.connect(selected)
            async let statusProbe = access.lockStatus(selected)
            let preview = await access.previewWorkflow.lookup(deviceID: selected.udid, probe: access.webPreview)
            var output: [String: Any] = ["device": selected.udid, "selected": true, "session_connected": true,
                                        "preview_requested": true, "first_frame_verified": false,
                                        "web_preview": preview.status, "web_preview_pending": preview.url == nil]
            let status = await statusProbe
            let lockFields = status.fields(canUnlock: workspace.unlock != nil)
            output.merge(lockFields) { _, new in new }
            var content = [mcpText("Connected to \(selected.name). Requested the native PhoneUse preview. Screen lock state: \(status.state.rawValue).")]
            if let hint = lockFields["unlock_hint"] as? String {
                content.append(mcpText(hint))
            } else if status.state == .unknown {
                content.append(mcpText("Inspect the current UI before launching an app or sending input."))
            }
            if let url = preview.url {
                output["next_required_action"] = "open_url"
                output["next_action_target"] = "client_browser"
                output["next_action_arguments"] = ["url": url.absoluteString]
                content.append(mcpText(MCPWebPreview.openInstruction(for: url)))
            } else if let error = preview.error {
                content.append(mcpText("Web preview unavailable. \(error) You can continue with device tools."))
            }
            return ["content": content, "structuredContent": output]
        }
        let session = try await access.session(selected.udid)
        let width = selected.isAndroid ? session.display.pixelWidth : session.display.pointWidth.rounded()
        let height = selected.isAndroid ? session.display.pixelHeight : session.display.pointHeight.rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0, width <= 32768, height <= 32768 else {
            throw ToolFailure(message: "Invalid display geometry. Reconnect the device before sending input.")
        }
        let unit = selected.isAndroid ? "pixels" : "points"
        let metadata: [String: Any] = ["device": selected.udid, "platform": selected.platform.rawValue,
            "connection": selected.connection, "width": width, "height": height, "unit": unit,
            "origin": "top-left", "coordinate_space": selected.isAndroid ? "display" : "native-portrait"]

        func point(_ x: Double, _ y: Double) throws -> (Double, Double) {
            guard (0...width).contains(x), (0...height).contains(y) else {
                throw ToolFailure(message: "Point (\(x), \(y)) is outside \(width)x\(height) \(unit). Capture screenshot again before retrying.")
            }
            return (x / width, y / height)
        }
        func touches(_ paths: [[CGPoint]]) throws -> TouchPaths {
            guard paths.count <= selected.maximumTouches else {
                throw ToolFailure(message: "\(selected.name) takes up to \(selected.maximumTouches) fingers at once, not \(paths.count).")
            }
            return try TouchPaths(paths.map { try $0.map { position in
                let (x, y) = try point(position.x, position.y)
                return CGPoint(x: x, y: y)
            } })
        }
        func screen() async throws -> [[String: Any]] {
            let image = try await session.screenshot()
            guard let scaled = ImageEncoding.resized(image, width: Int(width), height: Int(height)),
                  let jpeg = ImageEncoding.jpeg(scaled) else { throw ToolFailure(message: "Failed to encode screenshot") }
            return [["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"],
                    mcpText("Screen of \(selected.name): \(Int(width))x\(Int(height)) \(unit), origin top-left, \(metadata["coordinate_space"]!).")]
        }

        let path: [CGPoint]
        if case .touchPath(let points, _) = action {
            path = try points.map {
                let (x, y) = try point($0.x, $0.y)
                return CGPoint(x: x, y: y)
            }
        } else { path = [] }
        /// The gesture of several fingers, if this is one.
        let fingers: TouchPaths?
        switch action {
        case .touchPaths(let paths, _): fingers = try touches(paths)
        case .pinch(let pinch, _):
            if let center = pinch.center { _ = try point(center.x, center.y) }
            fingers = try touches(pinch.paths(width: width, height: height))
        default: fingers = nil
        }

        // Validate both endpoints and platform limits before delays or the first input event.
        switch action {
        case .tap(let x, let y, _), .longPress(let x, let y, _): _ = try point(x, y)
        case .swipe(let x1, let y1, let x2, let y2, _): _ = try point(x1, y1); _ = try point(x2, y2)
        case .button(let buttons, _):
            if let button = buttons.first(where: { !selected.buttons.contains($0) }) {
                throw ToolFailure(message: "\(selected.name) has no \(button.mcpName) button. It has \(selected.buttons.map(\.mcpName).joined(separator: ", ")).")
            }
        default: break
        }
        if case .screenshot = action { return ["content": try await screen(), "structuredContent": metadata] }
        if case .describeUI(let useJSON) = action {
            let tree = try await session.uiTree()
            let treeData = try JSONEncoder().encode(tree)
            let value = try JSONSerialization.jsonObject(with: treeData)
            return ["content": [mcpText(useJSON ? String(decoding: treeData, as: UTF8.self) : tree.outline)],
                    "structuredContent": ["device": selected.udid, "tree": value]]
        }
        if case .readClipboard = action {
            let clipboard = try await session.clipboard()
            var remaining = Self.clipboardLimit
            var images: [[String: Any]] = []
            let items = clipboard.items.enumerated().map { index, item in
                let text = item.text.prefix(remaining)
                remaining -= text.count
                var fields: [String: Any] = ["text": String(text), "characters": item.text.count, "types": item.types]
                if text.count < item.text.count { fields["truncated"] = true }
                if let image = item.image {
                    var details = image.mcpFields
                    let shown = images.count < 2 * Self.clipboardImages ? image.mcpContent : nil
                    if let shown { images += [mcpText("Image of item \(index + 1):"), shown] }
                    details["shown"] = shown != nil
                    fields["image"] = details
                }
                return fields
            }
            var output = try mcpObject(["device": selected.udid, "items": items])
            output["content"] = (output["content"] as? [[String: Any]] ?? []) + images
            return output
        }
        if case .writeClipboard(let text, let files) = action {
            let images = try files.map { file in
                guard let image = (try? Data(contentsOf: file)).flatMap(DeviceClipboard.Image.init(file:)) else {
                    throw ToolFailure(message: "\(file.path) is not a readable image file. The clipboard was not changed.")
                }
                return image
            }
            let clipboard = DeviceClipboard(items: (text.map { [.init(text: $0)] } ?? []) + images.map { .init(text: "", image: $0) })
            let held = try await session.setClipboard(clipboard)
            return try mcpObject(["device": selected.udid, "clipboard_replaced": true, "items": zip(clipboard.items, held.items).map { sent, item in
                var fields: [String: Any] = item.text.isEmpty ? [:] : ["characters": item.text.count]
                if let image = item.image { fields["image"] = image.mcpFields.merging(["compressed": image != sent.image]) { _, new in new } }
                return fields
            }])
        }

        if preDelay > .zero { try await Task.sleep(for: preDelay) }
        let summary: String
        switch action {
        case .tap(let x, let y, let duration):
            let (nx, ny) = try point(x, y)
            if let duration { try await session.longPress(x: nx, y: ny, duration: duration) }
            else { try await session.tap(x: nx, y: ny) }
            summary = "Tap input sent at (\(x), \(y))."
        case .longPress(let x, let y, let duration):
            let (nx, ny) = try point(x, y)
            try await session.longPress(x: nx, y: ny, duration: duration)
            summary = "Long-press input sent at (\(x), \(y))."
        case .swipe(let x1, let y1, let x2, let y2, let duration):
            let from = try point(x1, y1), to = try point(x2, y2)
            try await session.swipe(fromX: from.0, fromY: from.1, toX: to.0, toY: to.1, duration: duration)
            summary = "Swipe input sent from (\(x1), \(y1)) to (\(x2), \(y2))."
        case .touchPath(_, let duration):
            try await session.trace(path, duration: duration)
            summary = "Continuous touch sent through \(path.count) points."
        case .touchPaths(let paths, let duration):
            try await session.touch(along: fingers!, duration: duration)
            summary = "Continuous touch sent with \(paths.count) fingers."
        case .pinch(let pinch, let duration):
            try await session.touch(along: fingers!, duration: duration)
            summary = "Gesture input sent: \(pinch.direction.rawValue), finger distance scaled by \(pinch.scale)."
        case .gesture(let preset, let duration):
            let s = preset.stroke
            try await session.swipe(fromX: s.fromX, fromY: s.fromY, toX: s.toX, toY: s.toY, duration: duration)
            summary = "Gesture input sent: \(preset.rawValue)."
        case .button(let buttons, let duration):
            try await session.press(buttons, duration: duration)
            summary = "Button input sent: \(buttons.map(\.mcpName).joined(separator: " + "))."
        case .launchApp(let bundleID):
            try await session.launchApp(bundleID: bundleID)
            summary = "Launch request sent for \(bundleID)."
        case .activate(let selector):
            try await session.activate(selector)
            summary = "Element activation sent."
        case .typeText(let text, let target):
            switch try await session.typeText(text, target: target) {
            case .paste:
                summary = "Text pasted from the device clipboard (\(text.count) characters), which now holds it."
            case .keys:
                summary = "Text typed as hardware key events (\(text.count) characters). An active Chinese or Japanese input method may have composed the letters."
            }
        default: throw ToolFailure(message: "Unsupported action")
        }
        if postDelay > .zero { try await Task.sleep(for: postDelay) }
        var content = [mcpText(summary + " Verify the resulting UI with describe_ui or screenshot before the next action.")]
        var output: [String: Any] = ["device": selected.udid, "input_sent": true, "ui_change_verified": false]
        if returnScreen {
            do {
                try await Task.sleep(for: .milliseconds(600))
                content += try await screen()
                output["screen"] = metadata
            } catch {
                // A tool-level failure here would invite duplicate taps or partially typed text.
                content.append(mcpText("The action was sent, but the follow-up screenshot failed: \(error). Inspect the screen before retrying; do not repeat the action automatically."))
                output["screenshot_error"] = String(describing: error)
            }
        }
        return ["content": content, "structuredContent": output]
    }
}

extension MCPCommand {
    /// File operations resolve the shared device selection, but never start video or input.
    private func executeFiles(selected: DeviceSummary, access: MCPDeviceAccess) async throws -> [String: Any]? {
        switch action {
        case .listApps, .listSandboxFiles, .readSandboxFile, .downloadSandboxFile: break
        default: return nil
        }
        let files = try access.files(selected)
        func encoded<T: Encodable>(_ value: T) throws -> Any {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        }
        var output: [String: Any] = ["device": selected.udid]
        var content: String
        switch action {
        case .listApps(let search):
            let apps = try await files.apps().filter {
                guard let search else { return true }
                return $0.name.localizedCaseInsensitiveContains(search) || $0.bundleIdentifier.localizedCaseInsensitiveContains(search)
            }
            output["apps"] = try encoded(apps)
            content = try json(output)
        case .listSandboxFiles(let bundle, let path, let offset, let limit):
            let entries = try await files.list(bundleID: bundle, path: path)
            let page = Array(entries.dropFirst(offset).prefix(limit))
            output.merge(["bundle_id": bundle, "path": path, "files": try encoded(page), "total": entries.count,
                          "offset": offset]) { _, new in new }
            if offset + page.count < entries.count { output["next_offset"] = offset + page.count }
            content = try json(output)
        case .readSandboxFile(let bundle, let path):
            let text = try await files.readText(bundleID: bundle, path: path)
            output.merge(["bundle_id": bundle, "path": path, "encoding": "utf-8", "text": text]) { _, new in new }
            content = try json(output)
        case .downloadSandboxFile(let bundle, let path, let destination):
            try await files.download(bundleID: bundle, path: path, to: destination)
            output.merge(["bundle_id": bundle, "path": path, "local_path": destination.path]) { _, new in new }
            content = try json(output)
        default: return nil
        }
        return ["content": [mcpText(content)], "structuredContent": output]
    }
}

private func json(_ value: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
}

extension MCPDeviceSession {
    func touch(along paths: TouchPaths, duration: Duration) async throws {
        throw DeviceHubError.capabilityUnavailable("gestures of several fingers")
    }
    var canResizeScreen: Bool { false }
    var screenSize: DeviceScreenSize? { nil }
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        throw DeviceHubError.capabilityUnavailable("screen resizing")
    }
}
