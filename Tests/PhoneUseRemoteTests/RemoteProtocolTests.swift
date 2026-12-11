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
            .rotate(.left), .screenshot, .keyframe,
        ]
        for message in client {
            XCTAssertEqual(try RemoteCoding.decode(ClientMessage.self, from: RemoteCoding.encode(message)), message)
        }
        let device = RemoteDevice(id: "d", name: "Pixel", platform: .android, connection: "usb", state: "ready",
                                  productType: "Pixel 8", osVersion: "15", error: nil)
        let capabilities = RemoteDeviceCapabilities(buttons: ["home", "back"], canRotate: true, keyboard: false,
                                                    keyboardUnavailableReason: "需要 iOS 27")
        let server: [ServerMessage] = [
            .challenge(nonce: Data([9]), hostID: "h", hostName: "Mac", protocolVersion: 1), .welcome(hostName: "Mac"),
            .welcome(hostName: "Mac", port: 50123, addresses: ["10.0.0.2", "100.64.0.5"]),
            .paired(hostID: "h", hostName: "Mac", publicKey: Data([4]), port: 1234, addresses: ["10.0.0.2"]),
            .devices([device]), .opened(deviceID: "d", width: 1080, height: 2400, capabilities: capabilities),
            .closed(deviceID: "d", reason: nil), .notice("n"), .error("e", fatal: true),
        ]
        for message in server {
            XCTAssertEqual(try RemoteCoding.decode(ServerMessage.self, from: RemoteCoding.encode(message)), message)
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
