import CoreGraphics
import Foundation
import ImageIO

/// Device service names and message shapes, as served by the Developer Disk Image daemons.
enum DeviceService {
    static let universalHID = "com.apple.coredevice.hid.universalhidservice"
    static let indigoHID = "com.apple.coredevice.hid.indigo"
    static let screenCapture = "com.apple.coredevice.screencaptureservice"
    static let deviceInfo = "com.apple.coredevice.deviceinfo"
    static let appService = "com.apple.coredevice.appservice"
}

/// The request envelope CoreDevice services (`screencaptureservice`, `deviceinfo`, `appservice`) expect.
enum CoreDeviceInvocation {
    static func request(feature: String, input: XPCValue, action: String? = nil) -> XPCDictionary {
        var request: XPCDictionary = [
            "CoreDevice.CoreDeviceDDIProtocolVersion": .int64(2),
            "CoreDevice.coreDeviceVersion": [
                "components": [.uint64(629), .uint64(3)],
                "originalComponentsCount": .int64(2),
                "stringValue": "629.3",
            ],
            "CoreDevice.deviceIdentifier": .string(UUID().uuidString),
            "CoreDevice.input": input,
            "CoreDevice.invocationIdentifier": .string(UUID().uuidString),
            "CoreDevice.featureIdentifier": .string(feature),
            "CoreDevice.action": [:],
        ]
        if let action {
            request["CoreDevice.actionIdentifier"] = .string(action)
        }
        return request
    }

    static func output(of reply: XPCDictionary, feature: String) throws -> XPCValue {
        if let output = reply["CoreDevice.output"] { return output }
        let detail = reply["CoreDevice.error"]?["userInfo"]?["NSLocalizedDescription"]?.stringValue
        throw DeviceHubError.serviceFailed(L("\(feature) failed: \(detail ?? "\(reply)")"))
    }
}

enum HIDReports {
    /// `_ServiceID` of the device's built-in touchscreen surface.
    static let mainTouchscreen: UInt64 = 257
    static let contact: UInt8 = 0xC2
    static let release: UInt8 = 0x02
    /// The touch and in-range bits of a contact's state; the low bits are its identity.
    static let touching: UInt8 = 0xC0

    static func touchscreen(state: UInt8, x: Double, y: Double) -> Data {
        touchscreen([(state, CGPoint(x: x, y: y))])
    }

    /// Every finger of one gesture. Each keeps its identity until the report that lifts them all.
    static func touchscreen(_ phase: TouchPhase, at points: [CGPoint]) -> Data {
        touchscreen(points.enumerated().map { (UInt8($0) | (phase == .ended ? 0 : touching), $1) })
    }

    /// A 58-byte touchscreen report carrying up to five contacts:
    /// `[0x09][count][max=5][5-byte slots]…[0x02 0 0 0][timestamp]`.
    private static func touchscreen(_ contacts: [(state: UInt8, point: CGPoint)]) -> Data {
        var report = [UInt8](repeating: 0, count: 58)
        report[0] = 0x09
        report[1] = UInt8(contacts.count)
        report[2] = 5
        for (index, contact) in contacts.enumerated() {
            let slot = 3 + index * 5
            let hidX = UInt16((min(max(contact.point.x, 0), 1) * 65535).rounded())
            let hidY = UInt16((min(max(contact.point.y, 0), 1) * 65535).rounded())
            report[slot] = contact.state
            report[slot + 1] = UInt8(hidX & 0xFF)
            report[slot + 2] = UInt8(hidX >> 8)
            report[slot + 3] = UInt8(hidY & 0xFF)
            report[slot + 4] = UInt8(hidY >> 8)
        }
        report[40] = 0x02
        let timestamp = mach_absolute_time() & 0xFFFF_FFFF_FFFF
        for index in 0..<6 {
            report[44 + index] = UInt8((timestamp >> (8 * UInt64(index))) & 0xFF)
        }
        return Data(report)
    }

    static func connectedServicesRequest() -> XPCDictionary {
        [
            "featureIdentifier": "com.apple.coredevice.feature.remote.universalhidservice",
            "messageType": "Request",
            "payload": ["connectedServices": [:]],
        ]
    }

