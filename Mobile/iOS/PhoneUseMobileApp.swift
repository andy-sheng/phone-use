import PhoneUseRemote
import SwiftUI

/// The iPhone or iPad this app runs on, as messages name it.
enum ThisDevice {
    @MainActor static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    @MainActor static var name: String { isPad ? "iPad" : "iPhone" }

    /// How Macs list this iPhone among their devices: its UDID, which only a Mac attached by
    /// cable can tell. Kept once learned, so the device is known over the network as well.
    @MainActor static var remoteID: String? = UserDefaults.standard.string(forKey: "thisDeviceID") {
        didSet { UserDefaults.standard.set(remoteID, forKey: "thisDeviceID") }
    }

    /// Whether a Mac's device is this very iPhone. Its picture can show here, but a touch on it
    /// would land on this screen and come back as another touch.
    @MainActor static func isThis(_ device: RemoteDevice) -> Bool {
        isThis(device.id) && device.platform == .ios && !device.isVirtual
    }

    @MainActor static func isThis(_ deviceID: String) -> Bool {
        remoteID.map { RemoteUSB.isSameDevice($0, deviceID) } ?? false
    }
}

enum MobileTheme {
    static let ink = Color(red: 0.045, green: 0.13, blue: 0.15)
    static let mint = Color(red: 0.65, green: 0.97, blue: 0.86)
    static let headerGradient = LinearGradient(
        colors: [ink, Color(red: 0.07, green: 0.25, blue: 0.26)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    static let accent = Color(uiColor: UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 0.39, green: 0.88, blue: 0.78, alpha: 1)
        }
        return UIColor(red: 0.0, green: 0.40, blue: 0.36, alpha: 1)
    })
}

extension RemoteMacKind {
    var symbolName: String {
        switch self {
        case .macBook: "macbook"
        case .iMac: "desktopcomputer"
        case .macMini: "macmini"
        case .macStudio: "macstudio"
        case .macPro: "macpro.gen3"
        }
    }
}

extension RemoteDevice {
    /// iPhone, iPad or Android phone; a simulator carries a play badge.
    var symbolName: String {
        if platform == .android { return "smartphone" }
        let tablet = productType.map { $0.hasPrefix("iPad") } ?? name.localizedCaseInsensitiveContains("iPad")
        if isVirtual { return tablet ? "ipad.badge.play" : "iphone.badge.play" }
        return tablet ? "ipad" : "iphone"
    }
}

/// A hardware symbol on a rounded tile, the icon style for Macs and devices alike.
struct HardwareIcon: View {
    /// Rows that show other icons use this size too, so their text lines up with hardware rows.
    static let defaultSize: CGFloat = 46

    let symbol: String
    var size: CGFloat = defaultSize
    /// Greyed out for hardware that is not reachable or not ready.
    var dimmed = false
    /// White on the dark header cards.
    var onDark = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.46))
            .foregroundStyle(onDark ? Color.white : dimmed ? Color.secondary : MobileTheme.accent)
            .frame(width: size, height: size)
            .background(onDark ? Color.white.opacity(0.12) : dimmed ? Color(.tertiarySystemFill) : MobileTheme.accent.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A Mac's product line. A Mac that did not say which it is, and whose name does not tell,
/// gets a generic "a Mac" symbol unlike any single line's.
struct MacIcon: View {
    let kind: RemoteMacKind?
    var size: CGFloat = HardwareIcon.defaultSize
    /// Greyed out for a Mac that is not nearby.
    var dimmed = false
    /// White on the dark header cards.
    var onDark = false

    var body: some View {
        HardwareIcon(symbol: kind?.symbolName ?? "desktopcomputer.and.macbook", size: size, dimmed: dimmed, onDark: onDark)
    }
}

struct DeviceIcon: View {
    let device: RemoteDevice
    var size: CGFloat = HardwareIcon.defaultSize

    var body: some View {
        HardwareIcon(symbol: device.symbolName, size: size, dimmed: !device.isReady)
    }
}

extension View {
    /// Inset grouped sections, kept to a readable width in a wide window. A sidebar keeps the
    /// system's margins instead.
    @ViewBuilder
    func mobileListStyle(centered: Bool = true) -> some View {
        if centered {
            GeometryReader { geometry in
                self.listStyle(.insetGrouped)
                    .listSectionSpacing(20)
                    .headerProminence(.increased)
                    .contentMargins(.horizontal, max(16, (geometry.size.width - 680) / 2), for: .scrollContent)
            }
        } else {
            listStyle(.insetGrouped)
                .listSectionSpacing(20)
                .headerProminence(.increased)
        }
    }
}

/// PhoneUse for iPhone and iPad: a remote front end for the devices connected to a Mac running
/// PhoneUse. The Mac does all device work; this app pairs with it, shows the video and sends input.
/// On iPad, devices can also open in windows of their own.
@main
struct PhoneUseMobileApp: App {
    @StateObject private var store = HostStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(store)
                .tint(MobileTheme.accent)
        }
        .commands { DeviceCommands() }
        .onChange(of: scenePhase) { previous, phase in
            // Macs may have restarted or come and gone while the app was in the background.
            if phase == .active, previous == .background { store.restartBrowsing() }
        }

        WindowGroup(L("Device"), for: DeviceWindowValue.self) { $value in
            DeviceWindow(value: $value)
                .environmentObject(store)
                .tint(MobileTheme.accent)
        }
    }
}
