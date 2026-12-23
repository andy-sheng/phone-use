import PhoneUseKit
import SwiftUI

struct WirelessPairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: DeviceListModel
    @State private var status: WirelessPairingStatus?
    @State private var errorMessage: String?
    @State private var retryGeneration = 0
    @State private var choosingDevice = false
    @State private var client: DaemonClient?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(L("Pair Nearby Device"), systemImage: "wifi")
                .font(.title2.weight(.semibold))
            Text(L("Connect the iPhone or iPad to the same Wi-Fi network as this Mac. Pairing for the first time over Wi-Fi requires iOS or iPadOS 27 or later."))
                .font(.callout).foregroundStyle(.secondary)

            if status?.state == .paired {
                Label(L("Paired with \(status?.deviceName ?? L("the device"))"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(L("The device is in the list. Select it to connect."))
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                instructions
                if let pin = status?.pin {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Enter this code on the device"))
                        Text(pin)
                            .font(.system(size: 36, weight: .semibold, design: .monospaced))
                            .tracking(8)
                            .textSelection(.enabled)
                            .privacySensitive()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
                nearbyDevices
            }

            if let message = errorMessage ?? status?.error ?? status?.discoveryError {
                Text(message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if status?.isActive == true {
                    ProgressView().controlSize(.small)
                    Text(status?.state == .pairing ? L("Pairing. Confirm on the device…") : L("Looking for nearby devices…"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if errorMessage != nil || status?.state == .failed {
                    Button(L("Retry")) { retryGeneration += 1 }
                }
                Button(status?.state == .paired ? L("Done") : L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 540)
        .task(id: retryGeneration) { await run() }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("1. On the device, open Settings › Privacy & Security and turn on Developer Mode, then restart and confirm when asked."))
            Text(L("2. Open Settings › Developer › Paired Macs and choose the computer below."))
            if let name = status?.hostName {
                Text(name).font(.callout.weight(.semibold)).textSelection(.enabled)
            }
            Text(L("3. Enter the code shown in this window on the device. If the device appears in the list below, you can also click Pair."))
            Text(L("On earlier systems, or if Developer Mode is missing, connect with USB first, trust this Mac and finish setup, then reconnect over Wi-Fi."))
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var nearbyDevices: some View {
        if let status, !status.devices.isEmpty {
            Text(L("Nearby devices ready to pair")).font(.headline)
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(status.devices) { device in
                        HStack {
                            Label(device.name, systemImage: "iphone")
                                .lineLimit(1)
                            Spacer()
                            Button(L("Pair")) { pair(device) }
                                .disabled(status.state != .waiting || choosingDevice)
                        }
                    }
                }
            }
            .frame(maxHeight: 150)
        }
    }

    @MainActor
    private func run() async {
        status = nil
        errorMessage = nil
        var sessionID: String?
        var daemon: DaemonClient?
        do {
            let connected = try await DeviceHub.shared.daemon()
            daemon = connected
            client = connected
            let initial = try await connected.startWirelessPairing()
            sessionID = initial.sessionID
            status = initial
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
                let update = try await connected.wirelessPairingStatus(initial.sessionID)
                status = update
                if update.state == .paired {
                    // Refresh before selecting: the subscription notification may still be queued.
                    await model.selectPairedDevice(update.pairedUDID)
                }
                if !update.isActive { break }
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { errorMessage = "\(error)" }
        }
        // Uses the same connection and session ID, so dismissal or a retry can
        // never cancel another client's newer pairing window.
        if let daemon, let sessionID { try? await daemon.stopWirelessPairing(sessionID) }
        client = nil
    }

    private func pair(_ device: NearbyDevice) {
        guard let client, let status, !choosingDevice else { return }
        choosingDevice = true
        Task { @MainActor in
            defer { choosingDevice = false }
            do {
                try await client.pairNearbyDevice(device.id, sessionID: status.sessionID)
                errorMessage = nil
            } catch {
                errorMessage = "\(error)"
            }
        }
    }
}
