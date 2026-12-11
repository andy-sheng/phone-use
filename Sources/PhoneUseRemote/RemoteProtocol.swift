import CryptoKit
import Foundation

/// Bumped when either side can no longer understand the other.
public let remoteProtocolVersion = 1

/// A device as the Mac lists it to a remote client.
public struct RemoteDevice: Codable, Equatable, Hashable, Identifiable, Sendable {
    public enum Platform: String, Codable, Sendable { case ios, android }

    public let id: String
    public let name: String
    public let platform: Platform
    /// `usb`, `network`, `emulator`, `simulator` or `snapshot`.
    public let connection: String
    /// Matches the daemon's device states; `ready` can be opened.
    public let state: String
    public let productType: String?
    public let osVersion: String?
    public let error: String?

    public init(id: String, name: String, platform: Platform, connection: String, state: String,
                productType: String?, osVersion: String?, error: String?) {
        self.id = id
        self.name = name
        self.platform = platform
        self.connection = connection
        self.state = state
        self.productType = productType
        self.osVersion = osVersion
        self.error = error
    }

    public var isReady: Bool { state == "ready" }
}

/// What the client may do with an opened device.
public struct RemoteDeviceCapabilities: Codable, Equatable, Sendable {
    /// Hardware button names the device accepts, as `HardwareButton` raw values.
    public let buttons: [String]
    public let canRotate: Bool
    /// Whether the device accepts typed text and editing keys.
    public let keyboard: Bool
    /// Shown instead of enabling the keyboard, for example a minimum OS version.
    public let keyboardUnavailableReason: String?

    public init(buttons: [String], canRotate: Bool, keyboard: Bool, keyboardUnavailableReason: String?) {
        self.buttons = buttons
        self.canRotate = canRotate
        self.keyboard = keyboard
        self.keyboardUnavailableReason = keyboardUnavailableReason
    }
}

public enum RemoteTouchPhase: String, Codable, Sendable { case began, moved, ended }
public enum RemoteRotation: String, Codable, Sendable { case left, right }
/// Editing keys the client keyboard can send besides text.
public enum RemoteEditingKey: String, Codable, Sendable { case enter, backspace, tab, escape, left, right, up, down }

/// Messages from the iPhone to the Mac.
public enum ClientMessage: Equatable, Sendable {
    /// Proves the paired key: HMAC-SHA256(key, nonce ‖ clientID).
    case hello(clientID: String, proof: Data, clientName: String)
    /// First contact over the pairing code's TLS key. `publicKey` is an ephemeral X25519 key;
    /// `proof` is HMAC-SHA256(pairing key, nonce ‖ clientID).
    case pair(clientID: String, clientName: String, publicKey: Data, proof: Data)
    case subscribeDevices
    case open(deviceID: String)
    case close
    /// Normalized to the upright video frame, top-left origin.
    case touch(RemoteTouchPhase, x: Double, y: Double)
    case press(button: String)
    case text(String)
    case key(RemoteEditingKey)
    case rotate(RemoteRotation)
    case screenshot
    case keyframe
}

/// Messages from the Mac to the iPhone.
public enum ServerMessage: Equatable, Sendable {
    case challenge(nonce: Data, hostID: String, hostName: String, protocolVersion: Int)
    /// `port` and `addresses` are where the Mac listens now, so the client can update what it
    /// saved at pairing, for example after the port was changed. Older Macs send neither.
    case welcome(hostName: String, port: UInt16? = nil, addresses: [String] = [])
    /// The Mac's ephemeral X25519 key; both sides derive the long-term client key from it.
    /// `port` and `addresses` let the client reconnect without Bonjour, for example over Tailscale.
    case paired(hostID: String, hostName: String, publicKey: Data, port: UInt16, addresses: [String])
    case devices([RemoteDevice])
    case opened(deviceID: String, width: Int, height: Int, capabilities: RemoteDeviceCapabilities)
    case closed(deviceID: String, reason: String?)
    /// A short message for the user, such as a failed input.
    case notice(String)
    /// The request was refused; the connection closes when `fatal`.
    case error(String, fatal: Bool)
}

// MARK: Coding

private struct Envelope: Codable {
    var type: String
    var clientID: String?
    var clientName: String?
    var publicKey: Data?
    var port: UInt16?
    var addresses: [String]?
    var proof: Data?
    var deviceID: String?
    var phase: RemoteTouchPhase?
    var x: Double?
    var y: Double?
    var button: String?
    var text: String?
    var key: RemoteEditingKey?
    var rotation: RemoteRotation?
    var nonce: Data?
    var hostID: String?
    var hostName: String?
    var protocolVersion: Int?
    var devices: [RemoteDevice]?
    var width: Int?
    var height: Int?
    var capabilities: RemoteDeviceCapabilities?
    var reason: String?
    var message: String?
    var fatal: Bool?

    init(_ type: String) { self.type = type }
}

