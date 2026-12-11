import XCTest
@testable import PhoneUseKit

final class UIAutomationTests: XCTestCase {
    private func element(_ type: String = "Button", id: String? = nil, label: String? = nil, enabled: Bool = true) -> UIElement {
        UIElement(type: type, id: id, label: label, value: nil, enabled: enabled,
                  frame: .init(x: 0, y: 0, width: 100, height: 30), depth: 0)
    }

    func testSelectorsRejectMissingAmbiguousAndDisabledTargets() throws {
        let rows = [element(id: "save", label: "Save"), element("TextField", id: "name", label: "Save")]
        XCTAssertEqual(try UISelector(id: "save").index(in: rows), 0)
        XCTAssertEqual(try UISelector(label: "Save", elementType: "TextField").index(in: rows), 1)
        XCTAssertThrowsError(try UISelector(label: "Save").index(in: rows))
        XCTAssertThrowsError(try UISelector(id: "missing").index(in: rows))
        XCTAssertThrowsError(try UISelector(id: "save").index(in: [element(id: "save", enabled: false)]))
        XCTAssertThrowsError(try UISelector(id: "save", label: "Save"))
        XCTAssertThrowsError(try UISelector(elementType: "Button"))
    }

    func testTextInputMapsUSKeysAndPastesMixedUnicodeAsOneString() throws {
        let text = "aA1!zZ0)[]{}\\|;'\":`~,<.>/? =+-_\n\t"
        guard case .keyboard(let keys) = try DeviceTextInput(text) else { return XCTFail("Expected HID typing") }
        XCTAssertEqual(keys.count, text.count)
        XCTAssertEqual(keys[0], .init(code: 4, shift: false))
        XCTAssertEqual(keys[1], .init(code: 4, shift: true))
        XCTAssertEqual(keys[3], .init(code: 30, shift: true))
        XCTAssertEqual(keys.suffix(2).map(\.code), [40, 43])
        let mixed = "abc 中文🎾👩🏽‍💻\n\t!"
        guard case .paste(let payload) = try DeviceTextInput(mixed) else { return XCTFail("Expected one paste") }
        XCTAssertEqual(Array(payload.utf8), Array(mixed.utf8))
        XCTAssertThrowsError(try DeviceTextInput("prefix\u{0000}中文"))
        XCTAssertNoThrow(try DeviceTextInput(String(repeating: "中", count: 10_000)))
        XCTAssertThrowsError(try DeviceTextInput(String(repeating: "a", count: 10_001)))
    }

    func testClipboardInputPastesTheBodyAndPressesOnlyTrailingReturnAndTab() throws {
        let input = try ClipboardTextInput("中文\nline\t\n")
        XCTAssertEqual(input.body, "中文\nline")
        XCTAssertEqual(input.keys, [DeviceKeystroke(.tab), DeviceKeystroke(.enter)])
        XCTAssertEqual(input.trailingText, "\t\n")
        let keysOnly = try ClipboardTextInput("\n")
        XCTAssertEqual(keysOnly.body, "")
        XCTAssertEqual(keysOnly.trailingText, "\n")
        XCTAssertEqual(try ClipboardTextInput("👩🏽‍💻").body, "👩🏽‍💻")
        XCTAssertThrowsError(try ClipboardTextInput("a\r\n"))
        XCTAssertThrowsError(try ClipboardTextInput(""))
    }

