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
    /// A shut down or hibernated simulator the client may start with `ClientMessage.start`.
    /// Older Macs never send it.
    public let canStart: Bool
    /// The AI agent operating the device through the Mac, if any. Older Macs never send it.
    public let occupant: RemoteOccupant?
    /// Whether the device's lock screen is up, while a client is connected; `nil` when the Mac
    /// cannot tell. Older Macs never send it.
    public let locked: Bool?
    /// Whether the device's display is off, so the last picture it sent is out of date; `nil`
    /// when the Mac cannot tell. Older Macs never send it.
    public let screenOff: Bool?

    public init(id: String, name: String, platform: Platform, connection: String, state: String,
                productType: String?, osVersion: String?, error: String?, canStart: Bool = false,
                occupant: RemoteOccupant? = nil, locked: Bool? = nil, screenOff: Bool? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.connection = connection
        self.state = state
        self.productType = productType
        self.osVersion = osVersion
        self.error = error
        self.canStart = canStart
        self.occupant = occupant
        self.locked = locked
        self.screenOff = screenOff
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        platform = try values.decode(Platform.self, forKey: .platform)
        connection = try values.decode(String.self, forKey: .connection)
        state = try values.decode(String.self, forKey: .state)
        productType = try values.decodeIfPresent(String.self, forKey: .productType)
        osVersion = try values.decodeIfPresent(String.self, forKey: .osVersion)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        canStart = try values.decodeIfPresent(Bool.self, forKey: .canStart) ?? false
        occupant = try values.decodeIfPresent(RemoteOccupant.self, forKey: .occupant)
        locked = try values.decodeIfPresent(Bool.self, forKey: .locked)
        screenOff = try values.decodeIfPresent(Bool.self, forKey: .screenOff)
    }

    public var isReady: Bool { state == "ready" }
    /// A simulator, emulator or hibernated simulator rather than hardware.
    public var isVirtual: Bool { ["simulator", "emulator", "snapshot"].contains(connection) }
}

/// An AI agent, such as Claude Code, operating a device on the Mac, as the Mac's own device
/// list shows it. The Mac lists devices again whenever an agent starts or finishes an operation.
public struct RemoteOccupant: Codable, Equatable, Hashable, Sendable {
    /// The agent's colors as 0xRRGGBB, for a solid label in light and dark appearance.
    public struct Brand: Codable, Equatable, Hashable, Sendable {
        /// The agent's logo, such as `claude` or `codex`; clients without that logo show a generic one.
        public let mark: String?
        public let background: UInt32
        public let foreground: UInt32
        public let darkBackground: UInt32
        public let darkForeground: UInt32

        public init(mark: String?, background: UInt32, foreground: UInt32, darkBackground: UInt32, darkForeground: UInt32) {
            self.mark = mark
            self.background = background
            self.foreground = foreground
            self.darkBackground = darkBackground
            self.darkForeground = darkForeground
        }
    }

    /// What the Mac calls the agent, such as "Claude Code".
    public let name: String
    /// Where the agent runs, such as its project folder, to tell two sessions apart.
    public let detail: String?
    /// Times on the Mac's clock.
    public let since: Date
    public let lastActive: Date
    /// When the Mac stops showing the agent unless it acts again; nil while an operation runs.
    public let expires: Date?
    /// Nil shows a neutral label.
    public let brand: Brand?

    public init(name: String, detail: String?, since: Date, lastActive: Date, expires: Date?, brand: Brand?) {
        self.name = name
        self.detail = detail
        self.since = since
        self.lastActive = lastActive
        self.expires = expires
        self.brand = brand
    }

    /// Whether the agent is in the middle of an operation, rather than having used the device recently.
    public var isOperating: Bool { expires == nil }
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
    /// Whether the Mac takes `readClipboard` and `paste` for this device. Older Macs never send it.
    public let clipboard: Bool
    /// Whether the Mac can forward this device's sound with `audio`. Older Macs never send it.
    public let audio: Bool
    /// Whether the Mac takes `wake` to turn this device's display on. Older Macs never send it.
    public let wake: Bool

