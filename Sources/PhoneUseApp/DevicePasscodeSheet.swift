import PhoneUseKit
import SwiftUI

struct DevicePasscodeSheet: View {
    let device: DeviceSummary
    let status: UnlockCredential.Status?
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var usesPIN: Bool
    @State private var pin = ""
    @State private var saving = false
    @State private var error: String?

    private var hasPasscode: Bool { status?.hasPIN == true }

    init(device: DeviceSummary, status: UnlockCredential.Status?, didSave: @escaping () -> Void) {
        self.device = device
        self.status = status
        self.didSave = didSave
        _usesPIN = State(initialValue: status?.hasPIN == true || (status != .noPasscode && !device.isSimulator))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(hasPasscode ? L("Change Unlock Passcode") : L("Set Unlock Passcode")).font(.headline)
                Text(device.name).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Picker(L("Device passcode"), selection: $usesPIN) {
                    Text(L("No passcode")).tag(false)
                    Text(L("Numeric passcode")).tag(true)
                }
                .pickerStyle(.segmented)
                if usesPIN {
                    SecureField(L("Unlock passcode"), text: $pin, prompt: Text(verbatim: hasPasscode ? "******" : L("4 or 6 digits")))
                        .textFieldStyle(.roundedBorder)
                        .focused($isFocused)
                        .onSubmit(save)
                    Text(hasPasscode ? L("Enter a new 4- or 6-digit passcode to replace the one in this Mac's keychain.") : L("The passcode is saved in this Mac's keychain."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(L("PhoneUse tries to unlock directly. This setting is saved only on this Mac."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
            }

            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(usesPIN && !DeviceSession.validUnlockPIN(pin))
            }
        }
        .padding(24)
        .frame(width: 360)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
        .onAppear { isFocused = usesPIN }
        .onChange(of: usesPIN) { _, enabled in
            if !enabled { pin = "" }
            isFocused = enabled
        }
    }

    private func save() {
        guard !saving, !usesPIN || DeviceSession.validUnlockPIN(pin) else { return }
        saving = true
        error = nil
        Task { @MainActor in
            do {
                try await DeviceUnlockController.shared.configure(device, setting: usesPIN ? .pin(pin) : .noPasscode)
                didSave()
                dismiss()
            } catch {
                self.error = String(describing: error)
                saving = false
            }
        }
    }
}
