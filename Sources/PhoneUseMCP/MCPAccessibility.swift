import CoreFoundation
import CoreGraphics
import Foundation
import PhoneUseKit

/// Test seam for `DeviceSettings` in accessibility tools.
protocol MCPAccessibilitySettings: Sendable {
    var source: DeviceSettings.Source { get }
    func appearance() async throws -> DeviceSettings.Appearance
    func apply(_ change: DeviceSettings.AppearanceChange) async throws
    func voiceOver() async throws -> Bool
    func setVoiceOver(_ enabled: Bool) async throws
}

struct LiveMCPAccessibilitySettings: MCPAccessibilitySettings {
    let settings: DeviceSettings
    var source: DeviceSettings.Source { settings.source }
    func appearance() async throws -> DeviceSettings.Appearance { try await settings.appearance() }
    func apply(_ change: DeviceSettings.AppearanceChange) async throws { try await settings.apply(change) }
    func voiceOver() async throws -> Bool { try await settings.voiceOver() }
    func setVoiceOver(_ enabled: Bool) async throws { try await settings.setVoiceOver(enabled) }
}

enum MCPAccessibilityCommand {
    enum NavigateAction: String, CaseIterable {
        case first, last, next, previous, current, point, performAction = "perform_action", stop
    }

    enum VoiceOverAction: String, CaseIterable {
        case status, enable, disable, next, previous, activate, increment, decrement, observe
        var isGesture: Bool {
            switch self {
            case .next, .previous, .activate, .increment, .decrement: true
            case .status, .enable, .disable, .observe: false
            }
        }
    }

    struct NavigateRequest {
        let action: NavigateAction
        let point: CGPoint?
        let elementAction: String?
        let highlight: Bool?
        let includeValue: Bool
        let includeSpoken: Bool
        let settleSeconds: Double
        let returnScreen: Bool
    }

    struct VoiceOverRequest {
        let action: VoiceOverAction
        let waitSeconds: Double
        let returnScreen: Bool
    }

    struct RegressionScenario {
        let name: String
        let style: DeviceSettings.InterfaceStyle?
        let textSize: DeviceSettings.TextSize?
        let increaseContrast: Bool?
        let reduceMotion: Bool?
        let reduceTransparency: Bool?
        let showBorders: Bool?
        let colorFilter: ColorFilterOverride?

        enum ColorFilterOverride {
            case off
            case filter(DeviceSettings.ColorFilter)
            var value: DeviceSettings.ColorFilter? {
                switch self { case .off: nil; case .filter(let f): f }
            }
            var rawValue: String {
                switch self { case .off: "off"; case .filter(let f): f.rawValue }
            }
        }

        var overrideCount: Int {
            [style != nil, textSize != nil, increaseContrast != nil, reduceMotion != nil,
             reduceTransparency != nil, showBorders != nil, colorFilter != nil].filter { $0 }.count
        }

        static let defaults: [RegressionScenario] = [
            RegressionScenario(name: "default", style: nil, textSize: nil, increaseContrast: nil,
                               reduceMotion: nil, reduceTransparency: nil, showBorders: nil, colorFilter: nil),
            RegressionScenario(name: "ax_large_text", style: nil, textSize: .accessibilityExtraLarge,
                               increaseContrast: nil, reduceMotion: nil, reduceTransparency: nil,
                               showBorders: nil, colorFilter: nil),
            RegressionScenario(name: "ax_xxxl_text", style: nil, textSize: .accessibilityExtraExtraExtraLarge,
                               increaseContrast: nil, reduceMotion: nil, reduceTransparency: nil,
                               showBorders: nil, colorFilter: nil),
            RegressionScenario(name: "increase_contrast", style: nil, textSize: nil, increaseContrast: true,
                               reduceMotion: nil, reduceTransparency: nil, showBorders: nil, colorFilter: nil),
            RegressionScenario(name: "dark_mode", style: .dark, textSize: nil, increaseContrast: nil,
                               reduceMotion: nil, reduceTransparency: nil, showBorders: nil, colorFilter: nil),
            RegressionScenario(name: "reduce_transparency", style: nil, textSize: nil, increaseContrast: nil,
                               reduceMotion: nil, reduceTransparency: true, showBorders: nil, colorFilter: nil),
        ]
    }

    struct RegressionRequest {
        let scenarios: [RegressionScenario]
        let runAudit: Bool?
        let checks: [DaemonClient.AccessibilityCheck]?
        let captureScreenshots: Bool
        let annotateScreenshots: Bool
        let saveDirectory: URL?
        let settleSeconds: Double
        let restoreSettings: Bool
    }

    case inspect(backward: Bool, limit: Int, includeValue: Bool, includeSpoken: Bool)
    case audit(checks: [DaemonClient.AccessibilityCheck]?, annotateScreenshot: Bool)
    case navigate(NavigateRequest)
    case voiceOver(VoiceOverRequest)
    case regression(RegressionRequest)

