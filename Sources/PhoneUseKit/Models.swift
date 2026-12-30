import Foundation

/// A device as reported by the daemon.
public struct DeviceSummary: Codable, Hashable, Identifiable, Sendable {
    public enum Platform: String, Codable, Sendable {
        case ios
        case android
    }

    public enum State: String, Codable, Sendable {
        case disconnected
        case probing
        case untrusted
        case developerModeOff
        case developerImageMissing
        case ready
        case unauthorized
        case offline
        /// The device refused this Mac's Wi-Fi pairing; a USB connection or a new pairing renews it.
        case wirelessPairingExpired
    }

    public var id: String { udid }
    public let udid: String
    public let platform: Platform
    /// How the Mac reaches the device: `usb`, `network` (Wi-Fi), `emulator` (Android),
    /// `simulator` (an iOS simulator installed on this Mac) or `snapshot` (a hibernated simulator).
    public let connection: String
    /// Power state in CoreSimulator's words, present while an iOS simulator and its runtime, or an
    /// Android emulator's AVD, remain available.
    public let simulatorState: String?
    /// The AVD of an Android emulator, booted or not. It stays the same while `udid` changes from
    /// `avd:<name>` to the adb serial and back.
    public let avd: String?
    public let name: String
    public let productType: String?
    public private(set) var productVersion: String?
    public let buildVersion: String?
    public let state: State
    public let paired: Bool?
    public let developerMode: Bool?
    public let developerImage: Bool?
    /// Whether the device is paired for Wi-Fi, which happens on its own while it is on USB.
    public let wireless: Bool?
    /// Whether macOS itself may reach the device over Wi-Fi, as Finder's "Show this iPhone when
    /// on Wi-Fi" allows. Known only while the device is on USB.
    public let systemWifi: Bool?
    /// Where an iOS device is reached beyond the local network, such as its Tailscale name, as
    /// the user typed it. The device is found there wherever it is.
    public let remoteAddress: String?
    /// `closed`, `opening`, `open` or `failed`.
    public let session: String
    public let error: String?

    private enum CodingKeys: String, CodingKey {
        case udid, platform, connection, simulatorState, avd, name, productType, productVersion, buildVersion, state
        case paired, developerMode, developerImage, wireless, systemWifi, remoteAddress, session, error
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        udid = try values.decode(String.self, forKey: .udid)
        // Older daemons only discover Apple devices and do not send this field.
        platform = try values.decodeIfPresent(Platform.self, forKey: .platform) ?? .ios
        connection = try values.decode(String.self, forKey: .connection)
        simulatorState = try values.decodeIfPresent(String.self, forKey: .simulatorState)
        avd = try values.decodeIfPresent(String.self, forKey: .avd)
        name = try values.decode(String.self, forKey: .name)
        productType = try values.decodeIfPresent(String.self, forKey: .productType)
        productVersion = try values.decodeIfPresent(String.self, forKey: .productVersion)
        buildVersion = try values.decodeIfPresent(String.self, forKey: .buildVersion)
        state = try values.decode(State.self, forKey: .state)
        paired = try values.decodeIfPresent(Bool.self, forKey: .paired)
        developerMode = try values.decodeIfPresent(Bool.self, forKey: .developerMode)
        developerImage = try values.decodeIfPresent(Bool.self, forKey: .developerImage)
        wireless = try values.decodeIfPresent(Bool.self, forKey: .wireless)
        systemWifi = try values.decodeIfPresent(Bool.self, forKey: .systemWifi)
        remoteAddress = try values.decodeIfPresent(String.self, forKey: .remoteAddress)
        session = try values.decode(String.self, forKey: .session)
        error = try values.decodeIfPresent(String.self, forKey: .error)
    }

    public var isAttached: Bool { state != .disconnected }

    /// A device paired entirely over Wi-Fi may first learn its OS version when
    /// the worker opens its tunnel. Use that version for video and HID policy.
    func withProductVersion(_ version: String?) -> DeviceSummary {
        var updated = self
        updated.productVersion = version ?? productVersion
        return updated
    }