    public init(buttons: [String], canRotate: Bool, keyboard: Bool, keyboardUnavailableReason: String?,
                clipboard: Bool = false, audio: Bool = false, wake: Bool = false) {
        self.buttons = buttons
        self.canRotate = canRotate
        self.keyboard = keyboard
        self.keyboardUnavailableReason = keyboardUnavailableReason
        self.clipboard = clipboard
        self.audio = audio
        self.wake = wake
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        buttons = try values.decode([String].self, forKey: .buttons)
        canRotate = try values.decode(Bool.self, forKey: .canRotate)
        keyboard = try values.decode(Bool.self, forKey: .keyboard)
        keyboardUnavailableReason = try values.decodeIfPresent(String.self, forKey: .keyboardUnavailableReason)
        clipboard = try values.decodeIfPresent(Bool.self, forKey: .clipboard) ?? false
        audio = try values.decodeIfPresent(Bool.self, forKey: .audio) ?? false
        wake = try values.decodeIfPresent(Bool.self, forKey: .wake) ?? false
    }
}

/// Longest text a client may paste, and the most of a device clipboard the Mac sends back.
public let remoteClipboardLimit = 10_000

/// Most devices one `ClientMessage.show` may name. Their packets carry a one-byte stream, so this
/// is the protocol's ceiling, not a limit the apps present.
public let remoteMaximumShownDevices = Int(UInt8.max)

/// What a Mac offers beyond protocol version 1, listed in `welcome`. Older Macs list nothing.
public enum RemoteFeature {
    /// `show`, `focus` and video packets tagged with their stream.
    public static let multiview = "multiview"
    /// `audio` and audio packets.
    public static let audio = "audio"
    /// `thumbnails`: devices the client shows small get small, cheap video.
    public static let thumbnails = "thumbnails"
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
    /// Boots a device listed with `canStart`. The Mac answers `started` or `startFailed`.
    case start(deviceID: String)
    /// Shows one device, replacing any shown before; its video packets carry no stream.
    case open(deviceID: String)
    /// Shows exactly these devices at once (`RemoteFeature.multiview`), opening new ones and closing
    /// the rest. Each `opened` names the stream its tagged video packets carry. Input goes to the
    /// focused device, the first one until `focus` names another.
    case show(deviceIDs: [String])
    /// The shown device that touches, keys, buttons, screenshots and the clipboard go to.
    case focus(deviceID: String)
    /// Shown devices the client draws small, such as in floating windows (`RemoteFeature.thumbnails`).
    /// Their video is smaller and less frequent, leaving the link to the devices drawn large,
    /// which are encoded as if only they were shown. Replaces the previous list; empty for none.
    case thumbnails(deviceIDs: [String])
    /// Forwards this shown device's sound (`RemoteFeature.audio`); `nil` stops it.
    case audio(deviceID: String?)
    case close
    /// Normalized to the upright video frame, top-left origin.
    case touch(RemoteTouchPhase, x: Double, y: Double)
    case press(button: String)
    /// Turns the focused device's display on without unlocking it, and leaves a display that is
    /// on as it is. Only for devices whose capabilities say `wake`; older Macs refuse it.
    case wake
    case text(String)
    /// Pastes text into the focused field through the device clipboard, which then holds it.
    case paste(String)
    /// Asks for the open device's clipboard text; the Mac answers `clipboard`.
    case readClipboard
    case key(RemoteEditingKey)
    case rotate(RemoteRotation)
    case screenshot
    case keyframe
    /// Latency probe carrying the client's monotonic timestamp in microseconds.
    case ping(sentAt: UInt64)
}