    static let defaultRegressionChecks: [DaemonClient.AccessibilityCheck] = [
        .contrast, .hitRegion, .description, .textClipped,
    ]

    init(_ name: String, _ arguments: [String: Any]) throws {
        func optionalBool(_ dict: [String: Any], _ key: String) throws -> Bool? {
            guard let raw = dict[key] else { return nil }
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw ToolFailure(message: "'\(key)' must be a boolean.")
            }
            return number.boolValue
        }
        func optionalDouble(_ dict: [String: Any], _ key: String, range: ClosedRange<Double>) throws -> Double? {
            guard dict[key] != nil else { return nil }
            let value = try MCPCommand.number(dict, key)
            guard range.contains(value) else {
                throw ToolFailure(message: "'\(key)' must be between \(range.lowerBound) and \(range.upperBound).")
            }
            return value
        }
        func parseChecks(_ dict: [String: Any]) throws -> [DaemonClient.AccessibilityCheck]? {
            guard let value = dict["checks"] else { return nil }
            guard let names = value as? [String], !names.isEmpty,
                  names.count <= DaemonClient.AccessibilityCheck.allCases.count,
                  Set(names).count == names.count else {
                throw ToolFailure(message: "Use a non-empty array of unique accessibility checks.")
            }
            return try names.map {
                guard let check = DaemonClient.AccessibilityCheck(rawValue: $0) else {
                    throw ToolFailure(message: "Unknown accessibility check '\($0)'. See the tool schema.")
                }
                return check
            }
        }