    public var isReady: Bool { state == .ready }
    public var isWired: Bool { connection == "usb" }
    /// An iOS simulator, controlled in-process through CoreSimulator rather than a device link.
    public var isSimulator: Bool { platform == .ios && connection == "simulator" }
    /// A simulator kept only as a snapshot; resuming it creates a new simulator.
    public var isHibernated: Bool { platform == .ios && connection == SimulatorSnapshot.connection }
    /// An iOS simulator or Android emulator installed on this Mac that is off or still booting.
    public var canStartSimulator: Bool {
        (isSimulator || stoppedAVDName != nil) && state == .disconnected && ["Shutdown", "Booting"].contains(simulatorState ?? "")
    }
    /// Installed simulators remain available in the sidebar while powered off.
    public var isAvailable: Bool { isAttached || ((isSimulator || stoppedAVDName != nil) && simulatorState != nil) }
    /// Whether both are one device: an Android emulator has another identifier once it has booted.
    public func isSameDevice(as other: DeviceSummary) -> Bool {
        udid == other.udid || (avd != nil && avd == other.avd)
    }
    /// Whether an identifier names this device. An emulator also answers to its `avd:<name>` while it runs.
    public func hasIdentifier(_ identifier: String) -> Bool {
        [udid, deviceIdentifier, avd.map { AndroidEmulators.idPrefix + $0 }].contains { $0?.caseInsensitiveCompare(identifier) == .orderedSame }
    }
    public var connectionDescription: String {
        switch connection {
        case "usb": "USB"
        case "network": "Wi-Fi"
        case "simulator": L("Simulator")
        case "emulator": L("Emulator")
        case SimulatorSnapshot.connection: L("Hibernated")
        default: connection.capitalized
        }
    }
    public var osMajorVersion: Int {
        Int(productVersion?.split(separator: ".").first ?? "") ?? 0
    }
    public var osDescription: String? { productVersion.map { "\(isAndroid ? "Android" : isPad ? "iPadOS" : "iOS") \($0)" } }
    public var isAndroid: Bool { platform == .android }
    public var isPad: Bool { !isAndroid && productType?.hasPrefix("iPad") == true }

    /// The buttons this model has, in the order they are offered to agents and in every interface.
    public var buttons: [HardwareButton] {
        if isAndroid { return [.back, .home, .appSwitch, .volumeUp, .volumeDown, .lock, .screenshot] }
        var buttons: [HardwareButton] = [.home, .lock, .volumeUp, .volumeDown]
        if hasActionButton { buttons.append(.action) }
        if hasCameraControl { buttons.append(.cameraControl) }
        buttons.append(.siri)
        if !hasHomeButton { buttons.append(.screenshot) }
        return buttons
    }

    /// How many fingers the input channel carries at once: the slots of an iPhone's touchscreen
    /// report, the two points of a simulator's digitizer event, or scrcpy's pointers.
    public var maximumTouches: Int { isAndroid ? 10 : isSimulator ? 2 : 5 }

    /// The first number of `iPhone17,3`. A simulator reports the model's name as its product type.
    private var iPhoneGeneration: Int {
        guard !isAndroid, let productType else { return 0 }
        let identifier = Self.marketingNames.first { $0.value == productType }?.key ?? productType
        guard identifier.hasPrefix("iPhone") else { return 0 }
        return Int(identifier.dropFirst("iPhone".count).prefix(while: \.isNumber)) ?? 0
    }

    /// iPhone 15 Pro and later, except iPhone Duo. Both follow Apple's tech specs, and a model newer
    /// than those listed here is taken to have the button.
    private var hasActionButton: Bool { iPhoneGeneration >= 16 && !isFoldablePhone }
    /// iPhone 16 and later, except the e models. Simulators ignore it.
    private var hasCameraControl: Bool {
        iPhoneGeneration >= 17 && !["iPhone 16e", "iPhone 17e"].contains(modelName) && !isSimulator && !isHibernated
    }

    /// iPhones and iPads with a Home button that can run iOS 17 or later. The connection to a simulator
    /// asks CoreSimulator instead, which knows every model.
    var hasHomeButton: Bool { !isAndroid && productType.map(Self.homeButtonProducts.contains) == true }
    private static let homeButtonProducts: Set<String> = [
        "iPhone12,8", "iPhone14,6",                                         // iPhone SE (2nd, 3rd generation)
        "iPad7,1", "iPad7,2", "iPad7,3", "iPad7,4",                         // iPad Pro 12.9 (2nd), 10.5
        "iPad7,5", "iPad7,6", "iPad7,11", "iPad7,12",                       // iPad (6th, 7th)
        "iPad11,1", "iPad11,2", "iPad11,3", "iPad11,4",                     // iPad mini (5th), Air (3rd)
        "iPad11,6", "iPad11,7", "iPad12,1", "iPad12,2",                     // iPad (8th, 9th)
        "iPhone SE 2nd generation", "iPhone SE 3rd generation",             // the same as simulators
        "iPad 7th generation", "iPad 8th generation", "iPad 9th generation",
        "iPad mini 5th generation", "iPad Air 3rd generation",
    ]
    /// A book-style foldable iPhone, such as iPhone Duo (physical or simulator).
    public var isFoldablePhone: Bool {
        !isAndroid && modelName?.localizedCaseInsensitiveContains("Duo") == true
    }
    public var platformName: String { isAndroid ? "Android" : isPad ? "iPad" : "iPhone" }
    public var deviceIcon: String { isAndroid ? "candybarphone" : isPad ? "ipad" : "iphone" }
    public var deviceIdentifier: String {
        if isAndroid && udid.hasPrefix("android:") { return String(udid.dropFirst("android:".count)) }
        if let stoppedAVDName { return stoppedAVDName }
        if isSimulator && udid.hasPrefix("simulator:") { return String(udid.dropFirst("simulator:".count)) }
        if isHibernated && udid.hasPrefix(SimulatorSnapshot.prefix) { return String(udid.dropFirst(SimulatorSnapshot.prefix.count)) }
        return udid
    }

