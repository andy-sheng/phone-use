import PhoneUseKit
import SwiftUI

/// ADB discovery and a PhoneUse session have separate lifetimes.
enum AndroidSidebarStatus {
    case ready, connecting, connected, failed, probing, unauthorized, offline, disconnected, unavailable
    /// An installed emulator that has not booted.
    case shutDown, starting, shuttingDown

    init(device: DeviceSummary, connecting: Bool, failed: Bool) {
        switch device.state {
        case .ready:
            if connecting || device.session == "opening" { self = .connecting }
            else if failed || device.session == "failed" { self = .failed }
            else { self = device.session == "open" ? .connected : .ready }
        case .probing: self = .probing
        case .unauthorized: self = .unauthorized
        case .offline: self = .offline
        case .disconnected where device.stoppedAVDName != nil:
            if failed { self = .failed }
            else if connecting || device.simulatorState == "Booting" { self = .starting }
            else { self = device.simulatorState == "Shutting Down" ? .shuttingDown : .shutDown }
        case .disconnected: self = .disconnected
        default: self = .unavailable
        }
    }

    var needsAttention: Bool {
        switch self {
        case .failed, .unauthorized, .offline, .unavailable: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .ready: L("Ready to connect")
        case .connecting: L("Connecting…")
        case .connected: L("Connected")
        case .failed: L("Connection failed")
        case .probing: L("Checking device…")
        case .unauthorized: L("Awaiting authorization")
        case .offline: L("Device offline")
        case .disconnected: L("Disconnected")
        case .unavailable: L("Device Not Ready")
        case .shutDown: L("Shut down")
        case .starting: L("Starting")
        case .shuttingDown: L("Shutting down")
        }
    }

    func subtitle(for device: DeviceSummary) -> String {
        guard self != .disconnected else { return title }
        let transport = device.connection == "emulator" ? L("Simulator") : device.connectionDescription
        return "\(transport) · \(title)"
    }
}

/// The sidebar reflects discovery state even when the screen preview is closed.
struct SidebarDeviceIcon: View {
    let device: DeviceSummary
    let androidStatus: AndroidSidebarStatus?

    private var isLit: Bool {
        guard device.isSimulator, let state = device.simulatorState else { return device.isReady }
        return state == "Booted"
    }

    private var isDuo: Bool { device.isFoldablePhone }
    private var deviceWidth: CGFloat { device.isPad ? 16 : isDuo ? 14 : 11 }
    private var cornerRadius: CGFloat { device.isPad ? 2 : isDuo ? 2.4 : 2.8 }
    private var outline: Color { isLit ? .black : .secondary.opacity(0.45) }

    private var statusDescription: String {
        if let androidStatus { return androidStatus.subtitle(for: device) }
        if device.isHibernated { return L("Hibernated") }
        if !device.isSimulator {
            if device.isReady { return L("Connected") }
            return device.isAttached ? L("Not ready") : L("Not connected")
        }
        return switch device.simulatorState {
        case "Booted": L("Running")
        case "Booting": L("Starting")
        case "Shutting Down": L("Shutting down")
        case "Shutdown": L("Shut down")
        default: device.isReady ? L("Running") : L("Unavailable")
        }
    }

    var body: some View {
        ZStack {
            Circle().fill(.primary.opacity(isLit ? 0.20 : 0.06))
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(isLit ? Color(red: 0.30, green: 0.77, blue: 0.95) : .clear)
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(outline, lineWidth: isLit ? 0.9 : 0.7)
                }
                .overlay(alignment: isDuo ? .topTrailing : .top) {
                    if !device.isPad && !device.isAndroid {
                        Capsule()
                            .fill(outline)
                            .frame(width: isDuo ? 1.5 : 3.2, height: 1.2)
                            .padding(.top, 1.8)
                            .padding(.trailing, isDuo ? 2 : 0)
                    }
                }
                .overlay(alignment: .bottom) {
                    Capsule().fill(outline)
                        .frame(width: deviceWidth * 0.33, height: 0.7)
                        .padding(.bottom, 1.6)
                }
                .frame(width: deviceWidth, height: 20)
        }
        .frame(width: 32, height: 32)
        .overlay(alignment: .bottomTrailing) {
            if device.isHibernated {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .offset(x: -1, y: -1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("\(device.isSimulator || device.isHibernated ? L("Simulator") : device.platformName), \(statusDescription)"))
        .help(statusDescription)
    }
}
