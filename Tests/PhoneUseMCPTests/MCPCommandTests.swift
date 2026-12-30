import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseMCP
import PhoneUseKit

private func testDevice(_ id: String = "simulator:one", name: String = "iPhone", platform: String = "ios", connection: String = "simulator", version: String = "", state: String = "ready") throws -> DeviceSummary {
    try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
        "productVersion": version, "udid": id, "name": name, "platform": platform, "connection": connection, "state": state, "session": "open",
    ]))
}

private final class TestRecording: ScreenRecordingSession {
    let destination: URL
    var isRunning: Bool { true }
    init(destination: URL) { self.destination = destination }
    func stop() async throws -> URL {
        try Data("finished".utf8).write(to: destination, options: .withoutOverwriting)
        return destination
    }
}

private final class TestSession: MCPDeviceSession, @unchecked Sendable {
    let device: DeviceSummary
    let display: DisplayInfo
    let lock = NSLock()
    private var events: [String] = []
    var calls: [String] { lock.withLock { events } }
    var failCapture = false
    var failMove = false

    init(device: DeviceSummary? = nil, width: Double = 400, height: Double = 800, scale: Double = 1) throws {
        self.device = try device ?? testDevice()
        display = try JSONDecoder().decode(DisplayInfo.self, from: JSONSerialization.data(withJSONObject: [
            "pixelWidth": width, "pixelHeight": height, "pointScale": scale,
        ]))
    }
    private func append(_ value: String) { lock.withLock { events.append(value) } }
    func startScreenRecording(to destination: URL) async throws -> any ScreenRecordingSession {
        append("record")
        return TestRecording(destination: destination)
    }
    let canRotate = true
    let canFold = true
    func rotate(_ direction: DeviceRotationDirection) async throws { append("rotate " + direction.rawValue) }
    func setPosture(_ posture: SimulatorPosture) async throws { append("posture " + posture.rawValue) }
    var canResizeScreen = true
    private var chosenSize: DeviceScreenSize?
    var screenSize: DeviceScreenSize? { lock.withLock { chosenSize } }
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        append("size " + (size.map { "\($0.width)x\($0.height)" } ?? "reset"))
        lock.withLock { chosenSize = size }
    }
    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {
        append("\(phase) \(x),\(y)")
        if phase == .moved && failMove { throw DeviceHubError.connectionClosed }
    }
    func screenshot() async throws -> CGImage {
        append("screenshot")
        if failCapture { throw DeviceHubError.serviceFailed("capture failed") }
        return CGContext(data: nil, width: 4, height: 8, bitsPerComponent: 8, bytesPerRow: 16,
                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }
    func tap(x: Double, y: Double) async throws { append("tap \(x),\(y)") }
    func longPress(x: Double, y: Double, duration: Duration) async throws { append("hold \(x),\(y) \(duration)") }
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {
        append("swipe \(fromX),\(fromY) \(toX),\(toY) \(duration)")
    }
    private var touched: [TouchPaths] = []
    /// The fingers of each multi-touch gesture, back in points and rounded.
    var touches: [[[CGPoint]]] {
        lock.withLock { touched }.map { $0.fingers.map { $0.map {
            CGPoint(x: ($0.x * display.pointWidth).rounded(), y: ($0.y * display.pointHeight).rounded())
        } } }
    }
    func touch(along paths: TouchPaths, duration: Duration) async throws {
        append("touch \(paths.fingers.count) fingers \(duration)")
        lock.withLock { touched.append(paths) }
    }
    func press(_ buttons: [HardwareButton], duration: Duration?) async throws { append("button \(buttons.map(\.rawValue).joined(separator: "+"))") }
    func launchApp(bundleID: String) async throws { append("launch \(bundleID)") }
    func uiTree() async throws -> UITree {
        append("tree")
        return try JSONDecoder().decode(UITree.self, from: Data(#"{"elements":[],"truncated":false,"coordinateSpace":"accessibility-ui-points"}"#.utf8))
    }
    func activate(_ selector: UISelector) async throws { append("activate \(selector.id ?? selector.label ?? "substring")") }
    var delivery = TextDelivery.paste
    var held = DeviceClipboard(items: [])
    func clipboard() async throws -> DeviceClipboard {
        append("clipboard")
        return held
    }
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard {
        append("set clipboard")
        held = clipboard
        return clipboard
    }
    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery {
        append("type \(text) \(target?.id ?? "focused")")
        return delivery
    }
}

final class MCPCommandTests: XCTestCase {
    private func access(_ session: TestSession) -> MCPDeviceAccess {
        MCPDeviceAccess(devices: { [session.device] }, session: { _ in session })
    }
    private func request(_ tool: String, _ arguments: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
    }
    private func result(_ tool: String, _ arguments: [String: Any], session: TestSession) async throws -> [String: Any] {
        let reply = await MCPServer.handle(request(tool, arguments), access: access(session))
        return try XCTUnwrap(reply?["result"] as? [String: Any])
    }

    func testInstallUsesSelectedDeviceAndAbsoluteHostPathWithoutOpeningPreview() async throws {
        let device = try testDevice()
        var access = MCPDeviceAccess(devices: { [device] }, session: { _ in
            XCTFail("Installation opened a preview session")
            throw DeviceHubError.connectionClosed
        })
        access.installApp = { file, target in
            XCTAssertEqual(file.path, "/tmp/My Game.app")
            XCTAssertEqual(target.udid, device.udid)
        }
        XCTAssertThrowsError(try MCPCommand(name: "install_app", arguments: ["path": "My Game.app"]))
        let command = try MCPCommand(name: "install_app", arguments: ["path": "/tmp/My Game.app", "device": device.udid])
        let result = try await command.execute(access: access)
        XCTAssertEqual((result["structuredContent"] as? [String: Any])?["installed"] as? Bool, true)
    }

    func testInstallAcceptsOneLocalOrRemoteSource() throws {
        let link = "https://example.test/build?signature=abc"
        let command = try MCPCommand(name: "install_app", arguments: ["url": link])
        guard case .installApp(let url) = command.action else { return XCTFail("Expected an installation") }
        XCTAssertEqual(url.absoluteString, link)
        for arguments in [[:], ["path": "/tmp/app.apk", "url": link], ["url": "file:///tmp/app.apk"],
                          ["url": "ftp://example.test/app.ipa"], ["url": "https:///missing-host"]] {
            XCTAssertThrowsError(try MCPCommand(name: "install_app", arguments: arguments))
        }
    }

    func testSimulatorPushPreservesCustomPayloadAndUsesSpecifiedDeviceWithoutPreview() async throws {
        let first = try testDevice("simulator:first")
        let second = try testDevice("simulator:second")
        var access = MCPDeviceAccess(devices: { [first, second] }, session: { _ in
            XCTFail("A simulator push opened a preview session")
            throw DeviceHubError.connectionClosed
        })
        let payload: [String: Any] = ["aps": ["alert": "订单已发货"], "order": ["items": [2, 7]]]
        let expected = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        access.simulatorDeveloper = { command, target in
            XCTAssertEqual(target.udid, second.udid)
            guard case .push(let bundleID, let text) = command else { return XCTFail("Expected a simulator push") }
            XCTAssertEqual(bundleID, "com.example.shop")
            let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8))
            XCTAssertEqual(try JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys]), expected)
        }
        let command = try MCPCommand(name: "send_simulator_push", arguments: [
            "device": second.udid, "bundle_id": "com.example.shop", "payload": payload,
        ])
        let reply = try await command.execute(access: access)
        let output = try XCTUnwrap(reply["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["device"] as? String, second.udid)
        XCTAssertEqual(output["applied"] as? Bool, true)
    }

    func testSimulatorStatusBarPresetsAndURLDispatch() throws {
        let set = try MCPCommand(name: "set_simulator_status_bar", arguments: ["preset": "screenshot"])
        guard case .simulatorDeveloper(.screenshotStatusBar) = set.action else { return XCTFail("Expected screenshot preset") }
        let clear = try MCPCommand(name: "set_simulator_status_bar", arguments: ["preset": "clear"])
        guard case .simulatorDeveloper(.clearStatusBar) = clear.action else { return XCTFail("Expected clear") }
        let url = "myapp://orders/42?source=widget"
        let open = try MCPCommand(name: "open_simulator_url", arguments: ["url": url])
        guard case .simulatorDeveloper(.openURL(let received)) = open.action else { return XCTFail("Expected open URL") }
        XCTAssertEqual(received, url)
    }

    func testUnlockResolvesSelectedDeviceAndHasNoCredentialArguments() async throws {
        let device = try testDevice()
        let access = MCPDeviceAccess(devices: { [device] }, session: { _ in
            XCTFail("Unlock uses the app host"); throw DeviceHubError.connectionClosed
        })
        let workspace = MCPWorkspaceAccess(selectedDevice: { device.id }, select: { _ in }, connect: { _ in },
                                           unlock: { target in
            XCTAssertEqual(target.id, device.id)
            return .needsPasscode
        })
        XCTAssertThrowsError(try MCPCommand(name: "unlock_device", arguments: ["pin": "1234"]))
        let command = try MCPCommand(name: "unlock_device", arguments: [:])
        let reply = try await command.execute(access: access, workspace: workspace)
        let output = try XCTUnwrap(reply["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["status"] as? String, "needs_saved_pin")
        XCTAssertEqual(output["unlock_verified"] as? Bool, false)
    }

    func testWebInspectorRoutesPageEvaluationWithoutOpeningPreview() async throws {
        let device = try testDevice("usb-one", connection: "usb")
        var access = MCPDeviceAccess(devices: { [device] }, session: { _ in
            XCTFail("Web Inspector should use the device worker directly")
            throw DeviceHubError.connectionClosed
        })
        let token = UUID().uuidString
        access.webInspector = { id, request in
            XCTAssertEqual(id, device.udid)
            guard case .evaluate(let session, let expression) = request else {
                XCTFail("Expected Web Inspector evaluation"); throw DeviceHubError.connectionClosed
            }
            XCTAssertEqual(session, token)
            XCTAssertEqual(expression, "document.title")
            return Data(#"{"type":"string","value":"Fixture"}"#.utf8)
        }
        let command = try MCPCommand(name: "evaluate_web_javascript", arguments: [
            "device": device.udid, "session_id": token, "expression": "document.title",
        ])
        let result = try await command.execute(access: access)
        let output = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["device"] as? String, device.udid)
        XCTAssertEqual(output["value"] as? String, "Fixture")
    }

    func testWebInspectorAcceptsAndroidButNotIOSSimulators() async throws {
        let android = try testDevice("android:emulator-5554", platform: "android", connection: "usb")
        let simulator = try testDevice()
        var access = MCPDeviceAccess(devices: { [android, simulator] }, session: { _ in
            XCTFail("Web Inspector should not open a device preview"); throw DeviceHubError.connectionClosed
        })
        access.webInspector = { id, request in
            XCTAssertEqual(id, android.udid)
            guard case .list = request else { XCTFail("Expected a page listing"); throw DeviceHubError.connectionClosed }
            return Data(#"{"pages":[{"page_id":"chrome_devtools_remote/TAB1","bundle_id":"com.android.chrome"}]}"#.utf8)
        }
        let result = try await MCPCommand(name: "list_web_pages", arguments: ["device": android.udid]).execute(access: access)
        let output = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual((output["pages"] as? [[String: Any]])?.first?["bundle_id"] as? String, "com.android.chrome")
        do {
            _ = try await MCPCommand(name: "list_web_pages", arguments: ["device": simulator.udid]).execute(access: access)
            XCTFail("iOS simulators have no Web Inspector backend")
        } catch let failure as ToolFailure {
            XCTAssertTrue(failure.message.contains("Android"))
        }
    }

    func testWebProtocolPreservesNestedParametersAndRejectsInvalidRequests() throws {
        let token = UUID().uuidString
        let args: [String: Any] = ["session_id": token, "method": "Debugger.setBreakpoint",
                                   "params": ["location": ["scriptId": "7", "lineNumber": 2]], "target": "page:1"]
        let command = try MCPCommand(name: "send_web_command", arguments: args)
        guard case .webInspector(.command(let session, let method, let data, let target)) = command.action else {
            return XCTFail("Expected native protocol command")
        }
        XCTAssertEqual(session, token)
        XCTAssertEqual(method, "Debugger.setBreakpoint")
        XCTAssertEqual(target, "page:1")
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? NSDictionary), args["params"] as? NSDictionary)
        for bad in [["method": "DOM"], ["params": [1]], ["params": NSNull()]] as [[String: Any]] {
            XCTAssertThrowsError(try MCPCommand(name: "send_web_command", arguments: args.merging(bad) { _, new in new }))
        }
    }

    func testCatalogAndLegacyAliases() throws {
        let reply = MCPServer.localReply(to: ["id": 1, "method": "tools/list"])!
        let tools = (reply["result"] as! [String: Any])["tools"] as! [[String: Any]]
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, Set(MCPManagement.allCases.map(\.rawValue)).union(MCPDiagnosticsCommand.names).union(["list_simulator_options", "create_simulator", "rotate_simulator", "set_simulator_posture", "set_screen_size", "set_simulator_status_bar", "open_simulator_url", "send_simulator_push", "touch_path", "get_device_settings", "set_appearance", "set_location", "set_audio", "select_device", "connect_device", "release_device", "get_web_preview", "describe_web_protocol", "send_web_command", "read_web_events", "read_web_data", "get_web_dom", "get_web_css_styles", "start_web_network", "get_web_response_body", "reload_web_page", "list_web_pages", "attach_web_page", "read_web_console", "evaluate_web_javascript", "detach_web_page", "list_devices", "unlock_device", "start_recording", "stop_recording", "screenshot", "get_performance", "describe_ui", "read_clipboard", "write_clipboard", "inspect_accessibility", "audit_accessibility", "navigate_accessibility", "voiceover_accessibility", "run_accessibility_regression", "tap", "long_press", "swipe", "gesture", "button", "launch_app", "install_app", "type_text", "list_apps", "list_sandbox_files", "read_sandbox_file", "download_sandbox_file"]))
        XCTAssertNotNil(MCPServer.encode(reply), "every schema must remain JSON serializable")
        let handoffTools = tools.filter { ($0["description"] as? String)?.contains("handoff") == true }
        XCTAssertEqual(handoffTools.compactMap { $0["name"] as? String }, ["connect_device"])
        for name in ["get_screen", "press_button", "ui", "snapshot_ui"] {
            XCTAssertNoThrow(try MCPCommand(name: name, arguments: name == "press_button" ? ["button": "home"] : [:]))
        }
    }

    func testAccessibilityTestsUseOnlyThePhysicalDeviceService() async throws {
        let phone = try testDevice("usb-phone", connection: "usb")
        let session = try TestSession(device: phone)
        var access = access(session)
        access.accessibilityTest = { id, request in
            XCTAssertEqual(id, phone.udid)
            switch request {
            case .inspect(let backward, let limit, let includeValue, let includeSpoken):
                XCTAssertTrue(backward)
                XCTAssertEqual(limit, 3)
                XCTAssertFalse(includeValue)
                XCTAssertFalse(includeSpoken)
                return Data(#"{"elements":[{"label":"Save"}],"truncated":true}"#.utf8)
            case .audit(let checks):
                XCTAssertEqual(checks, [.hitRegion, .description])
                return Data(#"{"checks":["hit_region","description"],"issue_count":1}"#.utf8)
            default:
                XCTFail("Unexpected request \(request)")
                return Data("{}".utf8)
            }
        }
        let inspect = await MCPServer.handle(request("inspect_accessibility", ["direction": "backward", "limit": 3]), access: access)
        let audit = await MCPServer.handle(request("audit_accessibility", ["checks": ["hit_region", "description"]]), access: access)
        let rows = try XCTUnwrap((inspect?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        XCTAssertEqual(rows["device"] as? String, phone.udid)
        XCTAssertEqual((rows["elements"] as? [[String: String]])?.first?["label"], "Save")
        let report = try XCTUnwrap((audit?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        XCTAssertEqual(report["issue_count"] as? Int, 1)
        XCTAssertTrue(session.calls.isEmpty)
        let tree = await MCPServer.handle(request("describe_ui", [:]), access: access)
        XCTAssertNil((tree?["result"] as? [String: Any])?["isError"])
        XCTAssertEqual(session.calls, ["tree"])
    }

    func testAccessibilityGuardrailsAndDiscovery() async throws {
        let phone = try testDevice("phone", connection: "usb")
        for device in [phone, try testDevice(), try testDevice("android:one", platform: "android", connection: "usb")] {
            let session = try TestSession(device: device)
            var access = access(session)
            access.lockStatus = { _ in DeviceLockStatus(.locked) }
            access.accessibilityTest = { _, _ in
                XCTFail("Should reject before testing")
                throw DeviceHubError.connectionClosed
            }
            let list = try await result("list_devices", [:], session: session)
            let rows = (list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
            let capabilities = try XCTUnwrap(rows?.first?["capabilities"] as? [String])
            for name in ["inspect_accessibility", "audit_accessibility"] {
                XCTAssertEqual(capabilities.contains(name), device.id == phone.id)
                let reply = await MCPServer.handle(request(name, [:]), access: access)
                let result = try XCTUnwrap(reply?["result"] as? [String: Any])
                XCTAssertEqual(result["isError"] as? Bool, true)
                let message = (result["content"] as? [[String: String]])?.first?["text"] ?? ""
                XCTAssertTrue(message.contains(device.id == phone.id ? "Unlock" : "physical"), message)
            }
        }
        for bad in [0, 51, 2.5, true, "1", NSNull()] as [Any] {
            XCTAssertThrowsError(try MCPCommand(name: "inspect_accessibility", arguments: ["limit": bad]))
        }
        XCTAssertThrowsError(try MCPCommand(name: "inspect_accessibility", arguments: ["direction": "next"]))
        XCTAssertThrowsError(try MCPCommand(name: "describe_ui", arguments: ["allow_focus": true]))
        for bad in [[], ["contrast", "contrast"], ["unknown"], ["contrast", 1], "contrast", NSNull()] as [Any] {
            XCTAssertThrowsError(try MCPCommand(name: "audit_accessibility", arguments: ["checks": bad]))
        }
        for tool in MCPToolCatalog.definitions where (tool["name"] as? String)?.hasSuffix("_accessibility") == true {
            XCTAssertEqual((tool["annotations"] as? [String: Bool])?["readOnlyHint"], false)
        }
    }

    func testInvalidArgumentsAreRejectedBeforePreparingOrOpeningDevices() async throws {
        let session = try TestSession()
        let invalid: [(String, [String: Any])] = [
            ("attach_web_page", [:]), ("evaluate_web_javascript", ["session_id": UUID().uuidString]),
            ("read_web_console", ["session_id": UUID().uuidString, "after": -1]),
            ("read_web_console", ["session_id": UUID().uuidString, "after": 1.5]),
            ("detach_web_page", ["session_id": "invalid"]),
            ("create_simulator", [:]), ("create_simulator", ["runtime": "iOS"]),
            ("create_simulator", ["device_type": "iPhone", "runtime": 17]),
            ("list_simulator_options", ["device": "unrelated"]),
            ("set_audio", [:]), ("set_audio", ["volume": true]), ("set_audio", ["volume": 42.5]),
            ("set_location", [:]), ("set_location", ["latitude": 25, "longitude": 190]),
            ("set_location", ["preset": "Apple", "longitude": 10]), ("set_location", ["clear": false]),
            ("set_location", ["gpx_path": "relative.gpx"]), ("set_location", ["gpx_path": "/tmp/a.gpx", "rate": 2, "speed_kmh": 5]),
            ("set_location", ["gpx_path": "/tmp/a.gpx", "rate": 0]), ("set_location", ["gpx_path": "/tmp/a.gpx", "loop": 1]),
            ("set_location", ["gpx_path": "/tmp/a.gpx", "latitude": 1]),
            ("set_appearance", ["reduce_motion": 1]), ("set_appearance", ["style": "dark", "voice_over": false]),
            ("set_appearance", ["color_filter": "invalid"]), ("rotate_simulator", ["direction": "up"]),
            ("set_simulator_status_bar", [:]), ("set_simulator_status_bar", ["preset": "default"]),
            ("open_simulator_url", ["url": "relative/path"]),
            ("send_simulator_push", ["bundle_id": "com.example.app", "payload": "{}"]),
            ("send_simulator_push", ["bundle_id": "com.example.app", "payload": ["aps": "invalid"]]),
            ("send_simulator_push", ["payload": ["aps": [:]]]),
            ("set_simulator_posture", ["posture": "left"]), ("collect_sysdiagnose", ["directory": "relative"]),
            ("touch_path", ["points": [["x": 0, "y": 0], ["x": true, "y": 1]]]),
            ("touch_path", ["points": [["x": 0, "y": 1]]]),
            ("stop_recording", [:]), ("stop_recording", ["recording_id": "invalid"]),
            ("select_device", [:]), ("connect_device", ["device": 7]),
            ("tap", ["x": true, "y": 20]), ("tap", ["x": Double.nan, "y": 20]),
            ("tap", ["x": "2", "y": 20]), ("tap", ["x": 2, "y": 20, "device": 7]),
            ("tap", ["x": 2, "y": 20, "return_screen": 1]),
            ("tap", ["x": 2, "y": 20, "post_delay": -1]),
            ("tap", ["x": 2, "y": 20, "duraton": 1]),
            ("tap", ["x": 2, "y": 20, "id": "save"]),
            ("tap", ["label": "Save", "id": "save"]),
            ("long_press", ["x": 2, "y": 20, "duration": 0]),
            ("long_press", ["x": 2, "y": 20, "duration": 0.8, "duration_ms": 800]),
            ("long_press", ["x": 2, "y": 20, "duration_ms": "bad"]),
            ("long_press", ["x": 2, "y": 20, "duration_ms": 1.5]),
            ("gesture", ["preset": "rotate-cw"]),
            ("gesture", ["preset": "scroll-up", "scale": 2]),
            ("gesture", ["preset": "pinch-out", "scale": 0.5]), ("gesture", ["preset": "pinch-in", "scale": 2]),
            ("gesture", ["preset": "pinch-out", "scale": 11]), ("gesture", ["preset": "pinch-in", "scale": 0]),
            ("gesture", ["preset": "pinch-out", "scale": "2"]), ("gesture", ["preset": "pinch-out", "radius": 0]),
            ("gesture", ["preset": "pinch-out", "center_x": 200]),
            ("touch_path", [:]),
            ("touch_path", ["fingers": [[["x": 1, "y": 1], ["x": 2, "y": 2]]]]),
            ("touch_path", ["fingers": [[["x": 1, "y": 1], ["x": 2, "y": 2]], [["x": 1, "y": 1]]]]),
            ("touch_path", ["fingers": Array(repeating: Array(repeating: ["x": 1, "y": 1], count: 200), count: 2)]),
            ("touch_path", ["points": [["x": 1, "y": 1], ["x": 2, "y": 2]],
                            "fingers": Array(repeating: [["x": 1, "y": 1], ["x": 2, "y": 2]], count: 2)]),
            ("swipe", ["start_x": 2, "start_y": 20, "to_x": 10, "to_y": 100]),
            ("type_text", ["text": "abc\u{0000}中文"]),
            ("type_text", ["text": String(repeating: "中", count: 10_001)]), ("type_text", ["text": ""]),
        ]
        for (tool, args) in invalid {
            let reply = await MCPServer.handle(request(tool, args), prepare: { XCTFail("must validate first") }, access: access(session))
            XCTAssertEqual((reply?["result"] as? [String: Any])?["isError"] as? Bool, true, "\(tool) \(args)")
        }
        XCTAssertTrue(session.calls.isEmpty)
    }

    func testRecordingCanBeFinalizedAfterDiscoveryAndDaemonBecomeUnavailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try TestSession()
        var live = access(session)
        live.recordings = MCPRecordings(directory: directory)
        let start = request("start_recording", ["device": session.device.udid])
        let reply = await MCPServer.handle(start, access: live)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        let metadata = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        let id = try XCTUnwrap(metadata["recording_id"] as? String)
        let path = try XCTUnwrap(metadata["local_path"] as? String)
        XCTAssertEqual(metadata["device"] as? String, session.device.udid)
        let duplicate = await MCPServer.handle(start, access: live)
        XCTAssertEqual((duplicate?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(session.calls, ["record"])

        let offline = MCPDeviceAccess(devices: { throw DeviceHubError.connectionClosed },
                                      session: { _ in throw DeviceHubError.connectionClosed }, recordings: live.recordings)
        let stop = request("stop_recording", ["recording_id": id])
        let saved = await MCPServer.handle(stop, prepare: { throw DeviceHubError.connectionClosed }, access: offline)
        let savedResult = try XCTUnwrap(saved?["result"] as? [String: Any])
        XCTAssertEqual((savedResult["structuredContent"] as? [String: Any])?["local_path"] as? String, path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "finished")
        let stale = await MCPServer.handle(stop, access: offline)
        XCTAssertEqual((stale?["result"] as? [String: Any])?["isError"] as? Bool, true)

        let restarted = await MCPServer.handle(start, access: live)
        let next = try XCTUnwrap((restarted?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        XCTAssertNotEqual(next["recording_id"] as? String, id)
        await live.recordings.finishBeforeTermination()?.value
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(next["local_path"] as? String)))
    }

    func testPathKeepsContactAcrossCornersAndValidatesBeforePress() async throws {
        let session = try TestSession()
        let points = [["x": 40, "y": 80], ["x": 200, "y": 80], ["x": 200, "y": 400]]
        let invalid = try await result("touch_path", ["points": points + [["x": 500, "y": 0]]], session: session)
        XCTAssertEqual(invalid["isError"] as? Bool, true)
        XCTAssertTrue(session.calls.isEmpty)
        let ok = try await result("touch_path", ["points": points, "duration": 0.01], session: session)
        XCTAssertNil(ok["isError"])
        XCTAssertEqual(session.calls, ["began 0.1,0.1", "moved 0.5,0.1", "moved 0.5,0.5", "ended 0.5,0.5"])

        session.failMove = true
        let failed = try await result("touch_path", ["points": points, "duration": 0.01], session: session)
        XCTAssertEqual(failed["isError"] as? Bool, true)
        XCTAssertEqual(session.calls.last, "ended 0.1,0.1")
    }

    func testPinchesMoveTwoFingersAcrossTheirCentre() async throws {
        let session = try TestSession()
        for arguments: [String: Any] in [["preset": "pinch-out"], ["preset": "pinch-in", "duration": 1],
                                         ["preset": "pinch-out", "scale": 3, "radius": 20, "center_x": 100, "center_y": 600]] {
            let sent = try await result("gesture", arguments, session: session)
            XCTAssertNil(sent["isError"], "\(sent)")
        }
        XCTAssertEqual(session.calls, ["touch 2 fingers 0.5 seconds", "touch 2 fingers 1.0 seconds", "touch 2 fingers 0.5 seconds"])
        func points(_ values: [(Int, Int)]) -> [CGPoint] { values.map { CGPoint(x: $0.0, y: $0.1) } }
        // A 400 x 800 screen: 80 to 160 points from the centre, and back from 160 to 80.
        XCTAssertEqual(session.touches, [
            [points([(257, 343), (313, 287)]), points([(143, 457), (87, 513)])],
            [points([(313, 287), (257, 343)]), points([(87, 513), (143, 457)])],
            [points([(114, 586), (142, 558)]), points([(86, 614), (58, 642)])],
        ])
    }

    func testFingersThatWouldLeaveTheScreenAreRefusedBeforeInput() async throws {
        let session = try TestSession()
        let refused: [(String, [String: Any])] = [
            ("gesture", ["preset": "pinch-out", "center_x": 500, "center_y": 400]),
            ("gesture", ["preset": "pinch-out", "center_x": 5, "center_y": 400]),
            ("gesture", ["preset": "pinch-out", "radius": 150]),
            ("touch_path", ["fingers": [[["x": 1, "y": 1], ["x": 2, "y": 2]], [["x": 1, "y": 1], ["x": 500, "y": 2]]]]),
        ]
        for (tool, arguments) in refused {
            let reply = try await result(tool, arguments, session: session)
            XCTAssertEqual(reply["isError"] as? Bool, true, "\(tool) \(arguments)")
        }
        XCTAssertTrue(session.calls.isEmpty)
    }

    func testAPinchNearTheEdgeStaysOnTheScreen() throws {
        let paths = try MCPPinch(.apart, center: CGPoint(x: 60, y: 400)).paths(width: 400, height: 800)
        XCTAssertTrue(paths.joined().allSatisfy { $0.x >= 19.9 }, "\(paths)")
        let distances = (0...1).map { hypot(paths[0][$0].x - paths[1][$0].x, paths[0][$0].y - paths[1][$0].y) }
        XCTAssertEqual(distances[1] / distances[0], 2, accuracy: 0.001)
    }

    func testSeveralFingersFollowTheirOwnPathsWithinTheDevicesLimit() async throws {
        let session = try TestSession()
        let pan = [[["x": 100, "y": 400], ["x": 100, "y": 200]], [["x": 300, "y": 400], ["x": 300, "y": 300], ["x": 300, "y": 200]]]
        let sent = try await result("touch_path", ["fingers": pan, "duration": 0.2], session: session)
        XCTAssertNil(sent["isError"], "\(sent)")
        XCTAssertEqual(session.touches, [pan.map { $0.map { CGPoint(x: $0["x"]!, y: $0["y"]!) } }])

        // A simulator's digitizer event has two points; an iPhone's report has five slots.
        let three = try await result("touch_path", ["fingers": pan + [pan[0]]], session: session)
        XCTAssertEqual(three["isError"] as? Bool, true)
        XCTAssertEqual(session.touches.count, 1)
        let phone = try TestSession(device: testDevice("physical", connection: "usb"))
        let accepted = try await result("touch_path", ["fingers": pan + [pan[0]]], session: phone)
        XCTAssertNil(accepted["isError"], "\(accepted)")
        let list = try await result("list_devices", [:], session: phone)
        let rows = (list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
        XCTAssertEqual(rows?.first?["max_touches"] as? Int, 5)
    }

    func testExclusiveDeviceOperationAllowsOtherTargetsAndReleasesAfterUse() throws {
        let operations = MCPDeviceOperations()
        try operations.enter("A", exclusive: false)
        try operations.enter("A", exclusive: false)
        operations.leave("A")
        XCTAssertThrowsError(try operations.enter("A", exclusive: true))
        operations.leave("A")
        try operations.enter("A", exclusive: true)
        XCTAssertThrowsError(try operations.enter("A", exclusive: false))
        try operations.enter("B", exclusive: true)
        operations.leave("B")
        operations.leave("A")
        try operations.enter("A", exclusive: false)
        operations.leave("A")
    }

    func testHibernationToolTakesAnOptionalSnapshotName() throws {
        let tool = try XCTUnwrap(MCPToolCatalog.definitions.first { $0["name"] as? String == "hibernate_simulator" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["device"])
        XCTAssertNotNil((schema["properties"] as? [String: Any])?["name"])
        XCTAssertEqual((tool["annotations"] as? [String: Any])?["destructiveHint"] as? Bool, true)
        guard case .management(.hibernate, let name, _) = try MCPCommand(name: "hibernate_simulator",
                                                                          arguments: ["device": "simulator:A", "name": "Wardrobe"]).action,
              case .management(.hibernate, nil, _) = try MCPCommand(name: "hibernate_simulator", arguments: ["device": "simulator:A"]).action else {
            return XCTFail("hibernate_simulator must parse as management")
        }
        XCTAssertEqual(name, "Wardrobe")
        let deletion = try XCTUnwrap(MCPToolCatalog.definitions.first { $0["name"] as? String == "delete_simulator_snapshot" })
        XCTAssertEqual((deletion["inputSchema"] as? [String: Any])?["required"] as? [String], ["device"])
    }

    func testInstalledEmulatorsAreListedAndManagedByTheirAVD() async throws {
        func emulator(_ udid: String, _ state: String, _ simulatorState: String) throws -> DeviceSummary {
            try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
                "udid": udid, "avd": "Pixel_9", "name": "Pixel 9", "platform": "android", "connection": "emulator",
                "productVersion": "16", "state": state, "simulatorState": simulatorState, "session": "closed",
            ]))
        }
        let off = try emulator("avd:Pixel_9", "disconnected", "Shutdown")
        let booted = try emulator("android:emulator-5554", "ready", "Booted")
        let offActions = await MCPManagement.available(for: off)
        XCTAssertEqual(offActions, [.start, .rename, .erase, .remove, .finder])
        let bootedActions = await MCPManagement.available(for: booted)
        XCTAssertEqual(bootedActions, [.shutdown, .restart, .rename, .erase, .remove, .finder, .sysdiagnose])

        let reply = await MCPServer.handle(request("list_devices", [:]),
                                           access: MCPDeviceAccess(devices: { [off] }, session: { _ in throw DeviceHubError.connectionClosed }))
        let content = try XCTUnwrap((reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])
        let row = try XCTUnwrap((content["devices"] as? [[String: Any]])?.first)
        XCTAssertEqual(row["udid"] as? String, "avd:Pixel_9")
        XCTAssertEqual(row["simulatorState"] as? String, "Shutdown")
        XCTAssertEqual(row["capabilities"] as? [String], ["start_simulator", "list_management_actions"])

        // Its AVD still names an emulator that has booted meanwhile.
        XCTAssertEqual(try MCPCommand.resolve("avd:Pixel_9", in: [booted]).udid, booted.udid)
        XCTAssertThrowsError(try MCPCommand.resolve("avd:Pixel_9", in: [off]), "It has not booted")
        XCTAssertEqual(try MCPCommand.resolve("avd:Pixel_9", in: [off], requiresReady: false).udid, off.udid)
    }

    func testManagementRequiresExactTargetsAndGeometryUsesSelectedSession() async throws {
        let session = try TestSession()
        for tool in ["erase_simulator", "delete_simulator", "unpair_device", "hibernate_simulator", "delete_simulator_snapshot"] {
            XCTAssertThrowsError(try MCPCommand(name: tool, arguments: [:]))
            let bad = try await result(tool, ["device": session.device.name], session: session)
            XCTAssertEqual(bad["isError"] as? Bool, true)
        }
        let changed = try await result("rotate_simulator", ["direction": "right"], session: session)
        XCTAssertEqual((changed["structuredContent"] as? [String: Any])?["width"] as? Double, 400)
        _ = try await result("set_simulator_posture", ["posture": "partiallyOpen"], session: session)
        XCTAssertEqual(session.calls, ["rotate right", "posture partiallyOpen"])
        let android = try TestSession(device: testDevice("android:one", platform: "android", connection: "usb"), width: 1080, height: 2400)
        let turned = try await result("rotate_simulator", ["direction": "left"], session: android)
        let turnedOutput = try XCTUnwrap(turned["structuredContent"] as? [String: Any])
        XCTAssertEqual(turnedOutput["unit"] as? String, "pixels")
        XCTAssertEqual(turnedOutput["width"] as? Double, 1080)
        let folded = try await result("set_simulator_posture", ["posture": "closed"], session: android)
        XCTAssertEqual(folded["isError"] as? Bool, true)
        XCTAssertEqual(android.calls, ["rotate left"], "Android turns like the app's toolbar, but never folds")
    }

    func testScreenSizeParsesStrictlyAndReportsTheDeviceUnit() async throws {
        guard case .geometry(.screenSize(let size?)) = try MCPCommand(name: "set_screen_size", arguments: ["width": 390, "height": 844]).action,
              case .geometry(.screenSize(nil)) = try MCPCommand(name: "set_screen_size", arguments: ["reset": true]).action else {
            return XCTFail("set_screen_size must parse as a screen size change")
        }
        XCTAssertEqual(size, try DeviceScreenSize(width: 390, height: 844))
        for arguments: [String: Any] in [[:], ["width": 390], ["width": 390.5, "height": 844], ["width": 0, "height": 844],
                                         ["width": 390, "height": 844, "reset": true], ["reset": "yes"], ["reset": false]] {
            XCTAssertThrowsError(try MCPCommand(name: "set_screen_size", arguments: arguments), "\(arguments)")
        }

        let simulator = try TestSession(width: 1206, height: 2622, scale: 3)
        let resizedReply = try await result("set_screen_size", ["width": 390, "height": 844], session: simulator)
        let resized = try XCTUnwrap(resizedReply["structuredContent"] as? [String: Any])
        XCTAssertEqual(resized["unit"] as? String, "points")
        XCTAssertEqual(resized["width"] as? Double, 402)
        XCTAssertEqual(resized["requested_width"] as? Int, 390)
        XCTAssertEqual(resized["resized"] as? Bool, true)
        let resetReply = try await result("set_screen_size", ["reset": true], session: simulator)
        let reset = try XCTUnwrap(resetReply["structuredContent"] as? [String: Any])
        XCTAssertEqual(reset["resized"] as? Bool, false)
        XCTAssertNil(reset["requested_width"])
        XCTAssertEqual(simulator.calls, ["size 390x844", "size reset"])

        let android = try TestSession(device: testDevice("android:one", platform: "android", connection: "usb"), width: 1080, height: 2400)
        let pixelsReply = try await result("set_screen_size", ["width": 720, "height": 1280], session: android)
        let pixels = try XCTUnwrap(pixelsReply["structuredContent"] as? [String: Any])
        XCTAssertEqual(pixels["unit"] as? String, "pixels")
        XCTAssertEqual(pixels["width"] as? Double, 1080)

        let phone = try TestSession(device: testDevice("ios:one", platform: "ios", connection: "usb"))
        let refused = try await result("set_screen_size", ["width": 390, "height": 844], session: phone)
        XCTAssertEqual(refused["isError"] as? Bool, true)
        let fixed = try TestSession()
        fixed.canResizeScreen = false
        let unsupported = try await result("set_screen_size", ["width": 390, "height": 844], session: fixed)
        XCTAssertEqual(unsupported["isError"] as? Bool, true)
        XCTAssertTrue(phone.calls.isEmpty && fixed.calls.isEmpty)
    }

    func testCoordinateConversionsAndLegacyDurations() async throws {
        let session = try TestSession(width: 1200, height: 2400, scale: 3)
        _ = try await result("tap", ["x": 200, "y": 400], session: session)
        _ = try await result("long_press", ["x": 100, "y": 200, "duration_ms": 800], session: session)
        _ = try await result("swipe", ["from_x": 200, "from_y": 640, "to_x": 200, "to_y": 160, "duration_ms": 300], session: session)
        _ = try await result("swipe", ["start_x": 200, "start_y": 640, "end_x": 200, "end_y": 160, "duration": 0.3], session: session)
        XCTAssertEqual(session.calls[0], "tap 0.5,0.5")
        XCTAssertEqual(session.calls[1], "hold 0.25,0.25 0.8 seconds")
        XCTAssertEqual(session.calls[2], session.calls[3])
        let bad = try await result("swipe", ["start_x": 200, "start_y": 640, "end_x": 401, "end_y": 160], session: session)
        XCTAssertEqual(bad["isError"] as? Bool, true)
        XCTAssertEqual(session.calls.count, 4, "reject both endpoints before sending any touch")
    }

    func testAndroidCoordinatesArePixelsAndPlatformButtonsAreChecked() async throws {
        let session = try TestSession(device: testDevice("android:one", platform: "android", connection: "usb"), width: 1000, height: 2000, scale: 2)
        _ = try await result("tap", ["x": 500, "y": 1000], session: session)
        let shot = try await result("get_screen", [:], session: session)
        let metadata = try XCTUnwrap(shot["structuredContent"] as? [String: Any])
        XCTAssertEqual(metadata["unit"] as? String, "pixels")
        XCTAssertEqual(metadata["width"] as? Double, 1000)
        XCTAssertEqual(session.calls.first, "tap 0.5,0.5")
        _ = try await result("button", ["button": "recents"], session: session)
        XCTAssertEqual(session.calls.last, "button app_switch")
        _ = try await result("button", ["button": "screenshot"], session: session)
        XCTAssertEqual(session.calls.last, "button screenshot")
        XCTAssertThrowsError(try MCPCommand(name: "button", arguments: ["button": "screenshot", "duration": 2]),
                             "holding the screenshot buttons brings up the power off slider")
        _ = try await result("button", ["buttons": ["side-button", "volume-down"]], session: session)
        XCTAssertEqual(session.calls.last, "button lock+volume_down")
        for arguments: [String: Any] in [[:], ["button": "lock", "buttons": ["lock", "home"]], ["buttons": ["lock"]],
                                         ["buttons": ["lock", "side-button"]], ["buttons": ["lock", 1]],
                                         ["buttons": ["lock", "camera"]], ["buttons": ["screenshot", "home"]]] {
            XCTAssertThrowsError(try MCPCommand(name: "button", arguments: arguments), "\(arguments)")
        }
        let calls = session.calls.count
        let foreign = try await result("button", ["buttons": ["lock", "siri"]], session: session)
        XCTAssertEqual(foreign["isError"] as? Bool, true)
        XCTAssertEqual(session.calls.count, calls, "a combination is refused before any of its buttons is pressed")
        let bad = try await result("button", ["button": "siri"], session: session)
        XCTAssertEqual(bad["isError"] as? Bool, true)
        XCTAssertEqual((bad["content"] as? [[String: Any]])?.first?["text"] as? String,
                       "iPhone has no siri button. It has back, home, recents, volume-up, volume-down, lock, screenshot.")
        let ui = try await result("describe_ui", [:], session: session)
        XCTAssertNil(ui["isError"])
        XCTAssertEqual(session.calls.last, "tree")
        let list = try await result("list_devices", [:], session: session)
        let rows = (list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
        let capabilities = try XCTUnwrap(rows?.first?["capabilities"] as? [String])
        XCTAssertTrue(capabilities.contains("describe_ui"))
        XCTAssertEqual(rows?.first?["buttons"] as? [String],
                       ["back", "home", "recents", "volume-up", "volume-down", "lock", "screenshot"])
        XCTAssertTrue(capabilities.contains("element_targeting"))
        XCTAssertTrue(capabilities.contains("start_recording"))
        XCTAssertTrue(capabilities.contains("type_text"))
        let targeted = try await result("tap", ["id": "save"], session: session)
        XCTAssertNil(targeted["isError"])
        XCTAssertEqual(session.calls.last, "activate save")
        let targetedText = try await result("type_text", ["text": "hi", "id": "name"], session: session)
        XCTAssertNil(targetedText["isError"])
        XCTAssertEqual(session.calls.last, "type hi name")
        let typed = try await result("type_text", ["text": "你好 hi\n"], session: session)
        XCTAssertNil(typed["isError"])
        XCTAssertEqual(session.calls.last, "type 你好 hi\n focused")
        let summary = (typed["content"] as? [[String: Any]])?.first?["text"] as? String
        XCTAssertTrue(summary?.contains("device clipboard") == true)
    }

    func testReadingTheClipboardSendsNoInputAndReturnsEveryItem() async throws {
        let session = try TestSession()
        func read(_ items: [DeviceClipboard.Item]) async throws -> (items: [[String: Any]], content: [[String: Any]]) {
            session.held = DeviceClipboard(items: items)
            let reply = try await result("read_clipboard", [:], session: session)
            XCTAssertNil(reply["isError"])
            return (try XCTUnwrap((reply["structuredContent"] as? [String: Any])?["items"] as? [[String: Any]]),
                    try XCTUnwrap(reply["content"] as? [[String: Any]]))
        }
        func image(alpha: CGImageAlphaInfo) throws -> DeviceClipboard.Item {
            let context = try XCTUnwrap(CGContext(data: nil, width: 1600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue))
            let png = try XCTUnwrap(ImageEncoding.png(XCTUnwrap(context.makeImage())))
            return .init(text: "", types: ["public.png"], image: .init(type: "public.png", data: png))
        }
        let empty = try await read([])
        XCTAssertTrue(empty.items.isEmpty)

        let mixed = try await read([.init(text: "验证码 123456\n", types: ["public.html"]), image(alpha: .noneSkipLast), image(alpha: .premultipliedLast),
                                    .init(text: "", types: ["com.example.shape"])])
        XCTAssertEqual(mixed.items.map { $0["text"] as? String }, ["验证码 123456\n", "", "", ""])
        XCTAssertEqual(mixed.items[0]["characters"] as? Int, 11)
        XCTAssertNil(mixed.items[0]["truncated"])
        XCTAssertEqual(mixed.items[3]["types"] as? [String], ["com.example.shape"])
        let details = try XCTUnwrap(mixed.items[1]["image"] as? [String: Any])
        XCTAssertEqual(details["width"] as? Int, 1600)
        XCTAssertEqual(details["shown"] as? Bool, true)
        XCTAssertEqual(mixed.content.map { $0["type"] as? String }, ["text", "text", "image", "text", "image"])
        XCTAssertEqual(mixed.content.compactMap { $0["mimeType"] as? String }, ["image/jpeg", "image/png"], "transparency is kept")
        XCTAssertEqual(mixed.content[3]["text"] as? String, "Image of item 3:")

        let many = try await read(Array(repeating: image(alpha: .noneSkipLast), count: MCPCommand.clipboardImages + 1))
        XCTAssertEqual(many.items.map { ($0["image"] as? [String: Any])?["shown"] as? Bool }, [true, true, true, true, false])

        let long = try await read([.init(text: String(repeating: "长", count: MCPCommand.clipboardLimit - 1)), .init(text: "two")])
        XCTAssertNil(long.items[0]["truncated"])
        XCTAssertEqual(long.items[1]["text"] as? String, "t", "the limit covers all items together")
        XCTAssertEqual(long.items[1]["characters"] as? Int, 3)
        XCTAssertEqual(long.items[1]["truncated"] as? Bool, true)
        XCTAssertEqual(session.calls, Array(repeating: "clipboard", count: 4))
        XCTAssertThrowsError(try MCPCommand(name: "read_clipboard", arguments: ["text": "x"]), "it cannot write")
        let tool = MCPToolCatalog.definitions.first { $0["name"] as? String == "read_clipboard" }
        XCTAssertEqual((tool?["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
    }

    func testWritingTheClipboardPutsTextFirstAndEveryImageInAnItemOfItsOwn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try XCTUnwrap(CGContext(data: nil, width: 6, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let png = try XCTUnwrap(ImageEncoding.png(XCTUnwrap(context.makeImage())))
        let image = folder.appendingPathComponent("a.png").path, notes = folder.appendingPathComponent("notes.png").path
        try png.write(to: URL(fileURLWithPath: image))
        try Data("no picture".utf8).write(to: URL(fileURLWithPath: notes))

        let session = try TestSession()
        let reply = try await result("write_clipboard", ["text": "你好", "images": [image]], session: session)
        XCTAssertNil(reply["isError"])
        XCTAssertEqual(session.held, DeviceClipboard(items: [.init(text: "你好"), .init(text: "", image: .init(type: "public.png", data: png))]))
        let items = try XCTUnwrap((reply["structuredContent"] as? [String: Any])?["items"] as? [[String: Any]])
        XCTAssertEqual(items[0]["characters"] as? Int, 2)
        let details = try XCTUnwrap(items[1]["image"] as? [String: Any])
        XCTAssertEqual(details["width"] as? Int, 6)
        XCTAssertEqual(details["compressed"] as? Bool, false)
        XCTAssertEqual(session.calls, ["set clipboard"], "nothing is pasted")

        for unreadable in [notes, folder.appendingPathComponent("missing.png").path] {
            let failed = try await result("write_clipboard", ["images": [image, unreadable]], session: session)
            XCTAssertEqual(failed["isError"] as? Bool, true)
        }
        XCTAssertEqual(session.calls.count, 1, "one bad file leaves the clipboard alone")
        for invalid in [[:], ["text": ""], ["images": ["a.png"]], ["images": "a.png"], ["images": [1]],
                        ["text": String(repeating: "a", count: MCPCommand.clipboardLimit + 1)],
                        ["images": Array(repeating: image, count: MCPCommand.clipboardWrittenImages + 1)]] as [[String: Any]] {
            XCTAssertThrowsError(try MCPCommand(name: "write_clipboard", arguments: invalid))
        }
        let tool = MCPToolCatalog.definitions.first { $0["name"] as? String == "write_clipboard" }
        XCTAssertEqual((tool?["annotations"] as? [String: Any])?["destructiveHint"] as? Bool, true)
    }

    func testGesturesSelectorsAndTextReachTheSharedSession() async throws {
        let session = try TestSession()
        _ = try await result("gesture", ["preset": "scroll-up"], session: session)
        _ = try await result("gesture", ["preset": "swipe-from-bottom-edge"], session: session)
        _ = try await result("tap", ["id": "save"], session: session)
        _ = try await result("type_text", ["text": "Hello 中文🎾!", "id": "name"], session: session)
        _ = try await result("snapshot_ui", [:], session: session)
        XCTAssertEqual(session.calls, ["swipe 0.5,0.8 0.5,0.2 0.5 seconds", "swipe 0.5,1.0 0.5,0.3 0.3 seconds", "activate save", "type Hello 中文🎾! name", "tree"])
    }

    func testPhysicalIOSRoutesHierarchyAndSelectorsAndReportsConditionalCapabilities() async throws {
        let session = try TestSession(device: testDevice("physical", connection: "usb"))
        let ui = try await result("describe_ui", [:], session: session)
        XCTAssertNil(ui["isError"])
        _ = try await result("tap", ["id": "save"], session: session)
        XCTAssertEqual(session.calls, ["tree", "activate save"])
        let list = try await result("list_devices", [:], session: session)
        let rows = (list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
        let capabilities = try XCTUnwrap(rows?.first?["capabilities"] as? [String])
        XCTAssertTrue(capabilities.contains("describe_ui"))
        XCTAssertTrue(capabilities.contains("element_targeting"))
        XCTAssertTrue(capabilities.contains("type_text"))
    }

    func testPhysicalIOSTextReachesTheSessionOnEveryVersionAndReportsHowItArrived() async throws {
        for version in ["", "18.6", "26.5", "27.1"] {
            let session = try TestSession(device: testDevice("physical", connection: "network", version: version))
            let list = try await result("list_devices", [:], session: session)
            let rows = (list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
            XCTAssertTrue((rows?.first?["capabilities"] as? [String])?.contains("type_text") == true, version)
            let invalid = try await result("type_text", ["text": "a\u{0007}", "id": "field"], session: session)
            XCTAssertEqual(invalid["isError"] as? Bool, true)
            XCTAssertTrue(session.calls.isEmpty, "Invalid text must fail before selector activation")
            let long = String(repeating: "中", count: 600)
            let pasted = try await result("type_text", ["text": long, "id": "field"], session: session)
            XCTAssertNil(pasted["isError"])
            XCTAssertEqual(session.calls, ["type \(long) field"])
            session.delivery = .keys
            let typed = try await result("type_text", ["text": "42"], session: session)
            let summary = (typed["content"] as? [[String: Any]])?.first?["text"] as? String
            XCTAssertTrue(summary?.contains("input method") == true)
        }
    }

    func testAmbiguousDeviceSelectionNeverOpensASession() async throws {
        let devices = [try testDevice("one", name: "iPhone A"), try testDevice("two", name: "iPhone B")]
        XCTAssertThrowsError(try MCPCommand.resolve(nil, in: devices))
        XCTAssertThrowsError(try MCPCommand.resolve("iPhone", in: devices))
        XCTAssertEqual(try MCPCommand.resolve("two", in: devices).udid, "two")
        let access = MCPDeviceAccess(devices: { devices }, session: { _ in XCTFail("must resolve first"); throw DeviceHubError.connectionClosed })
        let reply = await MCPServer.handle(request("screenshot", [:]), access: access)
        XCTAssertEqual((reply?["result"] as? [String: Any])?["isError"] as? Bool, true)
    }

    func testFailedFollowupCaptureDoesNotTurnDeliveredActionIntoAToolFailure() async throws {
        let session = try TestSession()
        session.failCapture = true
        let output = try await result("tap", ["x": 20, "y": 30, "return_screen": true], session: session)
        XCTAssertNil(output["isError"])
        XCTAssertEqual((output["structuredContent"] as? [String: Any])?["input_sent"] as? Bool, true)
        XCTAssertNotNil((output["structuredContent"] as? [String: Any])?["screenshot_error"])
        XCTAssertEqual(session.calls, ["tap 0.05,0.0375", "screenshot"])
    }
}


private actor WorkspaceProbe {
    var selected: String?
    var events: [String] = []
    let failsConnection: Bool
    init(selected: String? = nil, failsConnection: Bool = false) {
        self.selected = selected
        self.failsConnection = failsConnection
    }
    func select(_ device: DeviceSummary) { selected = device.udid; events.append("select " + device.udid) }
    func connect(_ device: DeviceSummary) throws {
        events.append("connect " + device.udid)
        if failsConnection { throw DeviceHubError.serviceFailed("connection failed") }
        selected = device.udid
    }
    nonisolated var access: MCPWorkspaceAccess {
        MCPWorkspaceAccess(selectedDevice: { await self.selected },
                           select: { await self.select($0) }, connect: { try await self.connect($0) })
    }
}

extension MCPCommandTests {
    func testLockStateIsIndependentOfReadinessAndRefreshedAfterConnect() async throws {
        let phone = try testDevice("phone", connection: "usb")
        let boot = try testDevice("boot", connection: "usb")
        let offline = try testDevice("offline", state: "untrusted")
        let devices = [phone, offline, boot]
        let probe = WorkspaceProbe()
        let workspace = MCPWorkspaceAccess(selectedDevice: { await probe.selected }, select: { _ in },
            connect: { try await probe.connect($0) }, unlock: { _ in
                XCTFail("Status checks must not unlock the device")
                return .unconfirmed
            })
        let access = MCPDeviceAccess(devices: { devices }, session: { _ in
            XCTFail("Status checks must not open an extra session")
            throw DeviceHubError.connectionClosed
        }, lockStatus: { device in
            XCTAssertTrue(device.isReady)
            if device.id == boot.id {
                return DeviceLockStatus(.locked, passcodeRequired: true, unlockedSinceBoot: false)
            }
            if await probe.selected == device.id { return DeviceLockStatus(.unlocked) }
            return DeviceLockStatus(.locked, passcodeRequired: true, unlockedSinceBoot: true)
        })
        let listed = try await MCPCommand(name: "list_devices", arguments: [:]).execute(access: access, workspace: workspace)
        let list = try XCTUnwrap(listed["structuredContent"] as? [String: Any])
        let rows = try XCTUnwrap(list["devices"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["udid"] as? String }, devices.map(\.udid))
        XCTAssertEqual(rows.compactMap { $0["lock_state"] as? String }, ["locked", "unknown", "locked"])
        XCTAssertEqual(rows[0]["state"] as? String, "ready")
        XCTAssertEqual(rows[0]["passcode_required"] as? Bool, true)
        XCTAssertTrue((rows[0]["unlock_hint"] as? String)?.contains("unlock_device") == true)
        XCTAssertNil(rows[1]["passcode_required"])
        XCTAssertNil(rows[1]["unlock_hint"])
        XCTAssertEqual(rows[2]["unlocked_since_boot"] as? Bool, false)
        XCTAssertTrue((rows[2]["unlock_hint"] as? String)?.contains("Ask the user") == true)

        let result = try await MCPCommand(name: "connect_device", arguments: ["device": phone.id])
            .execute(access: access, workspace: workspace)
        let connection = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(connection["lock_state"] as? String, "unlocked")
        XCTAssertEqual(connection["session_connected"] as? Bool, true)
        XCTAssertNil(connection["unlock_hint"])

        let bootResult = try await MCPCommand(name: "connect_device", arguments: ["device": boot.id])
            .execute(access: access, workspace: workspace)
        let bootConnection = try XCTUnwrap(bootResult["structuredContent"] as? [String: Any])
        XCTAssertEqual(bootConnection["lock_state"] as? String, "locked")
        XCTAssertEqual(bootConnection["unlock_hint"] as? String, rows[2]["unlock_hint"] as? String)
    }

    func testOnlyConnectReturnsVerifiedWebHandoffEvenWithBatchedDeviceCalls() async throws {
        let session = try TestSession()
        let probe = WebHandoffProbe()
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session },
                                     webPreview: { try await probe.url($0, port: $1) })
        let workspace = WorkspaceProbe()
        let connected = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        let launched = await MCPServer.handle(request("launch_app", ["bundle_id": "example.app"]), access: access)
        let screenshot = await MCPServer.handle(request("screenshot", [:]), access: access)
        let tree = await MCPServer.handle(request("describe_ui", [:]), access: access)
        let connection = try XCTUnwrap(connected?["result"] as? [String: Any])
        let output = try XCTUnwrap(connection["structuredContent"] as? [String: Any])
        let preview = try XCTUnwrap(output["web_preview"] as? [String: Any])
        let url = "http://127.0.0.1:8765/"
        XCTAssertEqual(preview["url"] as? String, url)
        XCTAssertEqual(preview["browser_opened_by_tool"] as? Bool, false)
        XCTAssertEqual(output["next_required_action"] as? String, "open_url")
        XCTAssertEqual(output["next_action_target"] as? String, "client_browser")
        XCTAssertEqual(output["next_action_arguments"] as? [String: String], ["url": url])
        XCTAssertEqual(output["web_preview_pending"] as? Bool, false)
        let texts = try XCTUnwrap(connection["content"] as? [[String: Any]]).compactMap { $0["text"] as? String }
        XCTAssertEqual(texts.filter { $0.contains("built-in web preview") }.count, 1)
        XCTAssertTrue(texts.contains { $0.contains("preview_open with {\"url\":\"\(url)\",\"open\":true,\"reuseExistingTab\":false}") })

        for reply in [launched, screenshot, tree] {
            let result = try XCTUnwrap(reply?["result"] as? [String: Any])
            XCTAssertNil(result["isError"])
            let output = try XCTUnwrap(result["structuredContent"] as? [String: Any])
            XCTAssertNil(output["web_preview"])
            XCTAssertNil(output["next_required_action"])
        }
        XCTAssertEqual(session.calls, ["launch example.app", "screenshot", "tree"])
        let checks = await probe.calls
        XCTAssertEqual(checks, ["\(session.device.udid):8765"])
        let content = (screenshot?["result"] as? [String: Any])?["content"] as? [[String: Any]]
        XCTAssertTrue(content?.contains { $0["type"] as? String == "image" } == true)
    }

    func testPreviewFailurePreservesConnectionAndDeliveredInput() async throws {
        let session = try TestSession()
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session }, webPreview: { _, _ in
            throw ToolFailure(message: "Preview stopped")
        })
        let workspace = WorkspaceProbe()
        let connected = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        let tapped = await MCPServer.handle(request("tap", ["x": 40, "y": 80]), access: access)
        let connectedResult = try XCTUnwrap(connected?["result"] as? [String: Any])
        XCTAssertNil(connectedResult["isError"])
        let connection = try XCTUnwrap(connectedResult["structuredContent"] as? [String: Any])
        XCTAssertEqual(connection["session_connected"] as? Bool, true)
        XCTAssertEqual(connection["web_preview_pending"] as? Bool, true)
        XCTAssertEqual(connection["lock_state"] as? String, "unknown")
        XCTAssertNil(connection["next_required_action"])
        let preview = try XCTUnwrap(connection["web_preview"] as? [String: Any])
        XCTAssertNil(preview["url"])
        XCTAssertEqual(preview["error"] as? String, "Preview stopped")

        let tappedResult = try XCTUnwrap(tapped?["result"] as? [String: Any])
        XCTAssertNil(tappedResult["isError"])
        let input = tappedResult["structuredContent"] as? [String: Any]
        XCTAssertEqual(input?["input_sent"] as? Bool, true)
        XCTAssertNil(input?["web_preview"])
        XCTAssertNil(input?["next_required_action"])
        XCTAssertEqual(session.calls.count, 1)
    }

    func testCustomPreviewPortIsReusedAndAnotherDeviceDoesNotInheritIt() async throws {
        let first = try TestSession(device: testDevice("one"))
        let second = try TestSession(device: testDevice("two"))
        let probe = WebHandoffProbe()
        let access = MCPDeviceAccess(devices: { [first.device, second.device] }, session: { $0 == "one" ? first : second },
                                     webPreview: { try await probe.url($0, port: $1) })
        _ = await MCPServer.handle(request("get_web_preview", ["device": "one", "port": 9001]), access: access)
        let workspace = WorkspaceProbe()
        for (device, port) in [("one", 9001), ("two", 8765)] {
            let reply = await MCPServer.handle(request("connect_device", ["device": device]), access: access, workspace: workspace.access)
            let output = (reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
            XCTAssertEqual(output?["next_required_action"] as? String, "open_url")
            let preview = output?["web_preview"] as? [String: Any]
            XCTAssertEqual(preview?["port"] as? Int, port)
        }
        let checks = await probe.calls
        XCTAssertEqual(checks, ["one:9001", "one:9001", "two:8765"])
    }

    func testReconnectRechecksAvailabilityAndDiscardsStaleURL() async throws {
        let session = try TestSession()
        let probe = WebHandoffProbe()
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session },
                                     webPreview: { try await probe.url($0, port: $1) })
        let workspace = WorkspaceProbe()
        _ = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        await probe.stop()
        let reply = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        let output = (reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        XCTAssertEqual(output?["web_preview_pending"] as? Bool, true)
        XCTAssertNil(output?["next_required_action"])
        XCTAssertNil((output?["web_preview"] as? [String: Any])?["url"])
        let checks = await probe.calls
        XCTAssertEqual(checks.count, 2)
    }

    func testSelectThenConnectAndImplicitActionUseSharedSelection() async throws {
        let first = try TestSession(device: testDevice("one"))
        let second = try TestSession(device: testDevice("two"))
        let devices = [first.device, second.device]
        let access = MCPDeviceAccess(devices: { devices }, session: { $0 == "one" ? first : second })
        let workspace = WorkspaceProbe()
        let selected = await MCPServer.handle(request("select_device", ["device": "two"]), access: access, workspace: workspace.access)
        XCTAssertNil((selected?["result"] as? [String: Any])?["isError"])
        XCTAssertTrue(first.calls.isEmpty && second.calls.isEmpty)
        let connected = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        let data = (connected?["result"] as? [String: Any])?["structuredContent"] as? [String: Any]
        XCTAssertEqual(data?["session_connected"] as? Bool, true)
        XCTAssertEqual(data?["first_frame_verified"] as? Bool, false)
        let events = await workspace.events
        XCTAssertEqual(events, ["select two", "connect two"])
        _ = await MCPServer.handle(request("tap", ["x": 10, "y": 20]), access: access, workspace: workspace.access)
        XCTAssertTrue(first.calls.isEmpty)
        XCTAssertEqual(second.calls.count, 1)
        _ = await MCPServer.handle(request("tap", ["device": "one", "x": 10, "y": 20]), access: access, workspace: workspace.access)
        XCTAssertEqual(first.calls.count, 1)
        let selection = await workspace.selected
        XCTAssertEqual(selection, "two", "An explicit action target must not change the UI selection")
        let list = await MCPServer.handle(request("list_devices", [:]), access: access, workspace: workspace.access)
        let rows = ((list?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]]
        XCTAssertEqual(rows?.map { $0["selected"] as? Bool }, [false, true])
    }

    func testSelectUnreadyDeviceButRejectConnectionAndDoNotFallback() async throws {
        let unavailable = try testDevice("locked", state: "untrusted")
        let ready = try testDevice("ready")
        let access = MCPDeviceAccess(devices: { [unavailable, ready] }, session: { _ in
            XCTFail("Must not open another device"); throw DeviceHubError.connectionClosed
        })
        let workspace = WorkspaceProbe()
        let selection = await MCPServer.handle(request("select_device", ["device": "locked"]), access: access, workspace: workspace.access)
        XCTAssertNil((selection?["result"] as? [String: Any])?["isError"])
        for tool in ["connect_device", "screenshot"] {
            let reply = await MCPServer.handle(request(tool, [:]), access: access, workspace: workspace.access)
            XCTAssertEqual((reply?["result"] as? [String: Any])?["isError"] as? Bool, true)
        }
        let events = await workspace.events
        XCTAssertEqual(events, ["select locked"])
    }

    func testConnectReportsFailureAndAmbiguityWithoutSuccess() async throws {
        let device = try testDevice("one")
        let other = try testDevice("two")
        let access = MCPDeviceAccess(devices: { [device, other] }, session: { _ in
            XCTFail("Explicit connection uses the workspace"); throw DeviceHubError.connectionClosed
        })
        let workspace = WorkspaceProbe(failsConnection: true)
        let ambiguous = await MCPServer.handle(request("connect_device", [:]), access: access, workspace: workspace.access)
        XCTAssertEqual((ambiguous?["result"] as? [String: Any])?["isError"] as? Bool, true)
        let initialEvents = await workspace.events
        XCTAssertTrue(initialEvents.isEmpty)
        let failure = await MCPServer.handle(request("connect_device", ["device": "two"]), access: access, workspace: workspace.access)
        let result = failure?["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
        XCTAssertNil(result?["structuredContent"])
        let missingHost = await MCPServer.handle(request("select_device", ["device": "one"]), access: access)
        XCTAssertEqual((missingHost?["result"] as? [String: Any])?["isError"] as? Bool, true)
    }
}

private actor WebHandoffProbe {
    private(set) var calls: [String] = []
    private var stopped = false
    func stop() { stopped = true }
    func url(_ device: String, port: UInt16) throws -> URL {
        calls.append("\(device):\(port)")
        if stopped { throw ToolFailure(message: "Preview stopped") }
        return URL(string: "http://127.0.0.1:\(port)/")!
    }
}

final class MCPLocationRouteTests: XCTestCase {
    func testSetLocationParsesGPXPlayback() throws {
        guard case .route(let path, let pace, let loops) = try MCPSettingsCommand(
            "set_location", ["gpx_path": "/tmp/ride.gpx", "speed_kmh": 36, "loop": true, "device": "x"]) else {
            return XCTFail("expected route playback")
        }
        XCTAssertEqual(path, "/tmp/ride.gpx")
        XCTAssertEqual(pace, .constant(metersPerSecond: 10))
        XCTAssertTrue(loops)
        guard case .route(_, let recorded, false) = try MCPSettingsCommand("set_location", ["gpx_path": "/tmp/ride.gpx", "rate": 4]) else {
            return XCTFail("expected recorded playback")
        }
        XCTAssertEqual(recorded, .recorded(multiplier: 4))
    }
}