        switch name {
        case "inspect_accessibility":
            let direction = try MCPCommand.string(arguments, "direction", optional: true) ?? "forward"
            let limit = try arguments["limit"] == nil ? 10 : MCPCommand.number(arguments, "limit")
            guard ["forward", "backward"].contains(direction), limit.rounded() == limit, (1...50).contains(limit) else {
                throw ToolFailure(message: "Use forward or backward and an integer limit from 1 to 50.")
            }
            let includeValue = try optionalBool(arguments, "include_value") ?? false
            let includeSpoken = try optionalBool(arguments, "include_spoken") ?? false
            self = .inspect(backward: direction == "backward", limit: Int(limit),
                            includeValue: includeValue, includeSpoken: includeSpoken)

        case "audit_accessibility":
            let checks = try parseChecks(arguments)
            let annotate = try optionalBool(arguments, "annotate_screenshot") ?? false
            self = .audit(checks: checks, annotateScreenshot: annotate)

        case "navigate_accessibility":
            let rawAction = try MCPCommand.string(arguments, "action")!
            guard let action = NavigateAction(rawValue: rawAction) else {
                throw ToolFailure(message: "Unsupported navigate_accessibility action '\(rawAction)'.")
            }
            let point: CGPoint?
            if action == .point {
                let x = try MCPCommand.number(arguments, "x")
                let y = try MCPCommand.number(arguments, "y")
                guard x >= 0, y >= 0 else { throw ToolFailure(message: "'x' and 'y' must be non-negative.") }
                point = CGPoint(x: x, y: y)
            } else {
                guard arguments["x"] == nil && arguments["y"] == nil else {
                    throw ToolFailure(message: "'x' and 'y' are only valid with action='point'.")
                }
                point = nil
            }
            let elementAction: String?
            if action == .performAction {
                elementAction = try MCPCommand.string(arguments, "element_action")!
            } else {
                guard arguments["element_action"] == nil else {
                    throw ToolFailure(message: "'element_action' is only valid with action='perform_action'.")
                }
                elementAction = nil
            }
            let returnScreen = try optionalBool(arguments, "return_screen") ?? false
            let highlight = try optionalBool(arguments, "highlight")
            let includeValue = try optionalBool(arguments, "include_value") ?? true
            let includeSpoken = try optionalBool(arguments, "include_spoken") ?? true
            let settle = try optionalDouble(arguments, "settle_seconds", range: 0...5) ?? 0.4
            self = .navigate(NavigateRequest(
                action: action, point: point, elementAction: elementAction, highlight: highlight,
                includeValue: includeValue, includeSpoken: includeSpoken, settleSeconds: settle,
                returnScreen: returnScreen
            ))

        case "voiceover_accessibility":
            let rawAction = try MCPCommand.string(arguments, "action")!
            guard let action = VoiceOverAction(rawValue: rawAction) else {
                throw ToolFailure(message: "Unsupported voiceover_accessibility action '\(rawAction)'.")
            }
            let waitSeconds = try optionalDouble(arguments, "wait_seconds", range: 0...5) ?? 0.6
            let returnScreen = try optionalBool(arguments, "return_screen") ?? false
            self = .voiceOver(VoiceOverRequest(action: action, waitSeconds: waitSeconds, returnScreen: returnScreen))

        case "run_accessibility_regression":
            let scenarios: [RegressionScenario]
            if let rawScenarios = arguments["scenarios"] {
                guard let list = rawScenarios as? [[String: Any]], (1...12).contains(list.count) else {
                    throw ToolFailure(message: "'scenarios' must be an array of 1 to 12 scenario objects.")
                }
                let allowedScenarioKeys: Set<String> = [
                    "name", "style", "text_size", "increase_contrast", "reduce_motion",
                    "reduce_transparency", "show_borders", "color_filter",
                ]
                var parsed: [RegressionScenario] = []
                var seenNames: Set<String> = []
                for item in list {
                    let extra = Set(item.keys).subtracting(allowedScenarioKeys)
                    guard extra.isEmpty else {
                        throw ToolFailure(message: "Unsupported scenario fields: \(extra.sorted().joined(separator: ", ")).")
                    }
                    let scenarioName = try MCPCommand.string(item, "name")!
                    guard seenNames.insert(scenarioName).inserted else {
                        throw ToolFailure(message: "Scenario names must be unique (duplicate '\(scenarioName)').")
                    }
                    let style: DeviceSettings.InterfaceStyle?
                    if let raw = try MCPCommand.string(item, "style", optional: true) {
                        guard let v = DeviceSettings.InterfaceStyle(rawValue: raw) else {
                            throw ToolFailure(message: "Unsupported style '\(raw)' in scenario '\(scenarioName)'.")
                        }
                        style = v
                    } else { style = nil }
                    let textSize: DeviceSettings.TextSize?
                    if let raw = try MCPCommand.string(item, "text_size", optional: true) {
                        guard let v = DeviceSettings.TextSize(rawValue: raw) else {
                            throw ToolFailure(message: "Unsupported text_size '\(raw)' in scenario '\(scenarioName)'.")
                        }
                        textSize = v
                    } else { textSize = nil }
                    let colorFilter: RegressionScenario.ColorFilterOverride?
                    if let raw = try MCPCommand.string(item, "color_filter", optional: true) {
                        if raw == "off" {
                            colorFilter = .off
                        } else if let filter = DeviceSettings.ColorFilter(rawValue: raw) {
                            colorFilter = .filter(filter)
                        } else {
                            throw ToolFailure(message: "Unsupported color_filter '\(raw)' in scenario '\(scenarioName)'.")
                        }
                    } else { colorFilter = nil }

                    parsed.append(RegressionScenario(
                        name: scenarioName,
                        style: style,
                        textSize: textSize,
                        increaseContrast: try optionalBool(item, "increase_contrast"),
                        reduceMotion: try optionalBool(item, "reduce_motion"),
                        reduceTransparency: try optionalBool(item, "reduce_transparency"),
                        showBorders: try optionalBool(item, "show_borders"),
                        colorFilter: colorFilter
                    ))
                }
                scenarios = parsed
            } else {
                scenarios = RegressionScenario.defaults
            }
            let runAudit = try optionalBool(arguments, "run_audit")
            let checks = try parseChecks(arguments)
            let captureScreenshots = try optionalBool(arguments, "capture_screenshots") ?? true
            let annotateScreenshots = try optionalBool(arguments, "annotate_screenshots") ?? false
            let settleSeconds = try optionalDouble(arguments, "settle_seconds", range: 0.2...5) ?? 0.8
            let restoreSettings = try optionalBool(arguments, "restore_settings") ?? true
            let saveDirectory: URL?
            if let dirPath = try MCPCommand.string(arguments, "save_directory", optional: true) {
                guard dirPath.hasPrefix("/") else {
                    throw ToolFailure(message: "'save_directory' must be an absolute directory path on the Mac.")
                }
                saveDirectory = URL(fileURLWithPath: dirPath, isDirectory: true)
            } else {
                saveDirectory = nil
            }
            self = .regression(RegressionRequest(
                scenarios: scenarios, runAudit: runAudit, checks: checks,
                captureScreenshots: captureScreenshots, annotateScreenshots: annotateScreenshots,
                saveDirectory: saveDirectory, settleSeconds: settleSeconds, restoreSettings: restoreSettings
            ))

        default:
            throw ToolFailure(message: "Unknown accessibility tool '\(name)'.")
        }
    }

    func execute(selected: DeviceSummary, access: MCPDeviceAccess) async throws -> [String: Any] {
        switch self {
        case .inspect(let backward, let limit, let includeValue, let includeSpoken):
            try await requireUnlockedPhysicalIOS(selected, access: access)
            let data = try await access.accessibilityTest(
                selected.udid,
                .inspect(backward: backward, limit: limit, includeValue: includeValue, includeSpoken: includeSpoken)
            )
            var result = try decodeJSONObject(data)
            result["device"] = selected.udid
            return try mcpObject(result)

        case .audit(let checks, let annotateScreenshot):
            try await requireUnlockedPhysicalIOS(selected, access: access)
            return try await executeAudit(selected: selected, checks: checks,
                                          annotateScreenshot: annotateScreenshot, access: access)

        case .navigate(let request):
            try await requireUnlockedPhysicalIOS(selected, access: access)
            return try await executeNavigate(selected: selected, request: request, access: access)

        case .voiceOver(let request):
            return try await executeVoiceOver(selected: selected, request: request, access: access)

        case .regression(let request):
            return try await executeRegression(selected: selected, request: request, access: access)
        }
    }

    // MARK: - Helpers

    private func requireUnlockedPhysicalIOS(_ selected: DeviceSummary, access: MCPDeviceAccess) async throws {
        guard !selected.isAndroid && !selected.isSimulator && !selected.isHibernated else {
            throw ToolFailure(message: "Accessibility testing requires a physical iPhone or iPad.")
        }
        guard await access.lockStatus(selected).state != .locked else {
            throw ToolFailure(message: "Unlock the device and open the screen to test.")
        }
    }

    private func requireAppleDevice(_ selected: DeviceSummary) throws {
        guard !selected.isAndroid && !selected.isHibernated else {
            throw ToolFailure(message: "This accessibility tool requires a ready iPhone, iPad, or booted iOS simulator.")
        }
    }

    private func decodeJSONObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolFailure(message: "Invalid accessibility test reply.")
        }
        return object
    }

    private func pointDimensions(for session: any MCPDeviceSession) throws -> (width: Double, height: Double) {
        let width = session.display.pointWidth.rounded()
        let height = session.display.pointHeight.rounded()
        guard width.isFinite, height.isFinite, width > 0, height > 0, width <= 32768, height <= 32768 else {
            throw ToolFailure(message: "Invalid display geometry. Reconnect the device before continuing.")
        }
        return (width, height)
    }

    private func extractBoxes(from auditResult: [String: Any]) -> [AccessibilityAnnotatedBox] {
        guard let issues = auditResult["issues"] as? [[String: Any]] else { return [] }
        return issues.enumerated().compactMap { offset, issue in
            guard let frame = issue["frame"] as? [String: Any],
                  let x = (frame["x"] as? NSNumber)?.doubleValue,
                  let y = (frame["y"] as? NSNumber)?.doubleValue,
                  let w = (frame["width"] as? NSNumber)?.doubleValue,
                  let h = (frame["height"] as? NSNumber)?.doubleValue,
                  w > 0, h > 0 else { return nil }
            let index = (issue["index"] as? NSNumber)?.intValue ?? (offset + 1)
            let severity = issue["severity"] as? String ?? "error"
            return AccessibilityAnnotatedBox(index: index, frame: CGRect(x: x, y: y, width: w, height: h), severity: severity)
        }
    }

    // MARK: - Audit

    private func executeAudit(selected: DeviceSummary, checks: [DaemonClient.AccessibilityCheck]?,
                              annotateScreenshot: Bool, access: MCPDeviceAccess) async throws -> [String: Any] {
        var capturedImage: CGImage?
        var screenDims: (width: Double, height: Double, scale: Double)?
        var captureError: String?

        if annotateScreenshot {
            do {
                let session = try await access.session(selected.udid)
                let dims = try pointDimensions(for: session)
                capturedImage = try await session.screenshot()
                screenDims = (dims.width, dims.height, session.display.pointScale)
            } catch {
                captureError = String(describing: error)
            }
        }

        let data = try await access.accessibilityTest(selected.udid, .audit(checks: checks))
        var result = try decodeJSONObject(data)
        result["device"] = selected.udid

        guard annotateScreenshot else {
            return try mcpObject(result)
        }

        var content: [[String: Any]] = []
        if let rawImage = capturedImage, let dims = screenDims {
            let boxes = extractBoxes(from: result)
            if let annotated = AccessibilityAnnotation.annotate(
                rawImage,
                pointSize: CGSize(width: dims.width, height: dims.height),
                pointScale: dims.scale,
                boxes: boxes
            ), let jpeg = ImageEncoding.jpeg(annotated.image) {
                result["annotated_screenshot"] = true
                result["annotated_issue_indices"] = annotated.annotatedIndices
                result["rect_scale_applied"] = annotated.rectScaleApplied
                result["screen"] = [
                    "width": dims.width, "height": dims.height,
                    "unit": "points", "origin": "top-left", "coordinate_space": "native-portrait",
                ]
                content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
            } else {
                result["annotated_screenshot"] = false
                result["screenshot_error"] = "Failed to encode annotated screenshot."
            }
        } else {
            result["annotated_screenshot"] = false
            if let captureError { result["screenshot_error"] = captureError }
        }
        let jsonText = String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
        content.append(mcpText(jsonText))
        return ["content": content, "structuredContent": result]
    }

    // MARK: - Navigate & Point Inspection

    private func executeNavigate(selected: DeviceSummary, request: NavigateRequest,
                                 access: MCPDeviceAccess) async throws -> [String: Any] {
        var session: (any MCPDeviceSession)?
        var screenDims: (width: Double, height: Double)?
        var normalizedPoint: CGPoint?

        if let point = request.point {
            let opened = try await access.session(selected.udid)
            session = opened
            let dims = try pointDimensions(for: opened)
            screenDims = dims
            guard (0...dims.width).contains(point.x), (0...dims.height).contains(point.y) else {
                throw ToolFailure(message: "Point (\(point.x), \(point.y)) is outside \(dims.width)x\(dims.height) points. Capture screenshot again before retrying.")
            }
            normalizedPoint = CGPoint(x: point.x / dims.width, y: point.y / dims.height)
        }

        let effectiveHighlight = request.highlight ?? (request.returnScreen && request.action != .stop)
        let data = try await access.accessibilityTest(
            selected.udid,
            .navigate(
                action: request.action.rawValue,
                normalizedPoint: normalizedPoint,
                elementAction: request.elementAction,
                highlight: request.action == .stop ? nil : effectiveHighlight,
                includeValue: request.action == .stop ? nil : request.includeValue,
                includeSpoken: request.action == .stop ? nil : request.includeSpoken,
                settleSeconds: request.action == .performAction ? request.settleSeconds : nil
            )
        )
        var result = try decodeJSONObject(data)
        result["device"] = selected.udid
        if let point = request.point {
            result["point"] = ["x": Double(point.x), "y": Double(point.y), "unit": "points"]
        }

        guard request.returnScreen, request.action != .stop else {
            return try mcpObject(result)
        }

        var content: [[String: Any]] = []
        do {
            let opened: any MCPDeviceSession
            if let existing = session { opened = existing }
            else { opened = try await access.session(selected.udid) }
            let dims: (width: Double, height: Double)
            if let existingDims = screenDims { dims = existingDims }
            else { dims = try pointDimensions(for: opened) }
            let raw = try await opened.screenshot()
            let outputImage: CGImage?
            if let point = request.point {
                outputImage = AccessibilityAnnotation.annotatePoint(raw, pointSize: CGSize(width: dims.width, height: dims.height), point: point)
            } else {
                outputImage = ImageEncoding.resized(raw, width: Int(dims.width), height: Int(dims.height))
            }
            if let finalImage = outputImage, let jpeg = ImageEncoding.jpeg(finalImage) {
                result["screen"] = [
                    "width": dims.width, "height": dims.height,
                    "unit": "points", "origin": "top-left", "coordinate_space": "native-portrait",
                ]
                content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
            } else {
                result["screenshot_error"] = "Failed to encode screenshot."
            }
        } catch {
            result["screenshot_error"] = String(describing: error)
        }
        let jsonText = String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
        content.append(mcpText(jsonText))
        return ["content": content, "structuredContent": result]
    }

    // MARK: - VoiceOver

    private func executeVoiceOver(selected: DeviceSummary, request: VoiceOverRequest,
                                  access: MCPDeviceAccess) async throws -> [String: Any] {
        try requireAppleDevice(selected)
        let settings = await access.settings(selected)
        var result: [String: Any] = [
            "device": selected.udid,
            "action": request.action.rawValue,
        ]
        if let settings { result["settings_source"] = settings.source.rawValue }

        switch request.action {
        case .status:
            if let settings {
                do {
                    result["voice_over"] = try await settings.voiceOver()
                    result["voice_over_controllable"] = true
                } catch {
                    result["voice_over_controllable"] = false
                    result["voice_over_note"] = "VoiceOver toggle/status requires Xcode devicectl on this device. You can still turn VoiceOver on manually and use observe/gestures."
                }
            } else {
                result["voice_over_controllable"] = false
            }
            return try mcpObject(result)

        case .enable, .disable:
            guard let settings else {
                throw DeviceHubError.capabilityUnavailable("VoiceOver settings")
            }
            let target = request.action == .enable
            try await settings.setVoiceOver(target)
            let verified = (try? await settings.voiceOver()) ?? target
            result["voice_over"] = verified
            result["applied"] = true
            return try mcpObject(result)

        case .next, .previous, .activate, .increment, .decrement, .observe:
            guard await access.lockStatus(selected).state != .locked else {
                throw ToolFailure(message: "Unlock the device and open the screen to test VoiceOver.")
            }
            if request.action.isGesture, let settings, let isOn = try? await settings.voiceOver() {
                result["voice_over"] = isOn
                guard isOn else {
                    throw ToolFailure(message: "VoiceOver is currently off. Call voiceover_accessibility with action='enable' (or enable VoiceOver on the device) before sending VoiceOver gestures.")
                }
            }

            let isPhysical = !selected.isSimulator
            if isPhysical {
                _ = try await access.accessibilityTest(selected.udid, .observeEvents(action: "prepare", waitSeconds: nil))
            }

            let session = try await access.session(selected.udid)
            if request.action.isGesture {
                switch request.action {
                case .next:
                    try await session.swipe(fromX: 0.2, fromY: 0.5, toX: 0.8, toY: 0.5, duration: .milliseconds(150))
                case .previous:
                    try await session.swipe(fromX: 0.8, fromY: 0.5, toX: 0.2, toY: 0.5, duration: .milliseconds(150))
                case .activate:
                    try await session.tap(x: 0.5, y: 0.5)
                    try await Task.sleep(for: .milliseconds(80))
                    try await session.tap(x: 0.5, y: 0.5)
                case .increment:
                    try await session.swipe(fromX: 0.5, fromY: 0.7, toX: 0.5, toY: 0.3, duration: .milliseconds(150))
                case .decrement:
                    try await session.swipe(fromX: 0.5, fromY: 0.3, toX: 0.5, toY: 0.7, duration: .milliseconds(150))
                default: break
                }
                result["gesture_sent"] = true
            } else {
                result["gesture_sent"] = false
            }

            if isPhysical {
                let collected = try await access.accessibilityTest(
                    selected.udid,
                    .observeEvents(action: "collect", waitSeconds: request.waitSeconds)
                )
                let observed = try decodeJSONObject(collected)
                for (key, value) in observed where result[key] == nil {
                    result[key] = value
                }
            } else {
                if request.waitSeconds > 0 {
                    try await Task.sleep(for: .seconds(request.waitSeconds))
                }
                result["observation_note"] = "iOS Simulator does not expose axauditd spoken event streams; use return_screen: true or describe_ui to inspect the VoiceOver cursor."
            }

            guard request.returnScreen else {
                return try mcpObject(result)
            }

            var content: [[String: Any]] = []
            do {
                let dims = try pointDimensions(for: session)
                let raw = try await session.screenshot()
                if let resized = ImageEncoding.resized(raw, width: Int(dims.width), height: Int(dims.height)),
                   let jpeg = ImageEncoding.jpeg(resized) {
                    result["screen"] = [
                        "width": dims.width, "height": dims.height,
                        "unit": "points", "origin": "top-left", "coordinate_space": "native-portrait",
                    ]
                    content.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
                } else {
                    result["screenshot_error"] = "Failed to encode screenshot."
                }
            } catch {
                result["screenshot_error"] = String(describing: error)
            }
            let jsonText = String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
            content.append(mcpText(jsonText))
            return ["content": content, "structuredContent": result]
        }
    }

    // MARK: - Settings Regression Matrix

    private func executeRegression(selected: DeviceSummary, request: RegressionRequest,
                                   access: MCPDeviceAccess) async throws -> [String: Any] {
        guard !selected.isHibernated else {
            throw ToolFailure(message: "Start the hibernated simulator before running accessibility regression.")
        }
        guard await access.lockStatus(selected).state != .locked else {
            throw ToolFailure(message: "Unlock the device and open the screen before running accessibility regression.")
        }
        guard let settings = await access.settings(selected) else {
            throw DeviceHubError.capabilityUnavailable("Device settings")
        }
        // The native audit exists only on physical iPhones and iPads; elsewhere the matrix compares screenshots.
        let isPhysical = !selected.isSimulator && !selected.isAndroid
        let effectiveRunAudit = request.runAudit ?? isPhysical
        if effectiveRunAudit && !isPhysical {
            throw ToolFailure(message: "Native audit_accessibility checks in run_accessibility_regression require a physical iPhone or iPad. Set run_audit=false on iOS simulators and Android.")
        }
        let auditChecks = request.checks ?? Self.defaultRegressionChecks

        if let saveDir = request.saveDirectory {
            try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
        }

        let baseline = try await settings.appearance()
        var session: (any MCPDeviceSession)?
        if request.captureScreenshots || request.annotateScreenshots {
            session = try await access.session(selected.udid)
        }

        var modifiedKeys: Set<String> = []
        var activeOverrides: Set<String> = []
        var scenarioResults: [[String: Any]] = []
        var contentBlocks: [[String: Any]] = []
        var baselineAuditCount: Int?
        var baselineAuditCounts: [String: Int]?
        var executedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var worstScenario: (name: String, issues: Int)?
        var totalIssuesAcrossScenarios = 0

        func restoreKeys(_ keys: Set<String>) async -> [String] {
            var errors: [String] = []
            for key in keys.sorted() {
                let change: DeviceSettings.AppearanceChange?
                switch key {
                case "style": change = baseline.style.map(DeviceSettings.AppearanceChange.style)
                case "text_size": change = baseline.textSize.map(DeviceSettings.AppearanceChange.textSize)
                case "increase_contrast": change = baseline.increaseContrast.map(DeviceSettings.AppearanceChange.increaseContrast)
                case "reduce_motion": change = baseline.reduceMotion.map(DeviceSettings.AppearanceChange.reduceMotion)
                case "reduce_transparency": change = baseline.reduceTransparency.map(DeviceSettings.AppearanceChange.reduceTransparency)
                case "show_borders": change = baseline.showBorders.map(DeviceSettings.AppearanceChange.showBorders)
                case "color_filter": change = .colorFilter(baseline.colorFilter)
                default: change = nil
                }
                guard let change else { continue }
                do {
                    try await settings.apply(change)
                } catch {
                    errors.append("restore \(key): \(error)")
                }
            }
            return errors
        }

        func applyChange(_ key: String, _ change: DeviceSettings.AppearanceChange,
                         applied: inout [String: Any], value: Any, unsupported: inout [String]) async throws {
            do {
                try await settings.apply(change)
                applied[key] = value
                modifiedKeys.insert(key)
                activeOverrides.insert(key)
            } catch DeviceHubError.capabilityUnavailable {
                unsupported.append(key)
            }
        }

        var fatalError: Error?
        do {
            for (index, scenario) in request.scenarios.enumerated() {
                try Task.checkCancellation()
                var row: [String: Any] = ["name": scenario.name, "index": index + 1]
                var applied: [String: Any] = [:]
                var unsupported: [String] = []
                var settingsChanged = false

                // Reset overrides from the previous scenario back to baseline before applying this scenario.
                if !activeOverrides.isEmpty {
                    let resetErrors = await restoreKeys(activeOverrides)
                    if !resetErrors.isEmpty { row["reset_warnings"] = resetErrors }
                    activeOverrides.removeAll()
                    settingsChanged = true
                }

                do {
                    if let style = scenario.style {
                        try await applyChange("style", .style(style), applied: &applied, value: style.rawValue, unsupported: &unsupported)
                    }
                    if let textSize = scenario.textSize {
                        try await applyChange("text_size", .textSize(textSize), applied: &applied, value: textSize.rawValue, unsupported: &unsupported)
                    }
                    if let ic = scenario.increaseContrast {
                        try await applyChange("increase_contrast", .increaseContrast(ic), applied: &applied, value: ic, unsupported: &unsupported)
                    }
                    if let rm = scenario.reduceMotion {
                        try await applyChange("reduce_motion", .reduceMotion(rm), applied: &applied, value: rm, unsupported: &unsupported)
                    }
                    if let rt = scenario.reduceTransparency {
                        try await applyChange("reduce_transparency", .reduceTransparency(rt), applied: &applied, value: rt, unsupported: &unsupported)
                    }
                    if let sb = scenario.showBorders {
                        try await applyChange("show_borders", .showBorders(sb), applied: &applied, value: sb, unsupported: &unsupported)
                    }
                    if let cf = scenario.colorFilter {
                        try await applyChange("color_filter", .colorFilter(cf.value), applied: &applied, value: cf.rawValue, unsupported: &unsupported)
                    }
                    if !applied.isEmpty { settingsChanged = true }
                    row["applied_settings"] = applied
                    if !unsupported.isEmpty { row["unsupported_settings"] = unsupported }

                    if scenario.overrideCount > 0 && applied.isEmpty {
                        row["skipped"] = true
                        row["skipped_reason"] = "None of the requested settings (\(unsupported.joined(separator: ", "))) are supported by \(settings.source.rawValue)."
                        skippedCount += 1
                        scenarioResults.append(row)
                        continue
                    }

                    if settingsChanged {
                        try await Task.sleep(for: .seconds(request.settleSeconds))
                    }

                    var rawImage: CGImage?
                    var dims: (width: Double, height: Double, scale: Double)?
                    if let session, (request.captureScreenshots || request.annotateScreenshots) {
                        let d = try pointDimensions(for: session)
                        rawImage = try await session.screenshot()
                        dims = (d.width, d.height, session.display.pointScale)
                    }

                    var auditPayload: [String: Any]?
                    if effectiveRunAudit {
                        let data = try await access.accessibilityTest(selected.udid, .audit(checks: auditChecks))
                        let parsed = try decodeJSONObject(data)
                        auditPayload = parsed
                        row["audit"] = parsed
                        let count = (parsed["issue_count"] as? NSNumber)?.intValue ?? 0
                        let counts = (parsed["counts"] as? [String: NSNumber])?.mapValues(\.intValue) ?? [:]
                        totalIssuesAcrossScenarios += count
                        if worstScenario == nil || count > worstScenario!.issues {
                            worstScenario = (scenario.name, count)
                        }
                        if baselineAuditCount == nil {
                            baselineAuditCount = count
                            baselineAuditCounts = counts
                            row["is_baseline"] = true
                        } else {
                            var countsDelta: [String: Int] = [:]
                            let allKeys = Set(counts.keys).union(baselineAuditCounts.map { Array($0.keys) } ?? [])
                            for key in allKeys {
                                let delta = (counts[key] ?? 0) - (baselineAuditCounts?[key] ?? 0)
                                if delta != 0 { countsDelta[key] = delta }
                            }
                            row["delta_vs_baseline"] = [
                                "issue_count_delta": count - baselineAuditCount!,
                                "counts_delta": countsDelta,
                            ]
                        }
                    }

                    if let rawImage, let dims {
                        let finalImage: CGImage?
                        if request.annotateScreenshots, let auditPayload {
                            let boxes = extractBoxes(from: auditPayload)
                            if let annotated = AccessibilityAnnotation.annotate(
                                rawImage,
                                pointSize: CGSize(width: dims.width, height: dims.height),
                                pointScale: dims.scale,
                                boxes: boxes
                            ) {
                                finalImage = annotated.image
                                row["annotated_issue_indices"] = annotated.annotatedIndices
                            } else {
                                finalImage = ImageEncoding.resized(rawImage, width: Int(dims.width), height: Int(dims.height))
                            }
                        } else {
                            finalImage = ImageEncoding.resized(rawImage, width: Int(dims.width), height: Int(dims.height))
                        }

                        if let finalImage, let jpeg = ImageEncoding.jpeg(finalImage) {
                            if let saveDir = request.saveDirectory {
                                let safeName = sanitizeFilename(scenario.name)
                                let filename = String(format: "%02d-%@.jpg", index + 1, safeName)
                                let fileURL = saveDir.appendingPathComponent(filename)
                                try jpeg.write(to: fileURL, options: .atomic)
                                row["screenshot_path"] = fileURL.path
                            } else if request.captureScreenshots {
                                contentBlocks.append(mcpText("Scenario \(index + 1)/\(request.scenarios.count): \(scenario.name)"))
                                contentBlocks.append(["type": "image", "data": jpeg.base64EncodedString(), "mimeType": "image/jpeg"])
                            }
                        }
                    }

                    row["skipped"] = false
                    executedCount += 1
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    row["error"] = String(describing: error)
                    row["skipped"] = false
                    failedCount += 1
                }
                scenarioResults.append(row)
            }
        } catch {
            fatalError = error
        }

        // Always restore original device settings, even after a mid-run error or cancellation.
        var restoreErrors: [String] = []
        let restored: Bool
        if request.restoreSettings && !modifiedKeys.isEmpty {
            restoreErrors = await restoreKeys(modifiedKeys)
            restored = restoreErrors.isEmpty
        } else {
            restored = request.restoreSettings
        }

        if let fatalError {
            throw fatalError
        }

        var baselineSnapshot: [String: Any] = [:]
        if let style = baseline.style { baselineSnapshot["style"] = style.rawValue }
        if let textSize = baseline.textSize { baselineSnapshot["text_size"] = textSize.rawValue }
        if let ic = baseline.increaseContrast { baselineSnapshot["increase_contrast"] = ic }
        if let rm = baseline.reduceMotion { baselineSnapshot["reduce_motion"] = rm }
        if let rt = baseline.reduceTransparency { baselineSnapshot["reduce_transparency"] = rt }
        if let sb = baseline.showBorders { baselineSnapshot["show_borders"] = sb }
        if !baseline.supportedColorFilters.isEmpty {
            baselineSnapshot["color_filter"] = baseline.colorFilter?.rawValue ?? "off"
        }

        var summary: [String: Any] = [
            "total_scenarios": request.scenarios.count,
            "executed": executedCount,
            "skipped": skippedCount,
            "failed": failedCount,
        ]
        if effectiveRunAudit {
            summary["total_issues_across_scenarios"] = totalIssuesAcrossScenarios
            if let worst = worstScenario {
                summary["worst_scenario"] = worst.name
                summary["worst_scenario_issues"] = worst.issues
            }
        }

        var output: [String: Any] = [
            "device": selected.udid,
            "settings_source": settings.source.rawValue,
            "baseline_settings": baselineSnapshot,
            "run_audit": effectiveRunAudit,
            "scenarios": scenarioResults,
            "summary": summary,
            "settings_restored": restored,
        ]
        if !restoreErrors.isEmpty { output["restore_errors"] = restoreErrors }

        let jsonData = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .prettyPrinted])
        if let saveDir = request.saveDirectory {
            let summaryURL = saveDir.appendingPathComponent("summary.json")
            try jsonData.write(to: summaryURL, options: .atomic)
            output["summary_path"] = summaryURL.path
        }

        let compactText = String(decoding: try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys]), as: UTF8.self)
        contentBlocks.append(mcpText(compactText))
        return ["content": contentBlocks, "structuredContent": output]
    }

    private func sanitizeFilename(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return collapsed.isEmpty ? "scenario" : String(collapsed.prefix(48))
    }
}