/// Messages from the Mac to the iPhone.
public enum ServerMessage: Equatable, Sendable {
    case challenge(nonce: Data, hostID: String, hostName: String, protocolVersion: Int)
    /// `port` and `addresses` are where the Mac listens now, so the client can update what it
    /// saved at pairing, for example after the port was changed. Older Macs send neither.
    /// `features` lists `RemoteFeature` values the Mac takes. `hostModel` (see `RemoteMacKind`)
    /// picks the Mac's icon; older Macs send none.
    case welcome(hostName: String, port: UInt16? = nil, addresses: [String] = [], features: [String] = [],
                 hostModel: String? = nil)
    /// The Mac's ephemeral X25519 key; both sides derive the long-term client key from it.
    /// `port` and `addresses` let the client reconnect without Bonjour, for example over Tailscale.
    case paired(hostID: String, hostName: String, publicKey: Data, port: UInt16, addresses: [String],
                hostModel: String? = nil)
    case devices([RemoteDevice])
    /// `stream` is set for devices opened with `show` and tags their video and audio packets.
    case opened(deviceID: String, width: Int, height: Int, capabilities: RemoteDeviceCapabilities, stream: Int? = nil)
    case closed(deviceID: String, reason: String?)
    /// The device asked for with `start` is ready as `readyID`; a resumed simulator gets a new one.
    case started(deviceID: String, readyID: String)
    case startFailed(deviceID: String, reason: String)
    /// The open device's clipboard text, empty when it holds none.
    case clipboard(deviceID: String, text: String)
    /// Whether the device's sound is forwarded now; `reason` says why it stopped or could not start.
    case audio(deviceID: String, playing: Bool, reason: String?)
    /// A short message for the user, such as a failed input.
    case notice(String)
    /// The request was refused; the connection closes when `fatal`.
    case error(String, fatal: Bool)
    /// Echoes `ping` along with the Mac's latest video encode time in milliseconds.
    case pong(sentAt: UInt64, encodeMs: Double? = nil)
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
    var deviceIDs: [String]?
    var readyID: String?
    var stream: Int?
    var playing: Bool?
    var features: [String]?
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
    var hostModel: String?
    var protocolVersion: Int?
    var devices: [RemoteDevice]?
    var width: Int?
    var height: Int?
    var capabilities: RemoteDeviceCapabilities?
    var reason: String?
    var message: String?
    var fatal: Bool?
    var sentAt: UInt64?
    var encodeMs: Double?

    init(_ type: String) { self.type = type }
}