private func required<Value>(_ value: Value?, _ name: String, in type: String) throws -> Value {
    guard let value else { throw RemoteError.protocolViolation("\(type) 缺少 \(name)") }
    return value
}

extension ClientMessage: Codable {
    public init(from decoder: Decoder) throws {
        let e = try Envelope(from: decoder)
        let t = e.type
        switch t {
        case "hello":
            self = try .hello(clientID: required(e.clientID, "clientID", in: t), proof: required(e.proof, "proof", in: t),
                              clientName: e.clientName ?? "")
        case "pair":
            self = try .pair(clientID: required(e.clientID, "clientID", in: t), clientName: required(e.clientName, "clientName", in: t),
                             publicKey: required(e.publicKey, "publicKey", in: t), proof: required(e.proof, "proof", in: t))
        case "subscribeDevices": self = .subscribeDevices
        case "open": self = try .open(deviceID: required(e.deviceID, "deviceID", in: t))
        case "close": self = .close
        case "touch":
            let x = try required(e.x, "x", in: t), y = try required(e.y, "y", in: t)
            guard x.isFinite, y.isFinite else { throw RemoteError.protocolViolation("坐标无效") }
            self = try .touch(required(e.phase, "phase", in: t), x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        case "press": self = try .press(button: required(e.button, "button", in: t))
        case "text":
            let text = try required(e.text, "text", in: t)
            guard text.count <= 1000 else { throw RemoteError.protocolViolation("文字过长") }
            self = .text(text)
        case "key": self = try .key(required(e.key, "key", in: t))
        case "rotate": self = try .rotate(required(e.rotation, "rotation", in: t))
        case "screenshot": self = .screenshot
        case "keyframe": self = .keyframe
        default: throw RemoteError.protocolViolation("未知请求 \(t)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var e: Envelope
        switch self {
        case let .hello(clientID, proof, clientName):
            e = Envelope("hello"); e.clientID = clientID; e.proof = proof; e.clientName = clientName
        case let .pair(clientID, clientName, publicKey, proof):
            e = Envelope("pair"); e.clientID = clientID; e.clientName = clientName; e.publicKey = publicKey; e.proof = proof
        case .subscribeDevices: e = Envelope("subscribeDevices")
        case .open(let deviceID): e = Envelope("open"); e.deviceID = deviceID
        case .close: e = Envelope("close")
        case let .touch(phase, x, y): e = Envelope("touch"); e.phase = phase; e.x = x; e.y = y
        case .press(let button): e = Envelope("press"); e.button = button
        case .text(let text): e = Envelope("text"); e.text = text
        case .key(let key): e = Envelope("key"); e.key = key
        case .rotate(let rotation): e = Envelope("rotate"); e.rotation = rotation
        case .screenshot: e = Envelope("screenshot")
        case .keyframe: e = Envelope("keyframe")
        }
        try e.encode(to: encoder)
    }
}

extension ServerMessage: Codable {
    public init(from decoder: Decoder) throws {
        let e = try Envelope(from: decoder)
        let t = e.type
        switch t {
        case "challenge":
            self = try .challenge(nonce: required(e.nonce, "nonce", in: t), hostID: required(e.hostID, "hostID", in: t),
                                  hostName: required(e.hostName, "hostName", in: t),
                                  protocolVersion: required(e.protocolVersion, "protocolVersion", in: t))
        case "welcome": self = try .welcome(hostName: required(e.hostName, "hostName", in: t), port: e.port, addresses: e.addresses ?? [])
        case "paired":
            self = try .paired(hostID: required(e.hostID, "hostID", in: t), hostName: required(e.hostName, "hostName", in: t),
                               publicKey: required(e.publicKey, "publicKey", in: t), port: required(e.port, "port", in: t),
                               addresses: e.addresses ?? [])
        case "devices": self = try .devices(required(e.devices, "devices", in: t))
        case "opened":
            self = try .opened(deviceID: required(e.deviceID, "deviceID", in: t), width: required(e.width, "width", in: t),
                               height: required(e.height, "height", in: t),
                               capabilities: required(e.capabilities, "capabilities", in: t))
        case "closed": self = try .closed(deviceID: required(e.deviceID, "deviceID", in: t), reason: e.reason)
        case "notice": self = try .notice(required(e.message, "message", in: t))
        case "error": self = try .error(required(e.message, "message", in: t), fatal: e.fatal ?? false)
        default: throw RemoteError.protocolViolation("未知消息 \(t)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var e: Envelope
        switch self {
        case let .challenge(nonce, hostID, hostName, version):
            e = Envelope("challenge"); e.nonce = nonce; e.hostID = hostID; e.hostName = hostName; e.protocolVersion = version
        case let .welcome(hostName, port, addresses):
            e = Envelope("welcome"); e.hostName = hostName; e.port = port; e.addresses = addresses
        case let .paired(hostID, hostName, publicKey, port, addresses):
            e = Envelope("paired"); e.hostID = hostID; e.hostName = hostName; e.publicKey = publicKey; e.port = port
            e.addresses = addresses
        case .devices(let devices): e = Envelope("devices"); e.devices = devices
        case let .opened(deviceID, width, height, capabilities):
            e = Envelope("opened"); e.deviceID = deviceID; e.width = width; e.height = height; e.capabilities = capabilities
        case let .closed(deviceID, reason): e = Envelope("closed"); e.deviceID = deviceID; e.reason = reason
        case .notice(let message): e = Envelope("notice"); e.message = message
        case let .error(message, fatal): e = Envelope("error"); e.message = message; e.fatal = fatal
        }
        try e.encode(to: encoder)
    }
}

// MARK: Authentication

public enum RemoteProof {
    public static func make(key: Data, nonce: Data, clientID: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: nonce + Data(clientID.utf8), using: SymmetricKey(data: key)))
    }

    public static func verify(_ proof: Data, key: Data, nonce: Data, clientID: String) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: nonce + Data(clientID.utf8), using: SymmetricKey(data: key))
    }
}

// MARK: Binary payloads

/// One H.264 access unit. Parameter sets accompany every key frame, so a client can start at any
/// key frame. NAL units are length-prefixed (4 bytes, AVCC), ready for a CMSampleBuffer.
public struct RemoteVideoPacket: Equatable, Sendable {
    public static let kind: UInt8 = 1

