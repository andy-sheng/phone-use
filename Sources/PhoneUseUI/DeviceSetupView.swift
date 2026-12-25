import PhoneUseKit
import SwiftUI

/// Walks the user through what a device needs before it can be mirrored and controlled.
struct DeviceSetupView: View {
    @EnvironmentObject private var model: DeviceListModel
    let device: DeviceSummary
    /// Opens nearby Wi-Fi pairing, for a device whose Wi-Fi pairing expired away from a cable.
    var pairWirelessly: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: device.deviceIcon)
                    .font(.system(size: 26, weight: .light))
                    .frame(width: 48, height: 48)
                    .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.title3.weight(.semibold))
                    Text(headline).font(.callout).foregroundStyle(.secondary)
                }
            }
            steps
            if let progress = model.actionInProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress).foregroundStyle(.secondary)
                }
            }
            if let error = model.actionError ?? device.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: 440, alignment: .leading)
        .padding(28)
        .glassCard(cornerRadius: 26)
    }

    private var headline: String {
        if device.isAndroid {
            return switch device.state {
            case .disconnected: L("Not connected")
            case .probing: L("Checking…")
            case .unauthorized, .untrusted: L("Allow USB debugging")
            case .offline: L("Device is offline")
            case .ready: L("Ready")
            default: L("Enable USB debugging")
            }
        }
        return switch device.state {
        case .disconnected: L("Not connected")
        case .probing: L("Checking…")
        case .untrusted: L("Trust this Mac")
        case .unauthorized: L("Authorize this computer")
        case .offline: L("Device is offline")
        case .developerModeOff: L("Turn on Developer Mode")
        case .developerImageMissing: L("Preparing developer services")
        case .wirelessPairingExpired: L("Wi-Fi pairing expired")
        case .ready: L("Ready")
        }
    }

    @ViewBuilder
    private var steps: some View {
        if device.isAndroid {
            androidSteps
        } else {
            appleSteps
        }
    }

    @ViewBuilder
    private var androidSteps: some View {
        switch device.state {
        case .disconnected:
            // A remembered device already allowed USB debugging; only the connection is missing.
            switch device.connection {
            case "emulator" where device.simulatorState == "Shutting Down":
                Text(L("\(device.name) is shutting down…"))
            case "emulator":
                Text(L("Start \(device.name) from Device Manager in Android Studio."))
            case "network":
                Text(L("Connect \(device.name) to this Mac with a USB cable, or turn on Wireless debugging on the same Wi-Fi network as this Mac."))
            default:
                Text(L("Connect \(device.name) to this Mac with a USB cable."))
            }
        case .probing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("Reading device information…"))
            }
        case .unauthorized, .untrusted:
            Step(number: 1, text: L("Unlock the Android device and keep it connected with a USB cable."))
            Step(number: 2, text: L("Accept the Allow USB debugging prompt on the device. You can select Always allow from this computer."))
            Step(number: 3, text: L("If the prompt does not appear, reconnect the USB cable and check that USB debugging is enabled in Developer options."))
        case .offline:
            Step(number: 1, text: L("Unlock the Android device and reconnect the USB cable."))
            Step(number: 2, text: L("If it remains offline, turn USB debugging off and on in Developer options, then accept the authorization prompt."))
            Text(L("The device list updates automatically when the connection is ready."))
                .foregroundStyle(.secondary)
        case .ready:
            EmptyView()
        default:
            Step(number: 1, text: L("Connect the Android device to this Mac with a USB data cable and unlock it."))
            Step(number: 2, text: L("In Settings, enable Developer options and turn on USB debugging. On most devices, tap Build number seven times to enable Developer options."))
            Step(number: 3, text: L("Accept the Allow USB debugging prompt on the device."))
        }
    }

    @ViewBuilder
    private var appleSteps: some View {
        switch device.state {
        case .disconnected where device.isSimulator:
            Text(device.simulatorState == "Shutting Down"
                 ? L("\(device.name) is shutting down…")
                 : L("This simulator is unavailable. Check that its runtime is installed in Xcode."))
        case .disconnected:
            if device.wireless == true {
                Text(L("Connect \(device.name) to this Mac with a USB cable, or unlock it on the same Wi-Fi network as this Mac."))
            } else {
                Text(L("Connect \(device.name) to this Mac with a USB cable."))
            }
        case .probing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("Reading device information…"))
            }
        case .untrusted, .unauthorized:
            Step(number: 1, text: L("Unlock the \(appleDeviceName)."))
            Step(number: 2, text: L("Tap Trust when it asks whether to trust this computer, then enter the passcode."))
            actionButton(L("Ask to Trust This Mac"), progress: L("Waiting for the \(appleDeviceName) to trust this Mac…")) {
                try await DeviceHub.shared.pair($0)
            }
        case .offline:
            Text(L("Unlock \(device.name) and reconnect it to this Mac with a USB cable."))
        case .developerModeOff:
            Step(number: 1, text: L("Make the Developer Mode switch appear on the \(appleDeviceName)."))
            actionButton(L("Show Developer Mode Setting"), progress: L("Revealing Developer Mode…")) {
                try await DeviceHub.shared.revealDeveloperMode($0)
            }
            Step(number: 2, text: L("On the \(appleDeviceName), open Settings › Privacy & Security › Developer Mode and turn it on."))
            Step(number: 3, text: L("Restart when asked. After the restart, unlock the \(appleDeviceName) and confirm Turn On."))
        case .developerImageMissing:
            Text(L("Installing developer services on the \(appleDeviceName). The first time needs an internet connection."))
            actionButton(L("Retry"), progress: L("Installing developer services…")) {
                try await DeviceHub.shared.mountDeveloperImage($0)
            }
        case .wirelessPairingExpired:
            Text(L("The \(appleDeviceName) no longer accepts this Mac's Wi-Fi pairing, for example after this Mac was removed from its trusted computers."))
                .fixedSize(horizontal: false, vertical: true)
            Step(number: 1, text: L("Connect the \(appleDeviceName) to this Mac with a USB cable once. Wi-Fi pairing renews on its own, without a prompt on the device."))
            Step(number: 2, text: L("Without a cable, pair again over Wi-Fi from Settings › Developer › Paired Macs on the \(appleDeviceName) (iOS 27 or later)."))
            if let pairWirelessly {
                Button(L("Pair Over Wi-Fi…"), action: pairWirelessly)
                    .glassButton(prominent: true)
                    .controlSize(.large)
            }
        case .ready:
            EmptyView()
        }
    }

    private var appleDeviceName: String { device.isPad ? "iPad" : "iPhone" }

    private func actionButton(_ title: String, progress: String,
                              _ action: @escaping (String) async throws -> Void) -> some View {
        Button(title) { model.perform(progress, action) }
            .glassButton(prominent: true)
            .controlSize(.large)
            .disabled(model.actionInProgress != nil)
    }
}

private struct Step: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.callout.monospacedDigit().weight(.semibold))
                .frame(width: 24, height: 24)
                .glassSurface(in: Circle(), tint: .accentColor.opacity(0.35))
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
