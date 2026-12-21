import CryptoKit
import Foundation
import PhoneUseRemote

// Mac-side counterpart for the Android client's tests, built from the real PhoneUseRemote sources.
//   interop vectors          prints Swift-produced test vectors as JSON
//   interop serve <file>     runs a RemoteServer on loopback; writes "port code" to <file>
// With INTEROP_VIDEO=<annex-b.h264> and INTEROP_VIDEO_SIZE=<w>x<h>, shown devices stream that clip
// at 30 fps in a loop, as a Mac streams a device, for trying the client on a real decoder.

func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
func json<T: Encodable>(_ value: T) -> String { String(decoding: try! RemoteCoding.encode(value), as: UTF8.self) }

let occupant = RemoteOccupant(
    name: "Claude Code", detail: "phone-use",
    since: Date(timeIntervalSinceReferenceDate: 788_918_400.25),
    lastActive: Date(timeIntervalSinceReferenceDate: 788_918_460.5), expires: nil,
    brand: .init(mark: "claude", background: 0xD97757, foreground: 0xFFFFFF, darkBackground: 0xC96442, darkForeground: 0x101010))
let sampleDevices = [
    RemoteDevice(id: "00008110-0001", name: "Andy 的 iPhone", platform: .ios, connection: "usb", state: "ready",
                 productType: "iPhone15,2", osVersion: "18.2", error: nil, occupant: occupant, locked: false, screenOff: false),
    RemoteDevice(id: "emulator-5554", name: "Pixel 9", platform: .android, connection: "emulator", state: "ready",
                 productType: nil, osVersion: "15", error: nil),
    RemoteDevice(id: "SIM-1", name: "iPad Air", platform: .ios, connection: "simulator", state: "disconnected",
                 productType: "iPad13,16", osVersion: "18.2", error: nil, canStart: true),
    RemoteDevice(id: "R5CT", name: "Galaxy", platform: .android, connection: "usb", state: "unauthorized",
                 productType: nil, osVersion: nil, error: "需要授权"),
]
let capabilities = RemoteDeviceCapabilities(buttons: ["home", "lock", "volume_up", "volume_down"], canRotate: true, keyboard: true,
                                            keyboardUnavailableReason: nil, clipboard: true, audio: true, wake: true)
let sps = Data([0x67, 0x42, 0xC0, 0x1F, 0xDA, 0x01, 0x40, 0x16, 0xE8])
let pps = Data([0x68, 0xCE, 0x3C, 0x80])
let nal = Data([0, 0, 0, 5, 0x65, 0x88, 0x84, 0x00, 0x33, 0, 0, 0, 2, 0x41, 0x9A])