    /// Maps each touchscreen's `displayUUID` to its `_ServiceID` (e.g. cover `257`, inner `258`).
    static func touchscreenServiceIDs(from reply: XPCDictionary) -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        for entry in reply["connectedServices"]?.arrayValue ?? [] {
            let isDigitizer = entry["DeviceTypeHint"]?.stringValue == "Digitizer"
                || (entry["PrimaryUsagePage"]?.intValue == 13 && entry["PrimaryUsage"]?.intValue == 4)
            guard isDigitizer,
                  let uuid = entry["displayUUID"]?.stringValue, !uuid.isEmpty,
                  let serviceID = entry["_ServiceID"]?.uint64Value else { continue }
            result[uuid] = serviceID
        }
        return result
    }

    static func touchMessage(_ report: Data, service: UInt64 = mainTouchscreen) -> XPCDictionary {
        [
            "featureIdentifier": "com.apple.coredevice.feature.remote.universalhidservice",
            "messageType": "Request",
            "payload": ["send": ["_0": .data(report), "_1": .uint64(service)]],
        ]
    }

    /// A normalized touch on the Indigo digitizer. Unlike a raw touchscreen report it names the
    /// screen edge a touch starts on, which SpringBoard requires for Home, Notification Center,
    /// Control Center and edge-swipe navigation.
    static func digitizerMessage(_ phase: TouchPhase, x: Double, y: Double, edge: DigitizerEdge,
                                 target: UInt64 = 0) -> XPCDictionary {
        [
            "messageType": "IndigoDigitizerEvent",
            "payload": [
                "pointOne": ["x": .double(min(max(x, 0), 1)), "y": .double(min(max(y, 0), 1))],
                "eventType": .uint64(phase == .began ? 0 : phase == .moved ? 1 : 2),
                "edge": .uint64(edge.rawValue),
                "target": .uint64(target),
            ],
            "featureIdentifier": "com.apple.coredevice.feature.remote.hid.digitizer",
        ]
    }

    static func buttonMessage(page: UInt64, code: UInt64, down: Bool) -> XPCDictionary {
        [
            "messageType": "IndigoButtonEvent",
            "payload": [
                "state": .uint64(down ? 1 : 2),
                "usagePage": .uint64(page),
                "usageCode": .uint64(code),
            ],
            "featureIdentifier": "com.apple.coredevice.feature.remote.hid.button",
        ]
    }
}

/// The physical screen edge a touch starts on, in the native portrait digitizer frame.
enum DigitizerEdge: UInt64 {
    case none = 0, top = 1, left = 2, bottom = 3, right = 4

    /// How close to an edge, as a fraction of the screen, a touch must start to count as an
    /// edge gesture. Preview drags from the bezel start exactly on the edge.
    static let margin = 0.015

    /// Top and bottom win at the corners, so a Home or Notification Center swipe started in a
    /// corner still works.
    init(x: Double, y: Double) {
        self = if y >= 1 - Self.margin { .bottom }
            else if y <= Self.margin { .top }
            else if x <= Self.margin { .left }
            else if x >= 1 - Self.margin { .right }
            else { .none }
    }
}

enum ScreenCapture {
    static let feature = "com.apple.coredevice.feature.capturescreenshot"

    static func request(displayUniqueID: String? = nil) -> XPCDictionary {
        CoreDeviceInvocation.request(
            feature: feature,
            input: ["displayUniqueID": displayUniqueID.map(XPCValue.string) ?? .null, "requestedFormat": "png"],
            action: "com.apple.coredevice.action.capturescreenshot")
    }

    static func image(from reply: XPCDictionary) throws -> CGImage {
        let output = try CoreDeviceInvocation.output(of: reply, feature: feature)
        guard let data = output["image"]?.dataValue,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw DeviceHubError.serviceFailed(L("The screenshot could not be decoded"))
        }
        return image
    }
}

/// The active built-in screen reported by CoreDevice's `getdisplayinfo`, including foldable panels.
struct PhysicalDisplay: Equatable, Sendable {
    let display: DisplayInfo
    let displayID: Int
    let uniqueID: String?
    let isFoldable: Bool
    let showsInnerPanel: Bool
    let currentOrientation: DeviceOrientation?
}

