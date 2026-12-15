import Foundation
import Network
import Security

/// A TLS pre-shared key and the identity a client presents for it.
public struct RemotePreSharedKey: Sendable, Equatable {
    public let identity: String
    public let key: Data

    public init(identity: String, key: Data) {
        self.identity = identity
        self.key = key
    }
}

/// TCP + TLS 1.2 with pre-shared keys. A paired client and the Mac each hold the same random
/// 256-bit key, so neither side needs a certificate; `RemotePairing` establishes it.
public enum RemoteTransport {
    /// Bonjour service type the Mac advertises and the iPhone browses.
    public static let serviceType = "_phoneuse._tcp"
    /// TXT record key holding the Mac's stable host identifier.
    public static let hostTXTKey = "host"
    /// TXT record key holding the Mac's model, for its icon. Absent from older Macs.
    public static let modelTXTKey = "model"
    public static let keyLength = 32

    /// Parameters for one side. A listener gets every key it accepts; a client gets its own.
    public static func parameters(keys: [RemotePreSharedKey]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        for psk in keys {
            let key = psk.key.withUnsafeBytes { DispatchData(bytes: $0) }
            let identity = Data(psk.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(options, key as __DispatchData, identity as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return NWParameters(tls: tls, tcp: tcp)
    }

    public static func randomKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: keyLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return Data(bytes)
    }
}
