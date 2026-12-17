import CryptoKit
import XCTest
@testable import PhoneUseRemote

final class RemoteProtocolTests: XCTestCase {
    func testMessagesRoundTrip() throws {
        let client: [ClientMessage] = [
            .hello(clientID: "c", proof: Data([1, 2]), clientName: "iPhone"),
            .pair(clientID: "c", clientName: "iPhone", publicKey: Data(repeating: 7, count: 32), proof: Data([3])),
            .subscribeDevices, .open(deviceID: "android:SERIAL"), .close,
            .touch(.moved, x: 0.25, y: 0.75), .press(button: "volume_up"), .text("hello 你好"), .key(.backspace),
            .rotate(.left), .screenshot, .keyframe, .ping(sentAt: 123_456),
            .start(deviceID: "simulator:A"), .paste("第一行\n第二行"), .readClipboard,
            .show(deviceIDs: ["android:A", "simulator:B"]), .show(deviceIDs: []), .focus(deviceID: "android:A"),
            .audio(deviceID: "android:A"), .audio(deviceID: nil),
            .thumbnails(deviceIDs: ["simulator:B"]), .thumbnails(deviceIDs: []), .wake,
        ]
        for message in client {
            XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: RemoteCoding.encode(message)), message)
        }
        let device = RemoteDevice(id: "d", name: "Pixel", platform: .android, connection: "usb", state: "ready",
                                  productType: "Pixel 8", osVersion: "15", error: nil)
        let simulator = RemoteDevice(id: "simulator:A", name: "iPhone 17", platform: .ios, connection: "simulator",
                                     state: "disconnected", productType: nil, osVersion: "26.2", error: nil, canStart: true)
        let agent = RemoteOccupant(name: "Claude Code", detail: "phone-use", since: Date(timeIntervalSince1970: 1_800_000_000.25),
                                   lastActive: Date(timeIntervalSince1970: 1_800_000_042.5), expires: nil,
                                   brand: .init(mark: "claude", background: 0xC15F3C, foreground: 0xFFFFFF,
                                                darkBackground: 0xC15F3C, darkForeground: 0xFFFFFF))
        let idle = RemoteOccupant(name: "AI 助手", detail: nil, since: Date(timeIntervalSince1970: 1_800_000_000),
                                  lastActive: Date(timeIntervalSince1970: 1_800_000_010),
                                  expires: Date(timeIntervalSince1970: 1_800_000_310), brand: nil)
        let operated = RemoteDevice(id: "android:B", name: "Pixel 9", platform: .android, connection: "network",
                                    state: "ready", productType: nil, osVersion: "16", error: nil, occupant: agent)
        let used = RemoteDevice(id: "simulator:C", name: "iPad", platform: .ios, connection: "simulator",
                                state: "ready", productType: nil, osVersion: "26.2", error: nil, occupant: idle)
        let asleep = RemoteDevice(id: "android:D", name: "Pixel 7", platform: .android, connection: "usb", state: "ready",
                                  productType: nil, osVersion: "15", error: nil, locked: true, screenOff: true)
        let unlocked = RemoteDevice(id: "android:E", name: "Pixel 6", platform: .android, connection: "usb", state: "ready",
                                    productType: nil, osVersion: "14", error: nil, locked: false, screenOff: false)
        XCTAssertTrue(agent.isOperating)
        XCTAssertFalse(idle.isOperating)
        let capabilities = RemoteDeviceCapabilities(buttons: ["home", "back"], canRotate: true, keyboard: false,
                                                    keyboardUnavailableReason: "需要 iOS 27", clipboard: true, audio: true)
        let server: [ServerMessage] = [
            .challenge(nonce: Data([9]), hostID: "h", hostName: "Mac", protocolVersion: 1), .welcome(hostName: "Mac"),
            .welcome(hostName: "Mac", port: 50123, addresses: ["10.0.0.2", "100.64.0.5"]),
            .welcome(hostName: "Mac", port: 50123, addresses: [], features: [RemoteFeature.multiview, RemoteFeature.audio]),
            .welcome(hostName: "Mac", port: 50123, addresses: [], features: [], hostModel: "Mac mini (2024)"),
            .paired(hostID: "h", hostName: "Mac", publicKey: Data([4]), port: 1234, addresses: ["10.0.0.2"]),
            .paired(hostID: "h", hostName: "Mac", publicKey: Data([4]), port: 1234, addresses: [], hostModel: "MacBookPro16,1"),
            .devices([device, simulator]), .devices([operated, used]), .devices([asleep, unlocked]), .opened(deviceID: "d", width: 1080, height: 2400, capabilities: capabilities),
            .opened(deviceID: "d", width: 1080, height: 2400, capabilities: capabilities, stream: 3),
            .opened(deviceID: "d", width: 1080, height: 2400, capabilities: RemoteDeviceCapabilities(
                buttons: ["back", "home", "lock"], canRotate: true, keyboard: true, keyboardUnavailableReason: nil,
                clipboard: true, audio: true, wake: true), stream: 4),
            .audio(deviceID: "d", playing: true, reason: nil), .audio(deviceID: "d", playing: false, reason: "需要 Android 11"),
            .closed(deviceID: "d", reason: nil), .notice("n"), .error("e", fatal: true),
            .started(deviceID: "snapshot:S", readyID: "simulator:B"), .startFailed(deviceID: "simulator:A", reason: "超时"),
            .clipboard(deviceID: "d", text: "错误：连接超时\n"), .clipboard(deviceID: "d", text: ""),
            .pong(sentAt: 123_456, encodeMs: 2.5), .pong(sentAt: 789, encodeMs: nil),
        ]
        for message in server {
            XCTAssertEqual(try RemoteCoding.decode(ServerMessage.self, from: RemoteCoding.encode(message)), message)
        }
    }

    func testAnOlderMacsDevicesAndCapabilitiesOfferNeitherStartingNorTheClipboard() throws {
        let listed = try RemoteCoding.decode(ServerMessage.self, from: Data(#"""
            {"type":"devices","devices":[{"id":"simulator:A","name":"iPhone","platform":"ios","connection":"simulator","state":"disconnected"}]}
            """#.utf8))
        guard case .devices(let devices) = listed else { return XCTFail("expected devices") }
        XCTAssertEqual(devices.map(\.canStart), [false])
        XCTAssertNil(devices[0].occupant, "An older Mac shows no agents")
        XCTAssertNil(devices[0].locked, "An older Mac does not say whether a device is locked")
        XCTAssertNil(devices[0].screenOff, "An older Mac does not say whether a display is off")
        XCTAssertTrue(devices[0].isVirtual)
        let opened = try RemoteCoding.decode(ServerMessage.self, from: Data(#"""
            {"type":"opened","deviceID":"d","width":1,"height":2,"capabilities":{"buttons":[],"canRotate":false,"keyboard":true}}
            """#.utf8))
        guard case .opened(_, _, _, let capabilities, let stream) = opened else { return XCTFail("expected opened") }
        XCTAssertFalse(capabilities.clipboard)
        XCTAssertFalse(capabilities.audio, "An older Mac forwards no sound")
        XCTAssertFalse(capabilities.wake, "An older Mac cannot wake a display")
        XCTAssertNil(stream, "An older Mac tags no video")
        let welcome = try RemoteCoding.decode(ServerMessage.self, from: Data(#"{"type":"welcome","hostName":"Mac"}"#.utf8))
        XCTAssertEqual(welcome, .welcome(hostName: "Mac", features: []), "An older Mac shows one device at a time")
    }

    func testShowingTakesAnyNumberOfDistinctDevicesTheStreamTagCanName() throws {
        let twelve = (1...12).map { "device-\($0)" }
        let many = try JSONSerialization.data(withJSONObject: ["type": "show", "deviceIDs": twelve])
        XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: many), .show(deviceIDs: twelve))
        let most = (1...remoteMaximumShownDevices).map { "device-\($0)" }
        let full = try JSONSerialization.data(withJSONObject: ["type": "show", "deviceIDs": most])
        XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: full), .show(deviceIDs: most))
        let beyond = try JSONSerialization.data(withJSONObject: ["type": "show", "deviceIDs": most + ["one-more"]])
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: beyond), "Streams are tagged with one byte")
        let twice = try JSONSerialization.data(withJSONObject: ["type": "show", "deviceIDs": ["a", "a"]])
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: twice))
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: Data(#"{"type":"show"}"#.utf8)))
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: Data(#"{"type":"focus"}"#.utf8)))
    }

    func testThumbnailsNameEachShownDeviceOnce() throws {
        let twice = try JSONSerialization.data(withJSONObject: ["type": "thumbnails", "deviceIDs": ["a", "a"]])
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: twice))
        let most = (1...remoteMaximumShownDevices).map { "device-\($0)" }
        let beyond = try JSONSerialization.data(withJSONObject: ["type": "thumbnails", "deviceIDs": most + ["one-more"]])
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: beyond))
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: Data(#"{"type":"thumbnails"}"#.utf8)))
    }

    func testPastedTextMustFitTheClipboardLimit() throws {
        let tooLong = String(repeating: "字", count: remoteClipboardLimit + 1)
        for text in ["", tooLong] {
            let data = try JSONSerialization.data(withJSONObject: ["type": "paste", "text": text])
            XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: data), "\(text.count) characters")
        }
    }

    func testAHostTakesTheMacsCurrentDetailsAndKeepsItsOwnForMissingOrImplausibleOnes() throws {
        let saved = RemoteHost(hostID: "h", hostName: "Mac", port: 5000, addresses: ["10.0.0.2"])
        // An older Mac's welcome carries only its name.
        let old = try RemoteCoding.decode(ServerMessage.self, from: Data(#"{"type":"welcome","hostName":"Mac"}"#.utf8))
        XCTAssertEqual(old, .welcome(hostName: "Mac"))
        XCTAssertEqual(saved.updated(hostName: "Mac", port: nil, addresses: []), saved)
        XCTAssertEqual(saved.updated(hostName: "Studio", port: 6000, addresses: ["192.168.1.5", "100.64.0.5"]),
                       RemoteHost(hostID: "h", hostName: "Studio", port: 6000, addresses: ["192.168.1.5", "100.64.0.5"],
                                  pairedAt: saved.pairedAt))
        XCTAssertEqual(saved.updated(hostName: "", port: 0, addresses: ["not an/address"]), saved)
        XCTAssertEqual(saved.updated(hostName: "Mac", port: 5000, addresses: Array(repeating: "10.0.0.3", count: 17)), saved)
    }

    func testAMacsModelPicksItsProductLineAndItsNameIsTheFallback() throws {
        let models: [String: RemoteMacKind?] = [
            "MacBook Pro (16-inch, M5 Pro)": .macBook, "MacBook Air (13-inch, M4, 2025)": .macBook,
            "MacBookPro16,1": .macBook, "MacBookAir10,1": .macBook, "iMac (24-inch, 2024)": .iMac, "iMac21,1": .iMac,
            "iMacPro1,1": .iMac, "Mac mini (2024)": .macMini, "Macmini9,1": .macMini, "Mac Studio (2025)": .macStudio,
            "Mac Pro (2023)": .macPro, "MacPro7,1": .macPro, "Mac17,8": nil, "VirtualMac2,1": nil, "": nil,
        ]
        for (model, kind) in models {
            XCTAssertEqual(RemoteMacKind(model: model), kind, model)
        }
        let names: [String: RemoteMacKind?] = [
            "Andy’s MacBook Pro": .macBook, "Andy的MacBook Air": .macBook, "Andy's iMac": .iMac, "Andy的iMac": .iMac,
            "iMac Pro": .iMac, "Andy's Mac mini": .macMini, "studio-Macmini": .macMini, "Andy’s Mac Studio": .macStudio,
            "Mimi Mac Pro": .macPro, "ANDYSHENG-MC4": nil, "Andy的 Mac": nil,
        ]
        for (name, kind) in names {
            XCTAssertEqual(RemoteMacKind(computerName: name), kind, name)
        }
        // The model outranks a name the user changed, and the name helps only without one.
        XCTAssertEqual(RemoteMacKind(model: "Mac mini (2024)", name: "Andy's MacBook Pro"), .macMini)
        XCTAssertEqual(RemoteMacKind(model: "Mac17,8", name: "Andy's MacBook Pro"), .macBook)
        XCTAssertEqual(RemoteMacKind(model: nil, name: "Andy's iMac"), .iMac)
        XCTAssertNil(RemoteMacKind(model: nil, name: "ANDYSHENG-MC4"))

        XCTAssertNil(RemoteMacKind.cleanModel("  "))
        XCTAssertEqual(RemoteMacKind.cleanModel(" Mac mini (2024)\n"), "Mac mini (2024)")
        XCTAssertEqual(RemoteMacKind.cleanModel(String(repeating: "M", count: 300))?.count, 100)

        // Hosts saved before Macs sent a model load without one and take it from the next welcome.
        let saved = try JSONDecoder().decode(RemoteHost.self, from: Data(
            #"{"hostID":"h","hostName":"ANDYSHENG-MC4","port":7000,"addresses":[],"pairedAt":0}"#.utf8))
        XCTAssertNil(saved.hostModel)
        XCTAssertNil(saved.macKind)
        let updated = saved.updated(hostName: "ANDYSHENG-MC4", port: nil, addresses: [], model: "MacBook Pro (16-inch, M5 Pro)")
        XCTAssertEqual(updated.hostModel, "MacBook Pro (16-inch, M5 Pro)")
        XCTAssertEqual(updated.macKind, .macBook)
        XCTAssertEqual(updated.updated(hostName: "ANDYSHENG-MC4", port: nil, addresses: [], model: nil), updated,
                       "An older Mac's welcome keeps the saved model")
        let old = try RemoteCoding.decode(ServerMessage.self, from: Data(#"{"type":"welcome","hostName":"Mac"}"#.utf8))
        XCTAssertEqual(old, .welcome(hostName: "Mac", hostModel: nil))
    }

    func testEnteredAddressesParseWithOrWithoutAPort() throws {
        XCTAssertEqual(RemoteAddress(" 192.168.1.5:52345 "), RemoteAddress(host: "192.168.1.5", port: 52345))
        XCTAssertEqual(RemoteAddress("192.168.1.5"), RemoteAddress(host: "192.168.1.5", port: nil))
        XCTAssertEqual(RemoteAddress("mac.tailnet.ts.net:7000"), RemoteAddress(host: "mac.tailnet.ts.net", port: 7000))
        XCTAssertEqual(RemoteAddress("[fd7a:115c:a1e0::5]:49152"), RemoteAddress(host: "fd7a:115c:a1e0::5", port: 49152))
        XCTAssertEqual(RemoteAddress("[fd7a:115c:a1e0::5]"), RemoteAddress(host: "fd7a:115c:a1e0::5", port: nil))
        XCTAssertEqual(RemoteAddress("fd7a:115c:a1e0::5"), RemoteAddress(host: "fd7a:115c:a1e0::5", port: nil))
        for invalid in ["", " ", "192.168.1.5:", "192.168.1.5:0", "192.168.1.5:70000", "192.168.1.5:12a",
                        "[fd7a::5", "[fd7a::5]x", "[mac.local]:80", "http://192.168.1.5", "my mac:80", ".local:80"] {
            XCTAssertNil(RemoteAddress(invalid), invalid)
        }
        XCTAssertEqual(RemoteAddress(host: "fd7a::5", port: nil).formatted(defaultPort: 7000), "[fd7a::5]:7000")
        XCTAssertEqual(RemoteAddress(host: "10.0.0.2", port: 8000).formatted(defaultPort: 7000), "10.0.0.2:8000")
        XCTAssertEqual(RemoteAddress(host: "10.0.0.2", port: nil).description, "10.0.0.2")
    }

    func testAnEnteredAddressIsTriedAfterBonjourAndBeforeTheMacsOwn() throws {
        let entered = RemoteAddress(host: "203.0.113.7", port: nil)
        let endpoints = RemoteClient.endpoints(port: 7000, addresses: ["192.168.1.5", "203.0.113.7"], entered: entered)
        XCTAssertEqual(endpoints, [.hostPort(host: "203.0.113.7", port: 7000), .hostPort(host: "192.168.1.5", port: 7000)],
                       "An address without a port uses the Mac's port and is not tried twice")
        let forwarded = RemoteClient.endpoints(port: 7000, addresses: ["203.0.113.7"],
                                               entered: RemoteAddress(host: "203.0.113.7", port: 17000))
        XCTAssertEqual(forwarded, [.hostPort(host: "203.0.113.7", port: 17000), .hostPort(host: "203.0.113.7", port: 7000)])

        // Hosts saved before addresses could be entered still load, and the Mac's details keep the entered one.
        let old = try JSONDecoder().decode(RemoteHost.self, from: Data(
            #"{"hostID":"h","hostName":"Mac","port":7000,"addresses":["10.0.0.2"],"pairedAt":0}"#.utf8))
        XCTAssertNil(old.enteredAddress)
        var host = old
        host.enteredAddress = entered
        let decoded = try JSONDecoder().decode(RemoteHost.self, from: JSONEncoder().encode(host))
        XCTAssertEqual(decoded, host)
        XCTAssertEqual(host.updated(hostName: "Studio", port: 8000, addresses: ["10.0.0.3"]).enteredAddress, entered)
    }

    func testRejectsUnknownOrIncompleteMessagesAndClampsTouches() throws {
        let invalid = [
            #"{"type":"format"}"#, #"{"type":"open"}"#, #"{"type":"touch","phase":"began","x":0.5}"#,
            #"{"type":"touch","phase":"hover","x":0.5,"y":0.5}"#, #"{"type":"key","key":"f1"}"#,
            #"{"type":"pair","clientID":"c","clientName":"n","proof":"AQ=="}"#, "[]", "not json",
        ]
        for text in invalid {
            XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: Data(text.utf8)), text)
        }
        let long = String(repeating: "a", count: 1001)
        XCTAssertThrowsError(try RemoteCoding.decode(ClientMessage.self, from: Data(#"{"type":"text","text":"\#(long)"}"#.utf8)))
        let clamped = try RemoteCoding.decode(ClientMessage.self, from: Data(#"{"type":"touch","phase":"began","x":-1,"y":2}"#.utf8))
        XCTAssertEqual(clamped, .touch(.began, x: 0, y: 1))
    }

    func testVideoPacketsRoundTripAndRejectMalformedData() throws {
        let key = RemoteVideoPacket(key: true, width: 1170, height: 2532, timestamp: 0x1_2345_6789,
                                    parameterSets: [Data([0x67, 1, 2]), Data([0x68, 3])], nalUnits: Data([0, 0, 0, 2, 0x65, 9]))
        XCTAssertEqual(try RemoteVideoPacket.decode(key.encoded()), key)
        let delta = RemoteVideoPacket(key: false, width: 8, height: 8, timestamp: 1, parameterSets: [], nalUnits: Data([0, 0, 0, 1, 0x41]))
        XCTAssertEqual(try RemoteVideoPacket.decode(delta.encoded()), delta)

        XCTAssertThrowsError(try RemoteVideoPacket.decode(Data(key.encoded().prefix(12))))
        XCTAssertThrowsError(try RemoteVideoPacket.decode(Data([1, 0]) + Data(count: 16)), "zero size")
        XCTAssertThrowsError(try RemoteVideoPacket.decode(RemoteScreenshot(png: Data([1])).encoded()), "wrong kind")
        var badSets = Data([1, 3]) + Data([0, 0, 0, 8, 0, 0, 0, 8]) + Data(count: 8)
        badSets.append(contentsOf: [1, 0, 9, 1])
        XCTAssertThrowsError(try RemoteVideoPacket.decode(badSets), "parameter set longer than the data")

        let tagged = RemoteVideoPacket(key: true, width: 640, height: 1384, timestamp: 42,
                                       parameterSets: [Data([0x67, 1]), Data([0x68, 2])], nalUnits: Data([0, 0, 0, 1, 0x65]), stream: 7)
        XCTAssertEqual(tagged.encoded().first, RemoteVideoPacket.taggedKind)
        XCTAssertEqual(Data(tagged.encoded().dropFirst(2)), tagged.untaggedBody,
                       "A tagged packet is an untagged one with the stream after the kind")
        XCTAssertEqual(try RemoteVideoPacket.decode(tagged.encoded()), tagged)
        XCTAssertNil(try RemoteVideoPacket.decode(key.encoded()).stream)

        let audio = RemoteAudioPacket(stream: 7, config: false, timestamp: 0x1_0000_0002, payload: Data([0x21, 0x10, 5]))
        XCTAssertEqual(try RemoteAudioPacket.decode(audio.encoded()), audio)
        let config = RemoteAudioPacket(stream: 0, config: true, timestamp: 0, payload: Data([0x11, 0x90]))
        XCTAssertEqual(try RemoteAudioPacket.decode(config.encoded()), config)
        XCTAssertThrowsError(try RemoteAudioPacket.decode(Data(audio.encoded().prefix(11))), "no payload")
        XCTAssertThrowsError(try RemoteAudioPacket.decode(key.encoded()), "wrong kind")

        let screenshot = RemoteScreenshot(png: Data([0x89, 0x50]))
        XCTAssertEqual(try RemoteScreenshot.decode(screenshot.encoded()), screenshot)
        XCTAssertThrowsError(try RemoteScreenshot.decode(Data([2])))
    }

    func testPairingCodesAndKeys() throws {
        for _ in 0..<50 { XCTAssertTrue(RemotePairing.isValidCode(RemotePairing.generateCode())) }
        for code in ["123", "12345", "12a4", "１２３４", ""] { XCTAssertFalse(RemotePairing.isValidCode(code), code) }
        let key = RemotePairing.key(code: "0420", hostID: "h1")
        XCTAssertEqual(key.count, 32)
        XCTAssertEqual(key, RemotePairing.key(code: "0420", hostID: "h1"))
        XCTAssertNotEqual(key, RemotePairing.key(code: "0421", hostID: "h1"))
        XCTAssertNotEqual(key, RemotePairing.key(code: "0420", hostID: "h2"))

        let client = Curve25519.KeyAgreement.PrivateKey(), server = Curve25519.KeyAgreement.PrivateKey()
        let nonce = Data(repeating: 1, count: 32)
        let a = try RemotePairing.clientKey(privateKey: client, peerPublicKey: server.publicKey.rawRepresentation, nonce: nonce, clientID: "c")
        let b = try RemotePairing.clientKey(privateKey: server, peerPublicKey: client.publicKey.rawRepresentation, nonce: nonce, clientID: "c")
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, 32)
        XCTAssertNotEqual(a, try RemotePairing.clientKey(privateKey: server, peerPublicKey: client.publicKey.rawRepresentation, nonce: nonce, clientID: "d"))
        XCTAssertThrowsError(try RemotePairing.clientKey(privateKey: client, peerPublicKey: Data([1]), nonce: nonce, clientID: "c"))

        let proof = RemoteProof.make(key: key, nonce: nonce, clientID: "c")
        XCTAssertTrue(RemoteProof.verify(proof, key: key, nonce: nonce, clientID: "c"))
        XCTAssertFalse(RemoteProof.verify(proof, key: key, nonce: nonce, clientID: "d"))
        XCTAssertFalse(RemoteProof.verify(proof, key: RemoteTransport.randomKey(), nonce: nonce, clientID: "c"))
    }

    func testKeychainStoresReplacesAndRemovesKeys() throws {
        let keychain = RemoteKeychain(service: "test-" + UUID().uuidString)
        let account = "host-\(UUID().uuidString)"
        defer { try? keychain.removeKey(for: account) }
        XCTAssertNil(try keychain.key(for: account))
        try keychain.setKey(Data([1, 2, 3]), for: account)
        XCTAssertEqual(try keychain.key(for: account), Data([1, 2, 3]))
        try keychain.setKey(Data([4]), for: account)
        XCTAssertEqual(try keychain.key(for: account), Data([4]))
        try keychain.removeKey(for: account)
        XCTAssertNil(try keychain.key(for: account))
        try keychain.removeKey(for: account)
    }
}

private extension RemoteVideoPacket {
    /// The bytes after the kind of the same packet without a stream.
    var untaggedBody: Data {
        RemoteVideoPacket(key: key, width: width, height: height, timestamp: timestamp, parameterSets: parameterSets,
                          nalUnits: nalUnits).encoded().dropFirst().reduce(into: Data()) { $0.append($1) }
    }
}