func vectors() {
    let code = "1234"
    let clientPrivate = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data((1...32).map { UInt8($0) }))
    let serverPrivate = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data((33...64).map { UInt8($0) }))
    let nonce = Data((0..<32).map { UInt8(0xA0 &+ $0) })
    let clientKey = try! RemotePairing.clientKey(privateKey: clientPrivate, peerPublicKey: serverPrivate.publicKey.rawRepresentation,
                                                 nonce: nonce, clientID: "client-1")
    let serverSide = try! RemotePairing.clientKey(privateKey: serverPrivate, peerPublicKey: clientPrivate.publicKey.rawRepresentation,
                                                  nonce: nonce, clientID: "client-1")
    precondition(clientKey == serverSide)
    let server: [ServerMessage] = [
        .challenge(nonce: nonce, hostID: "host-1", hostName: "Andy 的 Mac", protocolVersion: 1),
        .welcome(hostName: "Andy 的 Mac", port: 52345, addresses: ["192.168.1.5", "fd7a:115c:a1e0::1"],
                 features: ["multiview", "audio", "thumbnails"], hostModel: "MacBook Pro (14-inch, 2023)"),
        .welcome(hostName: "Old Mac"),
        .paired(hostID: "host-1", hostName: "Andy 的 Mac", publicKey: serverPrivate.publicKey.rawRepresentation,
                port: 52345, addresses: ["192.168.1.5"], hostModel: nil),
        .devices(sampleDevices),
        .opened(deviceID: "00008110-0001", width: 1170, height: 2532, capabilities: capabilities, stream: 3),
        .opened(deviceID: "emulator-5554", width: 1080, height: 2400,
                capabilities: RemoteDeviceCapabilities(buttons: ["back", "home", "app_switch"], canRotate: false, keyboard: false,
                                                       keyboardUnavailableReason: "需要 iOS 17")),
        .closed(deviceID: "emulator-5554", reason: nil),
        .closed(deviceID: "emulator-5554", reason: "Pixel 9 已断开"),
        .started(deviceID: "SIM-1", readyID: "SIM-2"),
        .startFailed(deviceID: "SIM-1", reason: "磁盘空间不足"),
        .clipboard(deviceID: "00008110-0001", text: "你好\nworld"),
        .audio(deviceID: "00008110-0001", playing: false, reason: "设备声音已停止"),
        .notice("不支持的按键：siri"),
        .error("本机尚未配对或已被移除，请重新配对", fatal: true),
        .pong(sentAt: 123_456_789_012, encodeMs: 4.25),
        .pong(sentAt: 1, encodeMs: nil),
    ]
    let client: [ClientMessage] = [
        .hello(clientID: "client-1", proof: RemoteProof.make(key: clientKey, nonce: nonce, clientID: "client-1"), clientName: "Pixel 9"),
        .pair(clientID: "client-1", clientName: "Pixel 9", publicKey: clientPrivate.publicKey.rawRepresentation,
              proof: RemoteProof.make(key: RemotePairing.key(code: code, hostID: nil), nonce: nonce, clientID: "client-1")),
        .subscribeDevices, .start(deviceID: "SIM-1"), .open(deviceID: "a"), .show(deviceIDs: ["a", "b"]), .focus(deviceID: "b"),
        .thumbnails(deviceIDs: []), .audio(deviceID: "a"), .audio(deviceID: nil), .close,
        .touch(.moved, x: 0.25, y: 0.75), .press(button: "volume_up"), .wake, .text("中文 ok"), .paste("粘贴"), .readClipboard,
        .key(.backspace), .rotate(.left), .screenshot, .keyframe, .ping(sentAt: 9_007_199_254_740_993),
    ]
    let video = RemoteVideoPacket(key: true, width: 1170, height: 2532, timestamp: 0x1_0000_0002, parameterSets: [sps, pps], nalUnits: nal)
    let tagged = RemoteVideoPacket(key: false, width: 1080, height: 2400, timestamp: 77, parameterSets: [], nalUnits: nal, stream: 7)
    let audio = RemoteAudioPacket(stream: 7, config: true, timestamp: 0x1_0000_0003, payload: Data([0x11, 0x90]))
    let output: [String: Any] = [
        "pairingKeyBonjour": hex(RemotePairing.key(code: code, hostID: "host-1")),
        "pairingKeyDirect": hex(RemotePairing.key(code: code, hostID: nil)),
        "clientPublicKey": hex(clientPrivate.publicKey.rawRepresentation),
        "serverPublicKey": hex(serverPrivate.publicKey.rawRepresentation),
        "nonce": hex(nonce),
        "clientKey": hex(clientKey),
        "proof": hex(RemoteProof.make(key: clientKey, nonce: nonce, clientID: "client-1")),
        "server": server.map(json),
        "client": client.map(json),
        "video": hex(video.encoded()),
        "taggedVideo": hex(tagged.encoded()),
        "audio": hex(audio.encoded()),
        "screenshot": hex(RemoteScreenshot(png: Data([0x89, 0x50, 0x4E, 0x47])).encoded()),
    ]
    let data = try! JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

/// One access unit of the demo clip: AVCC NAL units, with the parameter sets on key frames.
struct ClipFrame {
    let key: Bool
    let parameterSets: [Data]
    let nalUnits: Data
}

/// Splits an Annex B stream with one slice per picture into access units.
func loadClip(_ path: String) -> [ClipFrame] {
    let bytes = [UInt8](FileManager.default.contents(atPath: path) ?? Data())
    var units: [Range<Int>] = []
    var start: Int?
    var i = 0
    while i + 3 <= bytes.count {
        if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
            if let s = start { units.append(s..<(bytes[i - 1] == 0 && i - 1 >= s ? i - 1 : i)) }
            i += 3
            start = i
        } else {
            i += 1
        }
    }
    if let s = start { units.append(s..<bytes.count) }
    var frames: [ClipFrame] = []
    var sps: Data?
    var pps: Data?
    for range in units where !range.isEmpty {
        let unit = Data(bytes[range])
        switch unit[unit.startIndex] & 0x1F {
        case 7: sps = unit
        case 8: pps = unit
        case 1, 5:
            let key = unit[unit.startIndex] & 0x1F == 5
            var avcc = Data()
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(unit)
            frames.append(ClipFrame(key: key, parameterSets: key ? [sps, pps].compactMap { $0 } : [], nalUnits: avcc))
        default: break
        }
    }
    return frames
}

let clip: [ClipFrame] = ProcessInfo.processInfo.environment["INTEROP_VIDEO"].map(loadClip) ?? []
let clipSize: (Int, Int) = {
    let parts = (ProcessInfo.processInfo.environment["INTEROP_VIDEO_SIZE"] ?? "").split(separator: "x").compactMap { Int($0) }
    return parts.count == 2 ? (parts[0], parts[1]) : (1170, 2532)
}()

/// Answers a client like a small gateway and logs what it sends, one JSON line per message.
@MainActor
final class FakeSession {
    let connection: RemoteMessageConnection
    let outbox: RemoteOutbox
    var streams: [String: Int] = [:]
    var focused: String?
    var players: [String: Task<Void, Never>] = [:]
    /// Devices whose next frame is the clip's first key frame, as a Mac answers `keyframe`.
    var rewind: Set<String> = []