    func testPhysicalIOSPastesInOneDaemonRequestAndFallsBackToKeysOnlyForUSText() async throws {
        actor Log { var events: [String] = []; func add(_ event: String) { events.append(event) } }
        let unavailable = DeviceHubError.daemon(code: "pasteboardUnavailable", message: "No input was sent")
        func deliver(_ text: String, failing failure: Error? = nil, log: Log = Log()) async throws -> (TextDelivery, [String]) {
            let delivery = try await IOSDeviceConnection.deliver(text,
                paste: { await log.add("paste \($0) then \($1.debugDescription)"); if let failure { throw failure } },
                type: { await log.add("type \($0.debugDescription)") })
            return (delivery, await log.events)
        }
        var (delivery, events) = try await deliver("你好 Ab\n")
        XCTAssertEqual(delivery, .paste)
        XCTAssertEqual(events, ["paste 你好 Ab then \"\\n\""])
        (delivery, events) = try await deliver("Ab\n", failing: unavailable)
        XCTAssertEqual(delivery, .keys)
        XCTAssertEqual(events, ["paste Ab then \"\\n\"", "type \"Ab\\n\""])
        (delivery, events) = try await deliver("\n")
        XCTAssertEqual(delivery, .keys)
        XCTAssertEqual(events, ["type \"\\n\""])
        do {
            _ = try await deliver("你好", failing: unavailable)
            XCTFail("Text that hardware keys cannot type must fail")
        } catch DeviceHubError.capabilityUnavailable(let message) {
            XCTAssertTrue(message.contains("pasteboard"))
        }
        do {
            _ = try await deliver(String(repeating: "a", count: IOSDeviceConnection.keyboardTextLimit + 1), failing: unavailable)
            XCTFail("Hardware keys accept a bounded batch")
        } catch DeviceHubError.capabilityUnavailable {}
        // Once the paste may have reached the device, the text is never sent a second time.
        let log = Log()
        do {
            _ = try await deliver("Ab", failing: DeviceHubError.daemon(code: "textInputUncertain", message: "partial"), log: log)
            XCTFail("Uncertain input is reported, not retried")
        } catch DeviceHubError.daemon(code: "textInputUncertain", _) {}
        let attempts = await log.events
        XCTAssertEqual(attempts, ["paste Ab then \"\""])
        do {
            _ = try await deliver("bad\u{0000}")
            XCTFail("Control characters are rejected")
        } catch {}
    }

