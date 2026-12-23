import PhoneUseKit
import SwiftUI

public extension DeviceUnlockResult {
    var displayMessage: String {
        switch self {
        case .unlocked: L("Unlocked")
        case .alreadyUnlocked: L("The device is already unlocked")
        case .noPasscodeRequired: L("The device needs no passcode right now. Its lock screen state was not confirmed.")
        case .needsUserUnlock: L("Unlock the device yourself. The system passcode keypad could not be confirmed.")
        case .needsPasscode: L("Save this device's numeric passcode first.")
        case .unconfirmed: L("Could not confirm that the device is unlocked. You can try again.")
        }
    }

    @MainActor
    func present(configure: (() -> Void)?, showMessage: (String) -> Void) {
        if self == .needsPasscode, let configure {
            configure()
        } else {
            showMessage(displayMessage)
        }
    }
}

/// The preview's lock button offers unlocking only for a screen known to be locked, and locking
/// otherwise. Physical iPhones before iOS 27.2 cannot report an unlocked screen: devicectl's
/// `passcodeRequired` is true once locked, but false is also what a device without a passcode,
/// or one within its grace period, reports, so it stays unknown and gets the lock button.
enum PreviewLockButton: Equatable {
    case lock, unlock

    init(_ state: DeviceLockStatus.State) {
        self = state == .locked ? .unlock : .lock
    }
}

struct PreviewUnlockControl<Content: View>: View {
    let unlock: () async throws -> DeviceUnlockResult
    let configure: (() -> Void)?
    let showMessage: (String) -> Void
    let content: (Bool, @escaping () -> Void) -> Content

    @State private var isUnlocking = false

    var body: some View {
        content(isUnlocking) { isUnlocking = true }
            .task(id: isUnlocking) {
                guard isUnlocking else { return }
                defer { isUnlocking = false }
                do {
                    let result = try await unlock()
                    try Task.checkCancellation()
                    result.present(configure: configure, showMessage: showMessage)
                } catch {
                    if !Task.isCancelled { showMessage(String(describing: error)) }
                }
            }
    }
}
