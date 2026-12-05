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
        if credentialStatus?.hasPIN == true { return UnlockCredential.Status.saved.rawValue }
        if device.isSimulator && credentialStatus == .missing { return "默认按无密码解锁" }
        return credentialStatus?.rawValue ?? "密码状态未知"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("设备解锁", systemImage: "lock.open")
                switch screen.observedLockState(for: device.id) {
                case .locked: Text("已锁定").foregroundStyle(.secondary)
                case .unlocked: Text("已解锁").foregroundStyle(.secondary)
                case .unknown: Text("锁屏状态未知").foregroundStyle(.secondary)
                }
                Spacer()
                Button("解锁") {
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
                Button(credentialStatus?.hasPIN == true ? "更改密码…" : "设置密码…", action: openPasscodeSheet)
                if let credentialStatus, credentialStatus != .missing {
                    Button("移除", role: .destructive) {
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
