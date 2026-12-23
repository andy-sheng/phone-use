import CryptoKit
import Foundation

/// Pairing with a four-digit code the Mac shows while its pairing window is open.
///
/// The code only gates a short, single-use window: the TLS key derived from it is weak, so the
/// long-term client key comes from an X25519 exchange inside that TLS session. Someone who records
/// the pairing traffic and later guesses the code still cannot derive the client key; guessing it
/// online is limited by the window's attempt count.
public enum RemotePairing {
    /// TLS identity a client presents while pairing with a Mac it found over Bonjour.
    public static let identity = "pair"
    /// TLS identity a client presents while pairing with a Mac it reached by an entered address,
    /// before it knows the Mac's ID.
    public static let directIdentity = "pair-direct"
    public static let codeLength = 4
    /// Bonjour TXT key set to `1` while the Mac accepts a pairing.
    public static let txtKey = "pair"

    public static func generateCode() -> String {
        String(format: "%04d", Int.random(in: 0..<10_000))
    }

    public static func isValidCode(_ code: String) -> Bool {
        code.count == codeLength && code.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// The TLS key both sides derive from the code: bound to one Mac when the client found it over
    /// Bonjour, or `nil` for a Mac reached by an entered address, which the client chose itself.
    public static func key(code: String, hostID: String?) -> Data {
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                                         salt: Data((hostID ?? "").utf8),
                                         info: Data((hostID == nil ? "phoneuse-pairing-direct-v1" : "phoneuse-pairing-v1").utf8),
                                         outputByteCount: RemoteTransport.keyLength)
        return key.withUnsafeBytes { Data($0) }
    }

    /// The long-term client key from the pairing session's key exchange.
    public static func clientKey(privateKey: Curve25519.KeyAgreement.PrivateKey, peerPublicKey: Data,
                                 nonce: Data, clientID: String) throws -> Data {
        let peer: Curve25519.KeyAgreement.PublicKey
        do { peer = try .init(rawRepresentation: peerPublicKey) }
        catch { throw RemoteError.protocolViolation(L("invalid pairing public key")) }
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        let key = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: nonce,
                                                 sharedInfo: Data("phoneuse-client-key-v1:\(clientID)".utf8),
                                                 outputByteCount: RemoteTransport.keyLength)
        return key.withUnsafeBytes { Data($0) }
    }

    static func isIdentifier(_ value: String) -> Bool {
        (1...64).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// IPv4, IPv6 (optionally with a zone) or a DNS name.
    static func isAddress(_ value: String) -> Bool {
        (1...255).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".:-%_".contains($0)) }
    }
}

/// A Mac this client has paired with.
public struct RemoteHost: Codable, Equatable, Identifiable, Sendable {
    public var id: String { hostID }
    public let hostID: String
    public var hostName: String
    /// The Mac's marketing name or model identifier (see `RemoteMacKind`); nil from older Macs.
    public var hostModel: String?
    public var port: UInt16
    /// Addresses to try besides Bonjour, such as LAN and Tailscale addresses.
    public var addresses: [String]
    /// The address the user typed to pair, tried along with the Mac's own. Without a port it
    /// follows the Mac's current port; with one (a router forwarding another port) it keeps it.
    public var enteredAddress: RemoteAddress?
    public let pairedAt: Date

    public init(hostID: String, hostName: String, hostModel: String? = nil, port: UInt16, addresses: [String],
                enteredAddress: RemoteAddress? = nil, pairedAt: Date = Date()) {
        self.hostID = hostID
        self.hostName = hostName
        self.hostModel = hostModel
        self.port = port
        self.addresses = addresses
        self.enteredAddress = enteredAddress
        self.pairedAt = pairedAt
    }

    /// The Mac's product line, from its model or else its name.
    public var macKind: RemoteMacKind? { RemoteMacKind(model: hostModel, name: hostName) }

    /// This host with the details a Mac sent when a client connected. Values that are missing
    /// or implausible keep what was saved.
    func updated(hostName: String, port: UInt16?, addresses: [String], model: String? = nil) -> RemoteHost {
        var host = self
        if !hostName.isEmpty { host.hostName = String(hostName.prefix(100)) }
        if let model = RemoteMacKind.cleanModel(model) { host.hostModel = model }
        if let port, port > 0 { host.port = port }
        if !addresses.isEmpty, addresses.count <= 16, addresses.allSatisfy(RemotePairing.isAddress) { host.addresses = addresses }
        return host
    }
}

/// A Mac's address as typed: `192.168.1.5:52345`, `mac.tailnet.ts.net:52345`,
/// `[fd7a:115c:a1e0::1]:52345`, or any of them without a port.
public struct RemoteAddress: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16?

    public init(host: String, port: UInt16?) {
        self.host = host
        self.port = port
    }

    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var portText: Substring?
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let rest = text[text.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portText = rest.dropFirst()
            }
            text = String(text[text.index(after: text.startIndex)..<close])
            guard text.contains(":") else { return nil }
        } else if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") {
            portText = text[text.index(after: colon)...]
            text = String(text[..<colon])
        }
        guard RemotePairing.isAddress(text), !text.hasPrefix("."), !text.hasPrefix("-") else { return nil }
        if let portText {
            guard portText.allSatisfy({ $0.isASCII && $0.isNumber }), let port = UInt16(portText), port > 0 else { return nil }
            self.init(host: text, port: port)
        } else {
            self.init(host: text, port: nil)
        }
    }

    /// The address with this port, or the given one when it has none, as someone would type it.
    public func formatted(defaultPort: UInt16? = nil) -> String {
        Self.format(host: host, port: port ?? defaultPort)
    }

    public var description: String { formatted() }

    public static func format(host: String, port: UInt16?) -> String {
        guard let port else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}