    /// Marketing name for recent models, the hardware identifier otherwise.
    public var modelName: String? {
        guard let productType else { return nil }
        return isAndroid ? productType : Self.marketingNames[productType] ?? productType
    }

    private static let marketingNames: [String: String] = [
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air", "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro", "iPhone19,3": "iPhone 18 Pro Max",
        "iPhone19,4": "iPhone Duo",
    ]
}

extension DeviceSummary {
    /// The sidebar and `list_devices` row of a hibernated simulator.
    init(snapshot: SimulatorSnapshot) {
        udid = snapshot.deviceID
        platform = .ios
        connection = SimulatorSnapshot.connection
        simulatorState = "Hibernated"
        avd = nil
        name = snapshot.name
        productType = snapshot.productType
        productVersion = snapshot.runtimeVersion
        buildVersion = snapshot.runtimeBuild
        state = .disconnected
        paired = nil
        developerMode = nil
        developerImage = nil
        wireless = nil
        systemWifi = nil
        remoteAddress = nil
        session = "closed"
        error = nil
    }
}

public struct DisplayInfo: Codable, Equatable, Sendable {
    public let pixelWidth: Double
    public let pixelHeight: Double
    public let pointScale: Double
    var androidRotation: Int?
    var geometryID: String?
    /// Android punch holes and notches as `[x, y, width, height]` of the upright screen.
    var screenCutouts: [[Double]]?
    /// The Android logical display size this session chose (`wm size`), in the natural orientation.
    var screenSizeOverride: [Int]?
    /// Whether the Android panel is landscape when upright. Sent while an overridden logical
    /// display has another shape than the panel, which then no longer shows it.
    var androidNaturalLandscape: Bool?
    /// The Android panel's density: pixels per 160 density-independent pixels.
    var androidDensity: Double?

    var androidFrameOrientation: DeviceOrientation? {
        guard let rotation = androidRotation, (0...3).contains(rotation) else { return nil }
        let naturalLandscape = androidNaturalLandscape ?? ((pixelWidth > pixelHeight) != (rotation % 2 == 1))
        return DeviceOrientation.allCases[((naturalLandscape ? 1 : 0) - rotation + 4) % 4]
    }

    /// Display cutouts normalized to the upright screen: (0, 0) is its top-left corner.
    public var uprightScreenCutouts: [CGRect] {
        (screenCutouts ?? []).compactMap { values in
            guard values.count == 4, values.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
                  values[2] > 0, values[3] > 0 else { return nil }
            return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
    }

    var androidScreenSize: DeviceScreenSize? {
        guard let size = screenSizeOverride, size.count == 2 else { return nil }
        return try? DeviceScreenSize(width: size[0], height: size[1])
    }

    public var pointWidth: Double { pixelWidth / pointScale }
    public var pointHeight: Double { pixelHeight / pointScale }

    /// The screen's width for showing devices at one scale. Android's points are pixels, as its
    /// input takes, which would show a phone about three times as large as an iPhone, so this
    /// counts density-independent pixels there. Without a density, the short side is a typical
    /// phone's.
    public var previewPointWidth: Double {
        guard androidRotation != nil else { return pointWidth }
        if let androidDensity, androidDensity > 0 { return pixelWidth * 160 / androidDensity }
        return pixelWidth / min(pixelWidth, pixelHeight) * Self.typicalAndroidShortSide
    }

    public static let typicalAndroidShortSide = 412.0
}

public enum TouchPhase: Sendable {
    case began
    case moved
    case ended
}

public enum HardwareButton: String, CaseIterable, Sendable {
    case home
    case lock
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case siri
    case back
    case appSwitch = "app_switch"
    /// iPhone's Action button.
    case action
    /// iPhone's Camera Control, pressed all the way down. On a phone lying still iOS asks for a second
    /// press before it opens the camera.
    case cameraControl = "camera_control"
    /// The device's own screenshot, taken as if by hand: the picture goes to its photo library and
    /// the foreground app is told. Reading the screen from the Mac does neither.
    case screenshot

