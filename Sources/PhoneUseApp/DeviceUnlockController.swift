import CryptoKit
import Darwin
import Foundation
import PhoneUseKit
import Security

/// Local login Keychain, with a separate item for each discovery identity. The comment on the
/// same item reserves an attempt across app restarts and clients if delivery is interrupted.
struct UnlockCredential {
    let deviceID: String
    private static let noPasscode = "no device passcode"
    private static let pending = "pending device verification"
    private let reservation = pending + ":" + UUID().uuidString

    private static func isPending(_ comment: String?) -> Bool {
        comment == pending || comment?.hasPrefix(pending + ":") == true
    }

    private static let serviceQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "cn.andysheng.phoneuse.device-unlock",
        kSecAttrSynchronizable as String: false,
    ]

    private var query: [String: Any] {
        var query = Self.serviceQuery
        query[kSecAttrAccount as String] = deviceID
        return query
    }

    private static func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess:
            return
        case errSecAuthFailed:
            // The login keychain only trusts the code signature that saved the item. A rebuilt
            // ad-hoc development app has a new one; it can neither read the item nor delete it.
            throw DeviceHubError.serviceFailed(L("The keychain refused PhoneUse access to the device passcode (\(String(status))). Access may have been denied in the prompt, or PhoneUse is signed differently than when the passcode was saved, for example after rebuilding a development version. Delete the “PhoneUse Device Unlock” item in Keychain Access, then save the passcode again."))
        case errSecUserCanceled:
            throw DeviceHubError.serviceFailed(L("Access to the device passcode in the keychain was canceled."))
        default:
            throw DeviceHubError.serviceFailed(L("Cannot access this Mac's keychain (\(String(status)))."))
        }
    }

    enum Setting {
        case pin(String), noPasscode, remove
    }

    func apply(_ setting: Setting) throws {
        switch setting {
        case .pin(let pin): try save(pin)
        case .noPasscode: try write(data: Data(), comment: Self.noPasscode)
        case .remove: try remove()
        }
    }

    func save(_ pin: String) throws {
        guard DeviceSession.validUnlockPIN(pin) else { throw DeviceHubError.serviceFailed(L("Enter a 4- or 6-digit passcode.")) }
        try write(data: Data(pin.utf8), comment: "")
    }

    private func write(data: Data, comment: String) throws {
        let values: [String: Any] = [kSecValueData as String: data, kSecAttrComment as String: comment]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = query.merging(values) { _, new in new }
            item[kSecAttrLabel as String] = L("PhoneUse Device Unlock")
            try Self.check(SecItemAdd(item as CFDictionary, nil))
        } else { try Self.check(status) }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }

    enum Status {
        case missing, noPasscode, saved, pending

        var hasPIN: Bool { self == .saved || self == .pending }

        var title: String {
            switch self {
            case .missing: L("No passcode saved")
            case .noPasscode: L("Set to no passcode")
            case .saved: L("Passcode saved")
            case .pending: L("Last unlock not confirmed")
            }
        }
    }

    /// List metadata only; displaying badges never requests the PIN data.
    static func savedStatuses() throws -> [String: Status] {
        var lookup = serviceQuery
        lookup[kSecReturnAttributes as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        try check(status)
        var statuses = [String: Status]()
        for attributes in result as? [[String: Any]] ?? [] {
            if let account = attributes[kSecAttrAccount as String] as? String {
                let comment = attributes[kSecAttrComment as String] as? String
                if isPending(comment) { statuses[account] = .pending }
                else { statuses[account] = comment == noPasscode ? .noPasscode : .saved }
            }
        }
        return statuses
    }

    private func savedItem(includePIN: Bool = true) throws -> [String: Any]? {
        var lookup = query
        lookup[kSecReturnAttributes as String] = true
        if includePIN { lookup[kSecReturnData as String] = true }
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        guard let item = value as? [String: Any] else { throw DeviceHubError.serviceFailed(L("Save the device passcode again.")) }
        return item
    }

    private func decodedPIN(_ item: [String: Any]) throws -> String {
        guard let data = item[kSecValueData as String] as? Data, let pin = String(data: data, encoding: .utf8),
              DeviceSession.validUnlockPIN(pin) else { throw DeviceHubError.serviceFailed(L("Save the device passcode again.")) }
        return pin
    }

    func savedPIN() throws -> String? {
        guard let item = try savedItem(), item[kSecAttrComment as String] as? String != Self.noPasscode else { return nil }
        return try decodedPIN(item)
    }

    func reserve(manualRetry: Bool = false) throws -> String? {
        guard let item = try savedItem(), item[kSecAttrComment as String] as? String != Self.noPasscode else { return nil }
        let comment = item[kSecAttrComment as String] as? String ?? ""
        guard manualRetry || !Self.isPending(comment) else {
            throw DeviceHubError.serviceFailed(L("The last unlock was not confirmed. Click Unlock in PhoneUse's device settings."))
        }
        let pin = try decodedPIN(item)
        // Including the previous comment in the match makes claiming the item atomic even
        // if two signed copies of PhoneUse are running in different processes.
        var available = query
        available[kSecAttrComment as String] = comment
        try Self.check(SecItemUpdate(available as CFDictionary, [kSecAttrComment: reservation] as CFDictionary))
        return pin
    }

    func releaseReservation() throws {
        try clear(comment: reservation)
    }

    func clearPreviousAttempt() throws {
        if let comment = try savedItem(includePIN: false)?[kSecAttrComment as String] as? String, Self.isPending(comment) {
            try clear(comment: comment)
        }
    }

    private func clear(comment: String) throws {
        var match = query
        match[kSecAttrComment as String] = comment
        let status = SecItemUpdate(match as CFDictionary, [kSecAttrComment: ""] as CFDictionary)
        if status != errSecItemNotFound { try Self.check(status) }
    }
}