    init(_ connection: RemoteMessageConnection) {
        self.connection = connection
        outbox = RemoteOutbox(connection: connection)
    }

    func send(_ message: ServerMessage) { outbox.post(json: message) }
    func binary(_ data: Data) { outbox.post(.binary(data)) }

    func run() async {
        do {
            while true {
                guard case .json(let data) = try await connection.receive() else { continue }
                print("client " + String(decoding: data, as: UTF8.self))
                fflush(stdout)
                handle(try RemoteCoding.decode(ClientMessage.self, from: data))
            }
        } catch {
            print("session end \(error)")
            fflush(stdout)
        }
        for id in players.keys { stop(id) }
    }

    func opened(_ id: String, stream: Int?) {
        let (width, height) = clipSize
        send(.opened(deviceID: id, width: width, height: height, capabilities: capabilities, stream: stream))
        guard !clip.isEmpty else {
            let packet = RemoteVideoPacket(key: true, width: 1170, height: 2532, timestamp: 1000, parameterSets: [sps, pps],
                                           nalUnits: nal, stream: stream.map(UInt8.init))
            binary(packet.encoded())
            return
        }
        players[id]?.cancel()
        players[id] = Task { @MainActor [weak self] in
            var index = 0
            var timestamp: UInt64 = 0
            while !Task.isCancelled, let self {
                if self.rewind.remove(id) != nil { index = 0 }
                let frame = clip[index]
                self.binary(RemoteVideoPacket(key: frame.key, width: width, height: height, timestamp: timestamp,
                                              parameterSets: frame.parameterSets, nalUnits: frame.nalUnits,
                                              stream: stream.map(UInt8.init)).encoded())
                index = (index + 1) % clip.count
                timestamp += 33_333
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    func stop(_ id: String) {
        players[id]?.cancel()
        players[id] = nil
    }

    func handle(_ message: ClientMessage) {
        switch message {
        case .subscribeDevices: send(.devices(sampleDevices))
        case .open(let id):
            for id in players.keys { stop(id) }
            streams = [:]; focused = id
            opened(id, stream: nil)
        case .show(let ids):
            for id in streams.keys where !ids.contains(id) { send(.closed(deviceID: id, reason: nil)); streams[id] = nil; stop(id) }
            for id in ids where streams[id] == nil {
                let stream = (streams.values.max() ?? -1) + 1
                streams[id] = stream
                opened(id, stream: stream)
            }
            if focused.map({ !ids.contains($0) }) ?? true { focused = ids.first }
        case .focus(let id): focused = id
        case .ping(let sentAt): send(.pong(sentAt: sentAt, encodeMs: 4.5))
        case .readClipboard: send(.clipboard(deviceID: focused ?? "", text: "来自设备的文字"))
        case .screenshot: binary(RemoteScreenshot(png: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])).encoded())
        case .audio(let id?):
            send(.audio(deviceID: id, playing: true, reason: nil))
            let stream = UInt8(streams[id] ?? 0)
            binary(RemoteAudioPacket(stream: stream, config: true, timestamp: 5, payload: Data([0x11, 0x90])).encoded())
            binary(RemoteAudioPacket(stream: stream, config: false, timestamp: 6, payload: Data([0x21, 0x10, 0x05])).encoded())
        case .start(let id): send(.started(deviceID: id, readyID: id + "-ready"))
        case .text(let text): send(.notice("text:\(text)"))
        case .keyframe: rewind = Set(players.keys)
        case .close:
            for id in streams.keys { send(.closed(deviceID: id, reason: nil)); stop(id) }
            for id in players.keys { stop(id) }
            streams = [:]
        default: break
        }
    }
}

@MainActor
func serve(file: String) async throws {
    let server = RemoteServer(hostID: "interop-host", hostName: "Interop Mac", hostModel: "Mac mini (2024)", clients: [],
                              advertise: false, addresses: { ["127.0.0.1"] })
    server.features = [RemoteFeature.multiview, RemoteFeature.audio, RemoteFeature.thumbnails]
    var sessions: [FakeSession] = []
    server.onConnection = { accepted in
        print("connected \(accepted.client.id) \(accepted.client.name)")
        fflush(stdout)
        let session = FakeSession(accepted.connection)
        sessions.append(session)
        Task { await session.run() }
    }
    try await server.start()
    while true {
        if server.pairing == nil {
            let code = try await server.openPairingWindow()
            try "\(server.port!) \(code)\n".write(toFile: file, atomically: true, encoding: .utf8)
            print("pairing \(server.port!) \(code)")
            fflush(stdout)
        }
        try await Task.sleep(for: .milliseconds(100))
    }
}

switch CommandLine.arguments.dropFirst().first {
case "vectors":
    vectors()
case "serve":
    let file = CommandLine.arguments[2]
    Task { @MainActor in
        do { try await serve(file: file) } catch { print("serve failed \(error)"); exit(1) }
    }
    dispatchMain()
default:
    print("usage: interop vectors | serve <file>")
    exit(2)
}