    var usage: (page: UInt64, code: UInt64)? {
        switch self {
        case .home: (0x0C, 0x40)
        case .lock: (0x0C, 0x30)
        case .volumeUp: (0x0C, 0xE9)
        case .volumeDown: (0x0C, 0xEA)
        case .siri: (0x0C, 0xCF)
        case .action: (0x0B, 0x2D)
        case .cameraControl: (0x90, 0x21)
        case .back, .appSwitch, .screenshot: nil
        }
    }

    /// iOS interprets a 500 ms Power hold as Siri. Lock uses a short press instead, and so do
    /// combinations: Lock and Volume Up take a screenshot, and bring up the power off slider when held.
    var defaultHold: Duration {
        switch self {
        case .lock, .screenshot: .milliseconds(100)
        case .siri: .seconds(1)
        // iOS runs the action after 400 ms; a shorter press only shows what the button is set to.
        case .action: .milliseconds(600)
        default: .milliseconds(60)
        }
    }

    static func defaultHold(_ buttons: [HardwareButton]) -> Duration {
        buttons.count == 1 ? buttons[0].defaultHold : .milliseconds(100)
    }

    /// iPhone starts the Emergency SOS countdown when the side button and a volume button stay down
    /// after the power off slider appears, and then places the call.
    static let longestSOSHold: Duration = .seconds(3)

    /// A press is one button or several different ones held together. Screenshot stands for a whole
    /// combination with its own timing, so it takes neither other buttons nor a duration.
    public static func check(_ buttons: [HardwareButton], duration: Duration?) throws {
        guard !buttons.isEmpty, Set(buttons).count == buttons.count else {
            throw DeviceHubError.serviceFailed(L("Buttons pressed together must be different"))
        }
        guard !buttons.contains(.screenshot) || buttons.count == 1 && duration == nil else {
            throw DeviceHubError.serviceFailed(L("The screenshot button takes no other buttons and no duration"))
        }
    }

    /// The physical buttons iOS needs held together. Models with a Home button take a screenshot with
    /// Lock and Home, but SpringBoard does not combine those two when they are sent from the Mac: it
    /// locks the screen. Refuse rather than do that.
    static func iOSButtons(_ buttons: [HardwareButton], duration: Duration?, hasHomeButton: Bool) throws -> [HardwareButton] {
        let isHomeScreenshot = buttons == [.screenshot] || Set(buttons).isSuperset(of: [.lock, .home])
        guard !hasHomeButton || !isHomeScreenshot else {
            throw DeviceHubError.capabilityUnavailable(L("Screenshot button on devices with a Home button"))
        }
        if buttons.contains(.lock), buttons.contains(.volumeUp) || buttons.contains(.volumeDown),
           let duration, duration > longestSOSHold {
            throw DeviceHubError.serviceFailed(L("Hold Lock and a volume button for at most 3 seconds. iPhone calls emergency services when they stay down"))
        }
        return buttons == [.screenshot] ? [.lock, .volumeUp] : buttons
    }

    /// Presses the buttons in order, holds them together and lets go in reverse. A failure or
    /// cancellation still releases every button that may be down.
    static func hold(_ buttons: [HardwareButton], for duration: Duration,
                     send: (HardwareButton, _ down: Bool) async throws -> Void) async throws {
        var held: [HardwareButton] = []
        do {
            for button in buttons {
                held.append(button)
                try await send(button, true)
            }
            try await Task.sleep(for: duration)
            while let button = held.last {
                try await send(button, false)
                held.removeLast()
            }
        } catch {
            for button in held.reversed() { try? await send(button, false) }
            throw error
        }
    }
}

public enum DeviceHubError: Error, CustomStringConvertible, Sendable {
    case daemonUnavailable(String)
    case daemon(code: String, message: String)
    case deviceNotFound(String)
    case deviceNotReady(String)
    case capabilityUnavailable(String)
    case serviceFailed(String)
    case connectionClosed
    case timeout(String)

    public var description: String {
        switch self {
        case .daemonUnavailable(let detail):
            L("\(PhoneUseConfiguration.current.displayName) is not running (\(detail)). Open \(PhoneUseConfiguration.current.displayName) first.")
        case .daemon(_, let message): localizedDaemonMessage(message)
        case .deviceNotFound(let query): L("No device matches '\(query)'")
        case .deviceNotReady(let detail): detail
        case .capabilityUnavailable(let name): L("Device does not offer capability: \(name)")
        case .serviceFailed(let detail): detail
        case .connectionClosed: L("The connection to the device closed")
        case .timeout(let what): L("Timed out \(what)")
        }
    }
}
