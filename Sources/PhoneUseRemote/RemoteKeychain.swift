import Foundation
import Security

/// Keys this device holds for its paired peers, one generic password per account.
public struct RemoteKeychain: Sendable {
    public static let defaultService = "cn.andysheng.phoneuse.remote"
    public let service: String

    public init(service: String = RemoteKeychain.defaultService) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    public func key(for account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Self.failure("读取", status) }
        return result as? Data
    }

    public func setKey(_ key: Data, for account: String) throws {
        var attributes: [String: Any] = [kSecValueData as String: key]
        #if os(iOS)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.failure("保存", status) }
        let added = SecItemAdd(query(account).merging(attributes) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw Self.failure("保存", added) }
    }

    public func removeKey(for account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure("删除", status) }
    }

    private static func failure(_ action: String, _ status: OSStatus) -> RemoteError {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "\(status)"
        return .rejected("无法\(action)钥匙串中的配对密钥：\(message)")
    }
}