private func required<Value>(_ value: Value?, _ name: String, in type: String) throws -> Value {
    guard let value else { throw RemoteError.protocolViolation(L("\(type) is missing \(name)")) }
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
        case "start": self = try .start(deviceID: required(e.deviceID, "deviceID", in: t))
        case "open": self = try .open(deviceID: required(e.deviceID, "deviceID", in: t))
        case "show":
            let ids = try required(e.deviceIDs, "deviceIDs", in: t)
            guard Set(ids).count == ids.count else { throw RemoteError.protocolViolation(L("a shown device is listed twice")) }
            guard ids.count <= remoteMaximumShownDevices else { throw RemoteError.protocolViolation(L("too many devices shown at once")) }
            self = .show(deviceIDs: ids)
        case "focus": self = try .focus(deviceID: required(e.deviceID, "deviceID", in: t))
        case "thumbnails":
            let ids = try required(e.deviceIDs, "deviceIDs", in: t)
            guard Set(ids).count == ids.count else { throw RemoteError.protocolViolation(L("a thumbnail device is listed twice")) }
            guard ids.count <= remoteMaximumShownDevices else { throw RemoteError.protocolViolation(L("too many thumbnail devices")) }
            self = .thumbnails(deviceIDs: ids)
        case "audio": self = .audio(deviceID: e.deviceID)
        case "close": self = .close
        case "touch":
            let x = try required(e.x, "x", in: t), y = try required(e.y, "y", in: t)
            guard x.isFinite, y.isFinite else { throw RemoteError.protocolViolation(L("invalid coordinates")) }
            self = try .touch(required(e.phase, "phase", in: t), x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        case "press": self = try .press(button: required(e.button, "button", in: t))
        case "wake": self = .wake
        case "text":
            let text = try required(e.text, "text", in: t)
            guard text.count <= 1000 else { throw RemoteError.protocolViolation(L("text too long")) }
            self = .text(text)
        case "paste":
            let text = try required(e.text, "text", in: t)
            guard !text.isEmpty, text.count <= remoteClipboardLimit else { throw RemoteError.protocolViolation(L("pasted text too long")) }
            self = .paste(text)
        case "readClipboard": self = .readClipboard
        case "key": self = try .key(required(e.key, "key", in: t))
        case "rotate": self = try .rotate(required(e.rotation, "rotation", in: t))
        case "screenshot": self = .screenshot
        case "keyframe": self = .keyframe
        case "ping": self = try .ping(sentAt: required(e.sentAt, "sentAt", in: t))
        default: throw RemoteError.protocolViolation(L("unknown request \(t)"))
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
        case .start(let deviceID): e = Envelope("start"); e.deviceID = deviceID
        case .open(let deviceID): e = Envelope("open"); e.deviceID = deviceID
        case .show(let deviceIDs): e = Envelope("show"); e.deviceIDs = deviceIDs
        case .focus(let deviceID): e = Envelope("focus"); e.deviceID = deviceID
        case .thumbnails(let deviceIDs): e = Envelope("thumbnails"); e.deviceIDs = deviceIDs
        case .audio(let deviceID): e = Envelope("audio"); e.deviceID = deviceID
        case .close: e = Envelope("close")
        case let .touch(phase, x, y): e = Envelope("touch"); e.phase = phase; e.x = x; e.y = y
        case .press(let button): e = Envelope("press"); e.button = button
        case .wake: e = Envelope("wake")
        case .text(let text): e = Envelope("text"); e.text = text
        case .paste(let text): e = Envelope("paste"); e.text = text
        case .readClipboard: e = Envelope("readClipboard")
        case .key(let key): e = Envelope("key"); e.key = key
        case .rotate(let rotation): e = Envelope("rotate"); e.rotation = rotation
        case .screenshot: e = Envelope("screenshot")
        case .keyframe: e = Envelope("keyframe")
        case .ping(let sentAt): e = Envelope("ping"); e.sentAt = sentAt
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
        case "welcome":
            self = try .welcome(hostName: required(e.hostName, "hostName", in: t), port: e.port, addresses: e.addresses ?? [],
                                features: e.features ?? [], hostModel: e.hostModel)
        case "paired":
            self = try .paired(hostID: required(e.hostID, "hostID", in: t), hostName: required(e.hostName, "hostName", in: t),
                               publicKey: required(e.publicKey, "publicKey", in: t), port: required(e.port, "port", in: t),
                               addresses: e.addresses ?? [], hostModel: e.hostModel)
        case "devices": self = try .devices(required(e.devices, "devices", in: t))
        case "opened":
            self = try .opened(deviceID: required(e.deviceID, "deviceID", in: t), width: required(e.width, "width", in: t),
                               height: required(e.height, "height", in: t),
                               capabilities: required(e.capabilities, "capabilities", in: t), stream: e.stream)
        case "closed": self = try .closed(deviceID: required(e.deviceID, "deviceID", in: t), reason: e.reason)
        case "started":
            self = try .started(deviceID: required(e.deviceID, "deviceID", in: t), readyID: required(e.readyID, "readyID", in: t))
        case "startFailed":
            self = try .startFailed(deviceID: required(e.deviceID, "deviceID", in: t), reason: required(e.reason, "reason", in: t))
        case "clipboard":
            self = try .clipboard(deviceID: required(e.deviceID, "deviceID", in: t), text: required(e.text, "text", in: t))
        case "audio":
            self = try .audio(deviceID: required(e.deviceID, "deviceID", in: t), playing: required(e.playing, "playing", in: t),
                              reason: e.reason)
        case "notice": self = try .notice(required(e.message, "message", in: t))
        case "error": self = try .error(required(e.message, "message", in: t), fatal: e.fatal ?? false)
        case "pong": self = try .pong(sentAt: required(e.sentAt, "sentAt", in: t), encodeMs: e.encodeMs)
        default: throw RemoteError.protocolViolation(L("unknown message \(t)"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var e: Envelope
        switch self {
        case let .challenge(nonce, hostID, hostName, version):
            e = Envelope("challenge"); e.nonce = nonce; e.hostID = hostID; e.hostName = hostName; e.protocolVersion = version
        case let .welcome(hostName, port, addresses, features, hostModel):
            e = Envelope("welcome"); e.hostName = hostName; e.port = port; e.addresses = addresses
            e.features = features.isEmpty ? nil : features; e.hostModel = hostModel
        case let .paired(hostID, hostName, publicKey, port, addresses, hostModel):
            e = Envelope("paired"); e.hostID = hostID; e.hostName = hostName; e.publicKey = publicKey; e.port = port
            e.addresses = addresses; e.hostModel = hostModel
        case .devices(let devices): e = Envelope("devices"); e.devices = devices
        case let .opened(deviceID, width, height, capabilities, stream):
            e = Envelope("opened"); e.deviceID = deviceID; e.width = width; e.height = height; e.capabilities = capabilities
            e.stream = stream
        case let .closed(deviceID, reason): e = Envelope("closed"); e.deviceID = deviceID; e.reason = reason
        case let .started(deviceID, readyID): e = Envelope("started"); e.deviceID = deviceID; e.readyID = readyID
        case let .startFailed(deviceID, reason): e = Envelope("startFailed"); e.deviceID = deviceID; e.reason = reason
        case let .clipboard(deviceID, text): e = Envelope("clipboard"); e.deviceID = deviceID; e.text = text
        case let .audio(deviceID, playing, reason): e = Envelope("audio"); e.deviceID = deviceID; e.playing = playing; e.reason = reason
        case .notice(let message): e = Envelope("notice"); e.message = message
        case let .error(message, fatal): e = Envelope("error"); e.message = message; e.fatal = fatal
        case let .pong(sentAt, encodeMs): e = Envelope("pong"); e.sentAt = sentAt; e.encodeMs = encodeMs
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
/// A packet of a device opened with `show` is kind 4 and carries its stream after the kind byte.
public struct RemoteVideoPacket: Equatable, Sendable {
    public static let kind: UInt8 = 1
    public static let taggedKind: UInt8 = 4

    /// The `opened` stream of a device shown with `show`; `nil` for `open`.
    public let stream: UInt8?
    public let key: Bool
    public let width: Int
    public let height: Int
    /// Microseconds on the Mac's monotonic clock.
    public let timestamp: UInt64
    public let parameterSets: [Data]
    public let nalUnits: Data

    public init(key: Bool, width: Int, height: Int, timestamp: UInt64, parameterSets: [Data], nalUnits: Data,
                stream: UInt8? = nil) {
        self.stream = stream
        self.key = key
        self.width = width
        self.height = height
        self.timestamp = timestamp
        self.parameterSets = parameterSets
        self.nalUnits = nalUnits
    }

    public func encoded() -> Data {
        let setsSize = parameterSets.isEmpty ? 0 : (1 + parameterSets.reduce(0) { $0 + 2 + $1.count })
        var data = Data(capacity: 19 + setsSize + nalUnits.count)
        if let stream {
            data.append(Self.taggedKind)
            data.append(stream)
        } else {
            data.append(Self.kind)
        }
        data.append((key ? 1 : 0) | (parameterSets.isEmpty ? 0 : 2))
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
        let stream: UInt8?
        switch try reader.byte() {
        case kind: stream = nil
        case taggedKind: stream = try reader.byte()
        default: throw RemoteError.protocolViolation(L("not a video frame"))
        }
        let flags = try reader.byte()
        let width = Int(try reader.uint32()), height = Int(try reader.uint32())
        let timestamp = UInt64(try reader.uint32()) << 32 | UInt64(try reader.uint32())
        var sets: [Data] = []
        if flags & 2 != 0 {
            let count = Int(try reader.byte())
            guard count > 0 else { throw RemoteError.protocolViolation(L("empty parameter set")) }
            for _ in 0..<count {
                let length = Int(try reader.byte()) << 8 | Int(try reader.byte())
                sets.append(Data(try reader.bytes(length)))
            }
        }
        guard (1...16384).contains(width), (1...16384).contains(height) else { throw RemoteError.protocolViolation(L("invalid picture size")) }
        let nal = reader.rest()
        guard !nal.isEmpty else { throw RemoteError.protocolViolation(L("empty video frame")) }
        return RemoteVideoPacket(key: flags & 1 != 0, width: width, height: height, timestamp: timestamp,
                                 parameterSets: sets, nalUnits: nal, stream: stream)
    }
}

/// One AAC-LC frame of a device's sound (raw, without ADTS), or with `config` the
/// AudioSpecificConfig that comes before them. `[3][stream][flags][timestamp][payload]`.
public struct RemoteAudioPacket: Equatable, Sendable {
    public static let kind: UInt8 = 3

    public let stream: UInt8
    public let config: Bool
    /// Microseconds on the Mac's monotonic clock.
    public let timestamp: UInt64
    public let payload: Data

    public init(stream: UInt8, config: Bool, timestamp: UInt64, payload: Data) {
        self.stream = stream
        self.config = config
        self.timestamp = timestamp
        self.payload = payload
    }

    public func encoded() -> Data {
        var data = Data(capacity: 11 + payload.count)
        data.append(Self.kind)
        data.append(stream)
        data.append(config ? 1 : 0)
        RemoteMessageConnection.append(UInt32(timestamp >> 32), to: &data)
        RemoteMessageConnection.append(UInt32(timestamp & 0xFFFF_FFFF), to: &data)
        data.append(payload)
        return data
    }

    public static func decode(_ data: Data) throws -> RemoteAudioPacket {
        var reader = ByteReader(data)
        guard try reader.byte() == kind else { throw RemoteError.protocolViolation(L("not an audio frame")) }
        let stream = try reader.byte()
        let flags = try reader.byte()
        let timestamp = UInt64(try reader.uint32()) << 32 | UInt64(try reader.uint32())
        let payload = reader.rest()
        guard !payload.isEmpty else { throw RemoteError.protocolViolation(L("empty audio frame")) }
        return RemoteAudioPacket(stream: stream, config: flags & 1 != 0, timestamp: timestamp, payload: Data(payload))
    }
}

/// A PNG screenshot of the upright screen.
public struct RemoteScreenshot: Equatable, Sendable {
    public static let kind: UInt8 = 2
    public let png: Data

    public init(png: Data) { self.png = png }

    public func encoded() -> Data { Data([Self.kind]) + png }

    public static func decode(_ data: Data) throws -> RemoteScreenshot {
        guard data.first == kind, data.count > 1 else { throw RemoteError.protocolViolation(L("not a screenshot")) }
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
        guard offset < data.endIndex else { throw RemoteError.protocolViolation(L("incomplete data")) }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func uint32() throws -> UInt32 {
        try (0..<4).reduce(0) { value, _ in (value << 8) | UInt32(try byte()) }
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, data.endIndex - offset >= count else { throw RemoteError.protocolViolation(L("incomplete data")) }
        defer { offset += count }
        return data[offset..<offset + count]
    }

    func rest() -> Data { data[offset...] }
}
