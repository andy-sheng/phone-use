import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseMCP
import PhoneUseKit

private func makeDevice(_ id: String = "usb-phone", name: String = "iPhone",
                        platform: String = "ios", connection: String = "usb") throws -> DeviceSummary {
    try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
        "productVersion": "26.5", "udid": id, "name": name, "platform": platform,
        "connection": connection, "state": "ready", "session": "open",
    ]))
}

private func solidImage(width: Int, height: Int, r: UInt8 = 255, g: UInt8 = 255, b: UInt8 = 255) -> CGImage {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

private func rgbaPixel(in image: CGImage, x: Int, yTopLeft: Int) -> (UInt8, UInt8, UInt8, UInt8) {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let ctx = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    // CGContext memory buffer row 0 is the TOP row of the rendered image.
    let offset = (yTopLeft * width + x) * 4
    return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
}

private final class A11yTestSession: MCPDeviceSession, @unchecked Sendable {
    let device: DeviceSummary
    let display: DisplayInfo
    private let lock = NSLock()
    private var log: [String] = []
    var calls: [String] { lock.withLock { log } }
    var failScreenshot = false

    init(device: DeviceSummary, width: Double = 390, height: Double = 844, scale: Double = 3) throws {
        self.device = device
        self.display = try JSONDecoder().decode(DisplayInfo.self, from: JSONSerialization.data(withJSONObject: [
            "pixelWidth": width * scale, "pixelHeight": height * scale, "pointScale": scale,
        ]))
    }

    private func record(_ entry: String) { lock.withLock { log.append(entry) } }
    var canRotate: Bool { false }
    var canFold: Bool { false }
    func startScreenRecording(to destination: URL) async throws -> any ScreenRecordingSession { throw DeviceHubError.connectionClosed }
    func rotate(_ direction: DeviceRotationDirection) async throws {}
    func setPosture(_ posture: SimulatorPosture) async throws {}
    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws { record("\(phase) \(x),\(y)") }
    func screenshot() async throws -> CGImage {
        record("screenshot")
        if failScreenshot { throw DeviceHubError.serviceFailed("screen capture failed") }
        return solidImage(width: Int(display.pixelWidth), height: Int(display.pixelHeight))
    }
    func tap(x: Double, y: Double) async throws { record("tap \(x),\(y)") }
    func longPress(x: Double, y: Double, duration: Duration) async throws { record("hold \(x),\(y)") }
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {
        record("swipe \(fromX),\(fromY)->\(toX),\(toY)")
    }
    func press(_ buttons: [HardwareButton], duration: Duration?) async throws { record("button \(buttons.map(\.rawValue).joined(separator: "+"))") }
    func launchApp(bundleID: String) async throws { record("launch \(bundleID)") }
    func uiTree() async throws -> UITree {
        try JSONDecoder().decode(UITree.self, from: Data(#"{"elements":[],"truncated":false,"coordinateSpace":"unavailable"}"#.utf8))
    }
    func activate(_ selector: UISelector) async throws {}
    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery { .paste }
    func clipboard() async throws -> DeviceClipboard { DeviceClipboard(items: []) }
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard { clipboard }
}

private final class FakeSettings: MCPAccessibilitySettings, @unchecked Sendable {
    let source: DeviceSettings.Source
    private let lock = NSLock()
    private var current: DeviceSettings.Appearance
    private var voiceOverEnabled: Bool
    var unsupportedStyle = false
    var failVoiceOver = false
    private var appliedLog: [DeviceSettings.AppearanceChange] = []
    var applied: [DeviceSettings.AppearanceChange] { lock.withLock { appliedLog } }
    var currentAppearance: DeviceSettings.Appearance { lock.withLock { current } }
    var currentVoiceOver: Bool { lock.withLock { voiceOverEnabled } }

    init(source: DeviceSettings.Source = .xcode, appearance: DeviceSettings.Appearance? = nil, voiceOver: Bool = false) {
        self.source = source
        var base = appearance ?? DeviceSettings.Appearance()
        if base.style == nil && source == .xcode { base.style = .light }
        if base.textSize == nil { base.textSize = .large }
        if base.increaseContrast == nil { base.increaseContrast = false }
        if base.reduceMotion == nil { base.reduceMotion = false }
        if base.reduceTransparency == nil { base.reduceTransparency = false }
        if base.showBorders == nil { base.showBorders = false }
        base.supportedColorFilters = source == .xcode ? DeviceSettings.ColorFilter.allCases : [.grayscale]
        self.current = base
        self.voiceOverEnabled = voiceOver
    }

    func appearance() async throws -> DeviceSettings.Appearance { lock.withLock { current } }

    func apply(_ change: DeviceSettings.AppearanceChange) async throws {
        if case .style = change, unsupportedStyle {
            throw DeviceHubError.capabilityUnavailable("style")
        }
        lock.withLock {
            appliedLog.append(change)
            switch change {
            case .style(let v): current.style = v
            case .textSize(let v): current.textSize = v
            case .increaseContrast(let v): current.increaseContrast = v
            case .reduceMotion(let v): current.reduceMotion = v
            case .reduceTransparency(let v): current.reduceTransparency = v
            case .showBorders(let v): current.showBorders = v
            case .colorFilter(let v): current.colorFilter = v
            case .tintedLiquidGlass, .liquidGlassOpacity: break
            }
        }
    }

    func voiceOver() async throws -> Bool {
        if failVoiceOver { throw DeviceHubError.capabilityUnavailable("VoiceOver") }
        return lock.withLock { voiceOverEnabled }
    }

    func setVoiceOver(_ enabled: Bool) async throws {
        if failVoiceOver { throw DeviceHubError.capabilityUnavailable("VoiceOver") }
        lock.withLock { voiceOverEnabled = enabled }
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.withLock { body(&stored) }
    }
}

final class MCPAccessibilityTests: XCTestCase {
    private func call(_ tool: String, _ arguments: [String: Any], access: MCPDeviceAccess) async throws -> [String: Any] {
        let reply = await MCPServer.handle(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]],
            access: access
        )
        return try XCTUnwrap(reply?["result"] as? [String: Any])
    }

    func testAnnotationDrawsColoredBoxesAtTopLeftOriginAndScalesPixelRects() throws {
        let base = solidImage(width: 400, height: 800)
        // Rect near top-left (x=40, y=60, w=100, h=40) in point coordinates on a 200x400 point canvas.
        let boxes = [
            AccessibilityAnnotatedBox(index: 1, frame: CGRect(x: 40, y: 60, width: 100, height: 40), severity: "error"),
            AccessibilityAnnotatedBox(index: 2, frame: CGRect(x: 20, y: 200, width: 80, height: 30), severity: "warning"),
        ]
        let result = try XCTUnwrap(AccessibilityAnnotation.annotate(base, pointSize: CGSize(width: 200, height: 400),
                                                                    pointScale: 2, boxes: boxes))
        XCTAssertEqual(result.annotatedIndices, [1, 2])
        XCTAssertEqual(result.rectScaleApplied, 1.0)
        XCTAssertEqual(result.image.width, 200)
        XCTAssertEqual(result.image.height, 400)
        // Border pixel on top edge of box #1 (y=61, x=90) should be crimson (high R, low G/B).
        let border = rgbaPixel(in: result.image, x: 90, yTopLeft: 61)
        XCTAssertGreaterThan(border.0, 200)
        XCTAssertLessThan(border.1, 80)
        // Far away pixel should stay white.
        let bg = rgbaPixel(in: result.image, x: 10, yTopLeft: 380)
        XCTAssertEqual(bg.0, 255)
        XCTAssertEqual(bg.1, 255)

        // Pixel-scaled rects (exceeding point canvas 200x400, fitting 400x800 at scale 2) auto-scale by 0.5.
        let pixelBoxes = [AccessibilityAnnotatedBox(index: 1, frame: CGRect(x: 80, y: 120, width: 200, height: 80), severity: "error")]
        let scaled = try XCTUnwrap(AccessibilityAnnotation.annotate(base, pointSize: CGSize(width: 200, height: 400),
                                                                    pointScale: 2, boxes: pixelBoxes))
        XCTAssertEqual(scaled.rectScaleApplied, 0.5)
        XCTAssertEqual(scaled.annotatedIndices, [1])

        // Point crosshair renders at exact top-left coordinate.
        let pointed = try XCTUnwrap(AccessibilityAnnotation.annotatePoint(base, pointSize: CGSize(width: 200, height: 400),
                                                                          point: CGPoint(x: 100, y: 150)))
        let center = rgbaPixel(in: pointed, x: 100, yTopLeft: 150)
        XCTAssertGreaterThan(center.0, 200)
        XCTAssertLessThan(center.1, 80)
    }

    func testAuditWithAnnotatedScreenshotDrawsIssuesAndSurvivesCaptureFailure() async throws {
        let phone = try makeDevice()
        let session = try A11yTestSession(device: phone, width: 390, height: 844, scale: 3)
        var access = MCPDeviceAccess(devices: { [phone] }, session: { _ in session })
        access.accessibilityTest = { _, request in
            guard case .audit = request else { XCTFail("Expected audit"); return Data("{}".utf8) }
            return Data(#"""
            {
              "checks": ["contrast", "hit_region"],
              "available_checks": ["contrast", "hit_region"],
              "issue_count": 2,
              "counts": {"contrast": 1, "hit_region": 1},
              "severity_counts": {"error": 2},
              "issues": [
                {"index": 1, "check": "contrast", "classification": 13, "severity": "error", "title": "Contrast failed",
                 "frame": {"x": 20, "y": 100, "width": 160, "height": 28}},
                {"index": 2, "check": "hit_region", "classification": 100, "severity": "error", "title": "Hit area is too small",
                 "frame": {"x": 340, "y": 60, "width": 24, "height": 24}}
              ],
              "truncated": false
            }
            """#.utf8)
        }

        let annotated = try await call("audit_accessibility", ["annotate_screenshot": true], access: access)
        XCTAssertNil(annotated["isError"])
        let content = try XCTUnwrap(annotated["content"] as? [[String: Any]])
        XCTAssertTrue(content.contains { $0["type"] as? String == "image" })
        let structured = try XCTUnwrap(annotated["structuredContent"] as? [String: Any])
        XCTAssertEqual(structured["annotated_screenshot"] as? Bool, true)
        XCTAssertEqual(structured["annotated_issue_indices"] as? [Int], [1, 2])
        XCTAssertEqual(session.calls, ["screenshot"])

        // Capture failure still returns the audit report cleanly.
        session.failScreenshot = true
        let degraded = try await call("audit_accessibility", ["annotate_screenshot": true], access: access)
        XCTAssertNil(degraded["isError"])
        let degradedData = try XCTUnwrap(degraded["structuredContent"] as? [String: Any])
        XCTAssertEqual(degradedData["annotated_screenshot"] as? Bool, false)
        XCTAssertEqual(degradedData["issue_count"] as? Int, 2)
        XCTAssertNotNil(degradedData["screenshot_error"])
    }

    func testNavigateAccessibilityPointNormalizationValidationAndCrosshairScreenshot() async throws {
        let phone = try makeDevice()
        let session = try A11yTestSession(device: phone, width: 400, height: 800, scale: 2)
        var access = MCPDeviceAccess(devices: { [phone] }, session: { _ in session })
        let lastRequest = LockedBox<DaemonClient.AccessibilityRequest?>(nil)
        access.accessibilityTest = { _, request in
            lastRequest.withValue { $0 = request }
            return Data(#"{"session_active":true,"action":"point","element":{"label":"Send","spoken_description":"Send, Button"}}"#.utf8)
        }

        // Out-of-bounds point rejected before calling daemon.
        let oob = try await call("navigate_accessibility", ["action": "point", "x": 450, "y": 100], access: access)
        XCTAssertEqual(oob["isError"] as? Bool, true)
        XCTAssertNil(lastRequest.withValue { $0 })

        // Valid point normalizes (100/400 = 0.25, 200/800 = 0.25), defaults highlight=true with return_screen=true.
        let ok = try await call("navigate_accessibility", ["action": "point", "x": 100, "y": 200, "return_screen": true], access: access)
        XCTAssertNil(ok["isError"])
        guard case .navigate(let action, let point, _, let highlight, _, _, _)? = lastRequest.withValue({ $0 }) else {
            return XCTFail("Expected navigate request")
        }
        XCTAssertEqual(action, "point")
        XCTAssertEqual(point?.x ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(point?.y ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(highlight, true)
        let content = try XCTUnwrap(ok["content"] as? [[String: Any]])
        XCTAssertTrue(content.contains { $0["type"] as? String == "image" })
        let structured = try XCTUnwrap(ok["structuredContent"] as? [String: Any])
        let reportedPoint = try XCTUnwrap(structured["point"] as? [String: Any])
        XCTAssertEqual(reportedPoint["x"] as? Double, 100)
        XCTAssertEqual(reportedPoint["y"] as? Double, 200)

        // Invalid argument combinations rejected at parse time.
        XCTAssertThrowsError(try MCPCommand(name: "navigate_accessibility", arguments: ["action": "point"]))
        XCTAssertThrowsError(try MCPCommand(name: "navigate_accessibility", arguments: ["action": "next", "x": 10, "y": 20]))
        XCTAssertThrowsError(try MCPCommand(name: "navigate_accessibility", arguments: ["action": "perform_action"]))
        XCTAssertThrowsError(try MCPCommand(name: "navigate_accessibility", arguments: ["action": "next", "element_action": "Activate"]))
    }

    func testVoiceOverAccessibilityTogglesChecksStateAndCapturesSpokenEvents() async throws {
        let phone = try makeDevice()
        let session = try A11yTestSession(device: phone)
        let settings = FakeSettings(voiceOver: false)
        var access = MCPDeviceAccess(devices: { [phone] }, session: { _ in session })
        access.settings = { _ in settings }
        let phases = LockedBox<[String]>([])
        access.accessibilityTest = { _, request in
            guard case .observeEvents(let phase, _, _, _) = request else {
                XCTFail("Expected observeEvents"); return Data("{}".utf8)
            }
            phases.withValue { $0.append(phase) }
            if phase == "prepare" { return Data(#"{"session_active":true,"ready":true}"#.utf8) }
            return Data(#"{"session_active":true,"focus_changed":true,"spoken_description":"Send, Button","announcements":[{"notification":"UIAccessibilityAnnouncementNotification","label":"Sent"}]}"#.utf8)
        }

        // Refuses gesture when VoiceOver is off.
        let rejected = try await call("voiceover_accessibility", ["action": "next"], access: access)
        XCTAssertEqual(rejected["isError"] as? Bool, true)
        XCTAssertTrue(session.calls.isEmpty)

        // Enable VoiceOver.
        let enabled = try await call("voiceover_accessibility", ["action": "enable"], access: access)
        XCTAssertNil(enabled["isError"])
        XCTAssertTrue(settings.currentVoiceOver)

        // Send next gesture -> prepares events, swipes right, collects spoken output + announcements.
        let next = try await call("voiceover_accessibility", ["action": "next", "wait_seconds": 0.05], access: access)
        XCTAssertNil(next["isError"])
        let structured = try XCTUnwrap(next["structuredContent"] as? [String: Any])
        XCTAssertEqual(structured["gesture_sent"] as? Bool, true)
        XCTAssertEqual(structured["spoken_description"] as? String, "Send, Button")
        XCTAssertEqual(phases.withValue { $0 }, ["prepare", "collect"])
        XCTAssertEqual(session.calls, ["swipe 0.2,0.5->0.8,0.5"])

        // Activate sends double-tap.
        let act = try await call("voiceover_accessibility", ["action": "activate", "wait_seconds": 0.01], access: access)
        XCTAssertNil(act["isError"])
        XCTAssertEqual(Array(session.calls.suffix(2)), ["tap 0.5,0.5", "tap 0.5,0.5"])

        // Disable VoiceOver.
        let disabled = try await call("voiceover_accessibility", ["action": "disable"], access: access)
        XCTAssertNil(disabled["isError"])
        XCTAssertFalse(settings.currentVoiceOver)
    }

    func testAccessibilityRegressionAppliesScenariosComputesDeltasSavesFilesAndAlwaysRestoresSettings() async throws {
        let phone = try makeDevice()
        let session = try A11yTestSession(device: phone, width: 390, height: 844, scale: 2)
        let settings = FakeSettings(source: .deviceServices)
        settings.unsupportedStyle = true // Simulate deviceServices where dark mode is unsupported
        var access = MCPDeviceAccess(devices: { [phone] }, session: { _ in session })
        access.settings = { _ in settings }

        let auditCalls = LockedBox(0)
        access.accessibilityTest = { _, request in
            guard case .audit = request else { XCTFail("Expected audit"); return Data("{}".utf8) }
            let n = auditCalls.withValue { $0 += 1; return $0 }
            if n == 1 {
                return Data(#"{"issue_count":1,"counts":{"contrast":1},"severity_counts":{"error":1},"issues":[{"index":1,"check":"contrast","severity":"error","frame":{"x":10,"y":20,"width":80,"height":30}}]}"#.utf8)
            }
            return Data(#"{"issue_count":3,"counts":{"contrast":1,"text_clipped":2},"severity_counts":{"error":3},"issues":[{"index":1,"check":"contrast","severity":"error","frame":{"x":10,"y":20,"width":80,"height":30}},{"index":2,"check":"text_clipped","severity":"error","frame":{"x":10,"y":80,"width":100,"height":24}},{"index":3,"check":"text_clipped","severity":"error","frame":{"x":10,"y":120,"width":100,"height":24}}]}"#.utf8)
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("a11y-reg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let reply = try await call("run_accessibility_regression", [
            "scenarios": [
                ["name": "baseline"],
                ["name": "big_text", "text_size": "accessibility-extra-large"],
                ["name": "dark_only", "style": "dark"],
            ],
            "save_directory": tmpDir.path,
            "annotate_screenshots": true,
            "settle_seconds": 0.2,
        ], access: access)

        XCTAssertNil(reply["isError"])
        let output = try XCTUnwrap(reply["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["settings_restored"] as? Bool, true)
        XCTAssertEqual(settings.currentAppearance.textSize, .large, "Must restore original text size")

        let scenarios = try XCTUnwrap(output["scenarios"] as? [[String: Any]])
        XCTAssertEqual(scenarios.count, 3)
        XCTAssertEqual(scenarios[0]["is_baseline"] as? Bool, true)
        XCTAssertEqual(scenarios[1]["name"] as? String, "big_text")
        let delta = try XCTUnwrap(scenarios[1]["delta_vs_baseline"] as? [String: Any])
        XCTAssertEqual(delta["issue_count_delta"] as? Int, 2)
        XCTAssertEqual((delta["counts_delta"] as? [String: Int])?["text_clipped"], 2)
        XCTAssertEqual(scenarios[2]["skipped"] as? Bool, true)

        let summary = try XCTUnwrap(output["summary"] as? [String: Any])
        XCTAssertEqual(summary["executed"] as? Int, 2)
        XCTAssertEqual(summary["skipped"] as? Int, 1)
        XCTAssertEqual(summary["worst_scenario"] as? String, "big_text")
        XCTAssertEqual(summary["worst_scenario_issues"] as? Int, 3)

        // Files saved cleanly to disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("01-baseline.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("02-big_text.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("summary.json").path))
    }

    func testAccessibilityRegressionRestoresSettingsEvenWhenScenarioAuditFails() async throws {
        let phone = try makeDevice()
        let session = try A11yTestSession(device: phone)
        let settings = FakeSettings()
        var access = MCPDeviceAccess(devices: { [phone] }, session: { _ in session })
        access.settings = { _ in settings }
        access.accessibilityTest = { _, _ in
            throw DeviceHubError.serviceFailed("simulated audit failure")
        }

        let reply = try await call("run_accessibility_regression", [
            "scenarios": [
                ["name": "high_contrast_big", "text_size": "accessibility-extra-extra-extra-large", "increase_contrast": true],
            ],
            "capture_screenshots": false,
            "settle_seconds": 0.2,
        ], access: access)

        XCTAssertNil(reply["isError"])
        let output = try XCTUnwrap(reply["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["settings_restored"] as? Bool, true)
        XCTAssertEqual(settings.currentAppearance.textSize, .large)
        XCTAssertEqual(settings.currentAppearance.increaseContrast, false)
        let scenarios = try XCTUnwrap(output["scenarios"] as? [[String: Any]])
        XCTAssertNotNil(scenarios[0]["error"])
    }

    func testSimulatorCapabilitiesRegressionAndParameterValidation() async throws {
        let sim = try makeDevice("simulator:sim-1", name: "iPhone 17", platform: "ios", connection: "simulator")
        let android = try makeDevice("android:emu", name: "Pixel", platform: "android", connection: "usb")
        let session = try A11yTestSession(device: sim)
        let settings = FakeSettings(source: .xcode)
        var access = MCPDeviceAccess(devices: { [sim, android] }, session: { _ in session })
        access.settings = { $0.isAndroid ? nil : settings }

        // Capabilities: simulator advertises voiceover_accessibility and run_accessibility_regression, not physical-only tools.
        let list = try await call("list_devices", [:], access: access)
        let devices = try XCTUnwrap((list["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]])
        let simCaps = Set(try XCTUnwrap(devices[0]["capabilities"] as? [String]))
        let androidCaps = Set(try XCTUnwrap(devices[1]["capabilities"] as? [String]))
        XCTAssertTrue(simCaps.contains("voiceover_accessibility"))
        XCTAssertTrue(simCaps.contains("run_accessibility_regression"))
        XCTAssertFalse(simCaps.contains("navigate_accessibility"))
        XCTAssertFalse(androidCaps.contains("voiceover_accessibility"))
        XCTAssertTrue(androidCaps.contains("run_accessibility_regression"), "Android regression uses its adb settings")

        // Simulator regression defaults run_audit=false and succeeds with screenshots + restore.
        let reg = try await call("run_accessibility_regression", [
            "device": sim.udid,
            "scenarios": [["name": "dark", "style": "dark"]],
            "settle_seconds": 0.2,
        ], access: access)
        XCTAssertNil(reg["isError"])
        let output = try XCTUnwrap(reg["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["run_audit"] as? Bool, false)
        XCTAssertEqual(output["settings_restored"] as? Bool, true)
        XCTAssertEqual(settings.currentAppearance.style, .light)

        // Simulator explicitly asking run_audit=true gets clear error.
        let badAudit = try await call("run_accessibility_regression", [
            "device": sim.udid, "run_audit": true,
        ], access: access)
        XCTAssertEqual(badAudit["isError"] as? Bool, true)

        // Invalid regression params rejected at parse time.
        XCTAssertThrowsError(try MCPCommand(name: "run_accessibility_regression", arguments: ["scenarios": []]))
        XCTAssertThrowsError(try MCPCommand(name: "run_accessibility_regression", arguments: [
            "scenarios": [["name": "dup"], ["name": "dup"]],
        ]))
        XCTAssertThrowsError(try MCPCommand(name: "run_accessibility_regression", arguments: [
            "save_directory": "relative/path",
        ]))
        XCTAssertThrowsError(try MCPCommand(name: "run_accessibility_regression", arguments: [
            "scenarios": [["name": "bad", "text_size": "giant"]],
        ]))
    }
}