    func testPhysicalTreeDecodesUnknownGeometryAndEnabledStateWithoutFabricatingValues() throws {
        let data = Data(#"{"elements":[{"type":"Button","label":"Save","depth":0}],"truncated":false,"coordinateSpace":"unavailable"}"#.utf8)
        let tree = try JSONDecoder().decode(UITree.self, from: data)
        XCTAssertNil(tree.elements[0].frame)
        XCTAssertNil(tree.elements[0].enabled)
        XCTAssertEqual(tree.outline, "Button \"Save\"")
        XCTAssertFalse(tree.outline.contains("frame="))
        let roundTrip = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tree)) as! [String: Any]
        let row = (roundTrip["elements"] as! [[String: Any]])[0]
        XCTAssertNil(row["frame"])
        XCTAssertNil(row["enabled"])
    }

    func testModernHIDSelectionUsesLoadedCoreSimulatorVersion() {
        XCTAssertFalse(SimulatorInput.requiresModernHID(version: nil))
        XCTAssertFalse(SimulatorInput.requiresModernHID(version: "1155.3"))
        XCTAssertTrue(SimulatorInput.requiresModernHID(version: "1155.4"))
        XCTAssertTrue(SimulatorInput.requiresModernHID(version: "1155.10"))
        XCTAssertTrue(SimulatorInput.requiresModernHID(version: "1160.1"))
    }

    /// Opt-in read against an already-open simulator. Ordinary swift test is device-independent.
    func testLiveSimulatorAccessibility() async throws {
        guard let udid = ProcessInfo.processInfo.environment["DEVICEHUB_SIMULATOR_UDID"] else {
            throw XCTSkip("Set DEVICEHUB_SIMULATOR_UDID for the live accessibility check")
        }
        let tree = try await CoreSimulatorBridge.shared().accessibility(udid)
        XCTAssertGreaterThan(tree.elements.count, 1, "The foreground app should expose controls, not just an empty shell")
        XCTAssertFalse(tree.truncated)
        XCTAssertTrue(tree.elements.contains { $0.type == "Button" || $0.type == "TextField" })
        let output = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/simulator-ui-outline.txt")
        try tree.outline.write(to: output, atomically: true, encoding: .utf8)
    }

    /// Run with Settings open at its root and an empty search field on a test simulator.
    func testLiveSimulatorUnicodeTextInput() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["PHONEUSE_LIVE_UI_ACTIONS"] == "1", let udid = environment["DEVICEHUB_SIMULATOR_UDID"] else {
            throw XCTSkip("Opt in on a Settings test simulator")
        }
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "simulator:\(udid)", "platform": "ios", "connection": "simulator",
            "name": "Text input test", "state": "ready", "session": "closed",
        ]))
        let (connection, _) = try await SimulatorDeviceConnection.open(device)
        let tree = try await connection.uiTree()
        let field = try XCTUnwrap(tree.elements.first { ["TextField", "SearchField"].contains($0.type) && $0.label != nil })
        let text = "今天 10:30 🎾"
        do {
            _ = try await connection.typeText(text, target: UISelector(label: field.label, elementType: field.type))
        } catch {
            let outline = try await connection.uiTree().outline
            XCTFail("\(error)\n\(outline)")
            return
        }
        try await Task.sleep(for: .milliseconds(500))
        let result = try await connection.uiTree()
        XCTAssertTrue(result.elements.contains { $0.type == field.type && $0.value == text }, result.outline)
        await connection.close()
    }

    /// Explicitly opt in to input; never runs during the ordinary regression suite.
    func testLiveSimulatorInteractions() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["PHONEUSE_LIVE_UI_ACTIONS"] == "1", let udid = environment["DEVICEHUB_SIMULATOR_UDID"] else {
            throw XCTSkip("Opt in with PHONEUSE_LIVE_UI_ACTIONS=1 on a Settings test simulator")
        }
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "simulator:\(udid)", "platform": "ios", "connection": "simulator",
            "name": "Automation test", "state": "ready", "session": "closed",
        ]))
        let (connection, display) = try await SimulatorDeviceConnection.open(device)
        let before = try await connection.uiTree()
        let general = try XCTUnwrap(before.elements.first { $0.id == "com.apple.settings.general" }, "Open Settings at its root before this opt-in test")
        let search = try XCTUnwrap(before.elements.first { $0.type == "TextField" && $0.label != nil })
        try await connection.activate(UISelector(id: general.id))
        try await Task.sleep(for: .milliseconds(500))
        let detail = try await connection.uiTree()
        XCTAssertTrue(detail.elements.contains { $0.type == "Heading" && $0.label == general.label })
        let backLabel = try XCTUnwrap(before.elements.first?.label)
        try await connection.activate(UISelector(label: backLabel, elementType: "Button"))
        try await Task.sleep(for: .milliseconds(500))
        // Also exercise the HID coordinate channel, independently of AX activation.
        let returned = try await connection.uiTree()
        let freshGeneral = try XCTUnwrap(returned.elements.first { $0.id == general.id })
        let frame = try XCTUnwrap(freshGeneral.frame)
        try await connection.tap(x: (frame.x + frame.width / 2) / display.pointWidth,
                                 y: (frame.y + frame.height / 2) / display.pointHeight)
        try await Task.sleep(for: .milliseconds(500))
        let tapped = try await connection.uiTree()
        guard tapped.elements.contains(where: { $0.type == "Heading" && $0.label == general.label }) else {
            XCTFail("Coordinate input did not navigate: \(tapped.outline)")
            return
        }
        try await connection.activate(UISelector(label: backLabel, elementType: "Button"))
        try await Task.sleep(for: .milliseconds(500))
        // Digits avoid locale/IME composition differences in this device-independent assertion.
        _ = try await connection.typeText("424242", target: UISelector(label: search.label, elementType: "TextField"))
        try await Task.sleep(for: .milliseconds(500))
        let typed = try await connection.uiTree()
        XCTAssertTrue(typed.elements.contains { $0.type == "TextField" && $0.value == "424242" }, "HID delivery must be verified in the resulting field value")
        await connection.close()
    }
}