    public let key: Bool
    public let width: Int
    public let height: Int
    /// Microseconds on the Mac's monotonic clock.
    public let timestamp: UInt64
    public let parameterSets: [Data]
    public let nalUnits: Data

    public init(key: Bool, width: Int, height: Int, timestamp: UInt64, parameterSets: [Data], nalUnits: Data) {
        self.key = key
        self.width = width
        self.height = height
        self.timestamp = timestamp
        self.parameterSets = parameterSets
        self.nalUnits = nalUnits
    }

    public func encoded() -> Data {
        var data = Data([Self.kind, (key ? 1 : 0) | (parameterSets.isEmpty ? 0 : 2)])
        RemoteMessageConnection.append(UInt32(width), to: &data)
        RemoteMessageConnection.append(UInt32(height), to: &data)
        RemoteMessageConnection.append(UInt32(timestamp >> 32), to: &data)
        RemoteMessageConnection.append(UInt32(timestamp & 0xFFFF_FFFF), to: &data)
        if !parameterSets.isEmpty {
            data.append(UInt8(parameterSets.count))
            for set in parameterSets {
                data.append(contentsOf: [UInt8(set.count >> 8), UInt8(set.count & 0xFF)])
                data.append(set)
            }
        }
        data.append(nalUnits)
        return data
    }

    public static func decode(_ data: Data) throws -> RemoteVideoPacket {
        var reader = ByteReader(data)
        guard try reader.byte() == kind else { throw RemoteError.protocolViolation("不是视频帧") }
        let flags = try reader.byte()
        let width = Int(try reader.uint32()), height = Int(try reader.uint32())
        let timestamp = UInt64(try reader.uint32()) << 32 | UInt64(try reader.uint32())
        var sets: [Data] = []
        if flags & 2 != 0 {
            let count = Int(try reader.byte())
            guard count > 0 else { throw RemoteError.protocolViolation("参数集为空") }
            for _ in 0..<count {
                let length = Int(try reader.byte()) << 8 | Int(try reader.byte())
                sets.append(Data(try reader.bytes(length)))
            }
        }
        guard (1...16384).contains(width), (1...16384).contains(height) else { throw RemoteError.protocolViolation("画面尺寸无效") }
        let nal = Data(reader.rest())
        guard !nal.isEmpty else { throw RemoteError.protocolViolation("视频帧为空") }
        return RemoteVideoPacket(key: flags & 1 != 0, width: width, height: height, timestamp: timestamp,
                                 parameterSets: sets, nalUnits: nal)
    }
}

/// A PNG screenshot of the upright screen.
public struct RemoteScreenshot: Equatable, Sendable {
    public static let kind: UInt8 = 2
    public let png: Data

    public init(png: Data) { self.png = png }

    public func encoded() -> Data { Data([Self.kind]) + png }

    public static func decode(_ data: Data) throws -> RemoteScreenshot {
        guard data.first == kind, data.count > 1 else { throw RemoteError.protocolViolation("不是截图") }
        return RemoteScreenshot(png: Data(data.dropFirst()))
    }
}

struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }

    mutating func byte() throws -> UInt8 {
        guard offset < data.endIndex else { throw RemoteError.protocolViolation("数据不完整") }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func uint32() throws -> UInt32 {
        try (0..<4).reduce(0) { value, _ in (value << 8) | UInt32(try byte()) }
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - offset >= count else { throw RemoteError.protocolViolation("数据不完整") }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    func rest() -> Data { data[offset...] }
}
