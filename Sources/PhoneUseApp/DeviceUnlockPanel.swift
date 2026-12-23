import PhoneUseKit
import PhoneUseUI
import SwiftUI

struct DeviceUnlockPanel: View {
    let device: DeviceSummary
    @ObservedObject var screen: ScreenModel
    let credentialStatus: UnlockCredential.Status?
    let editPasscode: () -> Void
    let refreshCredentials: () -> Void
    @State private var message = ""
    @State private var busy = false

    private var canEdit: Bool { !device.isAndroid || device.isReady }

    private var statusLabel: String {
        if credentialStatus?.hasPIN == true { return UnlockCredential.Status.saved.title }
        if device.isSimulator && credentialStatus == .missing { return L("Unlocks without a passcode by default") }
        return credentialStatus?.title ?? L("Passcode status unknown")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(L("Device unlock"), systemImage: "lock.open")
                switch screen.observedLockState(for: device.id) {
                case .locked: Text(L("Locked")).foregroundStyle(.secondary)
                case .unlocked: Text(L("Unlocked")).foregroundStyle(.secondary)
                case .unknown: Text(L("Lock state unknown")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Unlock")) {
                    run {
                        let result = try await DeviceUnlockController.shared.unlock(device, manualRetry: true)
                        result.present(configure: openPasscodeSheet) { message = $0 }
                    }
                }.disabled(!device.isReady)
            }
            HStack(alignment: .firstTextBaseline) {
                Text(statusLabel)
                    .foregroundStyle(.secondary)
                    .help(statusLabel)
                Spacer()
                Button(credentialStatus?.hasPIN == true ? L("Change Passcode…") : L("Set Passcode…"), action: openPasscodeSheet)
                if let credentialStatus, credentialStatus != .missing {
                    Button(L("Remove"), role: .destructive) {
                        run {
                            try await DeviceUnlockController.shared.configure(device, setting: .remove)
                        }
                    }
                }
            }
            .disabled(!canEdit)
            if !message.isEmpty {
                Text(message).font(.caption)
            }
        }
        .padding()
        .disabled(busy)
        .onAppear(perform: refreshCredentials)
    }

    private func openPasscodeSheet() {
        message = ""
        editPasscode()
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        Task {
            defer { busy = false }
            do { try await action() }
            catch { message = String(describing: error) }
            refreshCredentials()
        }
    }
}
