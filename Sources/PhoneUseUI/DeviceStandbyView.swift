import PhoneUseKit
import SwiftUI

/// The device stage before starting a simulator or opening a screen preview.
struct DeviceStandbyView: View {
    let device: DeviceSummary
    let isConnecting: Bool
    let status: String?
    let error: String?
    let connect: () -> Void
    let cancel: () -> Void

    private var isStarting: Bool { device.canStartSimulator }

    var body: some View {
        LinearGradient(colors: [Color(red: 0.13, green: 0.34, blue: 0.60),
                                Color(red: 0.25, green: 0.65, blue: 0.77)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { area in
                    let shortSide = min(area.size.width, area.size.height)
                    VStack {
                        if !device.isAndroid && !device.isPad && area.size.height > area.size.width {
                            Capsule().fill(.black.opacity(0.85))
                                .frame(width: shortSide * 0.24, height: shortSide * 0.055)
                        }
                        Spacer()
                        Capsule().fill(.white.opacity(0.65))
                            .frame(width: shortSide * 0.32, height: max(2, shortSide * 0.012))
                    }
                    .padding(.vertical, shortSide * 0.035)
                    .frame(maxWidth: .infinity)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay {
                ViewThatFits(in: .vertical) {
                    connectionControls
                    ScrollView { connectionControls }
                }
            }
            .environment(\.colorScheme, .dark)
    }

    private var connectionControls: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Text(device.name)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text([device.osDescription ?? device.platformName,
                      device.isSimulator || device.connection == "emulator" ? device.connectionDescription : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if isConnecting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status ?? (isStarting ? L("Starting…") : L("Connecting…")))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button(L("Cancel"), action: cancel)
                    .glassButton()
                    .accessibilityIdentifier(isStarting ? "simulator.start.cancel" : "device.connection.cancel")
            } else {
                if let error {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .frame(maxWidth: 360)
                }
                Button(action: connect) {
                    if isStarting {
                        Text(error == nil ? L("Start") : L("Retry"))
                    } else {
                        Label(error == nil ? L("View Screen") : L("Retry"), systemImage: "rectangle.inset.filled")
                    }
                }
                .glassButton(prominent: !isStarting)
                .controlSize(.large)
                .accessibilityIdentifier(isStarting ? "simulator.start" : "device.connect")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }
}