actor DeviceUnlockController {
    typealias UnlockSession = (String, @Sendable (String) async throws -> String?) async throws -> DeviceUnlockResult
    static let shared = DeviceUnlockController()
    private let unlockSession: UnlockSession
    private var active = Set<String>()
    private var reserved = [String: UnlockCredential]()

    init(unlockSession: @escaping UnlockSession = { id, takePIN in
        let session = try await DeviceHub.shared.session(for: id)
        return try await session.unlock(takePIN: takePIN)
    }) {
        self.unlockSession = unlockSession
    }

    func statuses(for devices: [DeviceSummary]) async throws -> [String: UnlockCredential.Status] {
        let saved = try UnlockCredential.savedStatuses()
        var result = [String: UnlockCredential.Status]()
        for device in devices {
            try Task.checkCancellation()
            if !device.isAndroid {
                result[device.id] = saved[device.id] ?? .missing
            } else if !saved.keys.contains(where: { $0.hasPrefix(device.id + ":user:") }) {
                result[device.id] = .missing
            } else if !device.isReady {
                // The device has a saved PIN. Its current user can be verified again when connected.
                if saved.contains(where: { $0.key.hasPrefix(device.id + ":user:") && $0.value.hasPIN }) {
                    result[device.id] = .saved
                }
            } else if let account = try? await device.unlockCredentialID() {
                result[device.id] = saved[account] ?? .missing
            }
        }
        return result
    }

    func configure(_ device: DeviceSummary, setting: UnlockCredential.Setting) async throws {
        guard active.insert(device.id).inserted else { throw DeviceHubError.serviceFailed(L("The device is being unlocked.")) }
        defer { active.remove(device.id) }
        let item = try await UnlockCredential(deviceID: device.unlockCredentialID())
        try item.apply(setting)
    }

    private func reserve(_ credentialID: String, device: String, manualRetry: Bool) throws -> String? {
        let credential = UnlockCredential(deviceID: credentialID)
        let pin = try credential.reserve(manualRetry: manualRetry)
        if pin != nil { reserved[device] = credential }
        return pin
    }

    func unlock(_ device: DeviceSummary, manualRetry: Bool = false) async throws -> DeviceUnlockResult {
        let id = device.id
        guard active.insert(id).inserted else { throw DeviceHubError.serviceFailed(L("The device is being unlocked.")) }
        defer {
            active.remove(id)
            reserved.removeValue(forKey: id)
        }
        // A GUI retry may reclaim a persistent pending record, but only after the
        // process handling the previous attempt has finished or exited.
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("phoneuse-unlock-" + digest).path
        let fd = open(path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK { throw DeviceHubError.serviceFailed(L("The device is being unlocked.")) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        try Task.checkCancellation()
        let result: DeviceUnlockResult
        do { result = try await unlockSession(id) { try await self.reserve($0, device: id, manualRetry: manualRetry) } }
        catch {
            // The adapters report uncertain delivery as .unconfirmed. A thrown
            // preparation error (such as a screenshot timeout) precedes PIN input.
            try reserved[id]?.releaseReservation()
            throw error
        }
        if let attempt = reserved[id] {
            if result != .unconfirmed { try attempt.releaseReservation() }
        } else if manualRetry && (result == .alreadyUnlocked || result == .unlocked) {
            // A previous attempt may already have unlocked the device; no PIN was requested.
            if device.isAndroid {
                let prefix = id + ":user:"
                let pending = try? UnlockCredential.savedStatuses().contains { $0.key.hasPrefix(prefix) && $0.value == .pending }
                guard pending == true else { return result }
            }
            if let account = try? await device.unlockCredentialID() {
                try UnlockCredential(deviceID: account).clearPreviousAttempt()
            }
        }
        return result
    }
}