enum DisplayQuery {
    static let feature = "com.apple.coredevice.feature.getdisplayinfo"

    static func request() -> XPCDictionary {
        CoreDeviceInvocation.request(feature: feature, input: [:])
    }

    static func primaryDisplay(from reply: XPCDictionary) throws -> DisplayInfo {
        try activeDisplay(from: reply).display
    }

    /// Picks the active built-in display. On foldable iPhones the cover stays marked `primary`,
    /// while the inner panel is a second integrated display with its own `displayId` and `uniqueId`.
    static func activeDisplay(from reply: XPCDictionary, preferredDisplayID: Int? = nil) throws -> PhysicalDisplay {
        let output = try CoreDeviceInvocation.output(of: reply, feature: feature)
        let rawDisplays = output["displays"]?.arrayValue ?? []
        struct Entry {
            let external: Bool
            let primary: Bool
            let active: Bool
            let isLit: Bool
            let displayID: Int
            let uniqueID: String?
            let orientation: DeviceOrientation?
            let width: Double
            let height: Double
            let pointScale: Double
            var area: Double { width * height }
        }
        let parsed: [Entry] = rawDisplays.compactMap { entry in
            let modeSize = entry["currentMode"]?["size"]?.arrayValue
            let nativeSize = entry["nativeSize"]?.arrayValue
            let size = positiveSize(modeSize) ?? positiveSize(nativeSize)
            guard let (width, height) = size else { return nil }
            let backlight = entry["backlightState"]?.stringValue
            let pointScale = entry["pointScale"]?.doubleValue
                ?? entry["currentMode"]?["preferredUIScale"]?.doubleValue ?? 3
            return Entry(
                external: entry["external"]?.boolValue ?? false,
                primary: entry["primary"]?.boolValue ?? false,
                active: entry["active"]?.boolValue ?? false,
                isLit: backlight != nil && backlight != "off",
                displayID: entry["displayId"]?.intValue ?? 1,
                uniqueID: entry["uniqueId"]?.stringValue,
                orientation: DeviceOrientation.displayRotation(entry["currentOrientation"]?.stringValue),
                width: width,
                height: height,
                pointScale: pointScale
            )
        }
        let builtIn = parsed.filter { !$0.external }
        let candidates = builtIn.isEmpty ? parsed : builtIn
        let chosen = candidates.first(where: { $0.active })
            ?? candidates.first(where: { $0.isLit })
            ?? preferredDisplayID.flatMap { id in candidates.first(where: { $0.displayID == id }) }
            ?? candidates.first(where: { $0.primary })
            ?? candidates.first
        guard let chosen else {
            throw DeviceHubError.serviceFailed(L("The device reported no primary display"))
        }
        let isFoldable = candidates.count >= 2
        let minArea = candidates.map(\.area).min() ?? chosen.area
        let showsInnerPanel = isFoldable && (chosen.area > minArea || !chosen.primary)
        return PhysicalDisplay(
            display: DisplayInfo(pixelWidth: chosen.width, pixelHeight: chosen.height, pointScale: chosen.pointScale),
            displayID: chosen.displayID,
            uniqueID: chosen.uniqueID,
            isFoldable: isFoldable,
            showsInnerPanel: showsInnerPanel,
            currentOrientation: chosen.orientation
        )
    }

    private static func positiveSize(_ values: [XPCValue]?) -> (Double, Double)? {
        guard let values, values.count == 2,
              let width = values[0].doubleValue, let height = values[1].doubleValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }
}

enum AppLaunch {
    static let feature = "com.apple.coredevice.feature.launchapplication"

    static func request(bundleID: String) -> XPCDictionary {
        let options = (try? PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)) ?? Data()
        return CoreDeviceInvocation.request(feature: feature, input: [
            "applicationSpecifier": ["bundleIdentifier": ["_0": .string(bundleID)]],
            "options": [
                "arguments": [],
                "environmentVariables": [:],
                "standardIOUsesPseudoterminals": true,
                "startStopped": false,
                "terminateExisting": true,
                "user": ["shortName": "mobile"],
                "platformSpecificOptions": .data(options),
            ],
            "standardIOIdentifiers": [:],
        ])
    }
}
