import CoreGraphics
import CoreVideo
import Network
import XCTest
@testable import PhoneUseKit
import PhoneUseRemote

@MainActor
private final class FakeRemoteScreen: RemoteScreen {
    let device: DeviceSummary
    var capabilities = RemoteDeviceCapabilities(buttons: ["back", "home", "app_switch"], canRotate: true, keyboard: true,
                                                keyboardUnavailableReason: nil)
    var uprightSize: (width: Int, height: Int)? = (200, 400)
    var frameRotation = DeviceOrientation.portrait
    var previewOrientation = DeviceOrientation.portrait
    var isChangingGeometry = false
    var onEvent: (@MainActor (RemoteScreenEvent) -> Void)?
    var frame: VideoFrameSource?
    var touches: [String] = []
    var keystrokes: [DeviceKeystroke] = []
    var typed: [String] = []
    var presses: [HardwareButton] = []
    var rotations: [DeviceRotationDirection] = []
    var closed = false

    init(device: DeviceSummary, frame: VideoFrameSource?) {
        self.device = device
        self.frame = frame
    }

    func latestFrame() -> VideoFrameSource? { frame }
    func touch(_ phase: TouchPhase, x: Double, y: Double) { touches.append("\(phase) \(x),\(y)") }
    func enqueueKeystroke(_ key: DeviceKeystroke) { keystrokes.append(key) }
    func typeText(_ text: String) async throws { typed.append(text) }
    func press(_ button: HardwareButton) async throws { presses.append(button) }
    func rotate(_ direction: DeviceRotationDirection) async throws { rotations.append(direction) }
    func screenshot() async throws -> CGImage {
        let context = CGContext(data: nil, width: 4, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return context.makeImage()!
    }
    func close() { closed = true }
}

@MainActor
private final class FakeBackend: RemoteDeviceBackend {
    var push: AsyncStream<[DeviceSummary]>.Continuation?
    var screens: [FakeRemoteScreen] = []
    var frame: VideoFrameSource?
    var opens: [String] = []

    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        let (stream, continuation) = AsyncStream<[DeviceSummary]>.makeStream()
        push = continuation
        return stream
    }

    func open(_ device: DeviceSummary) async throws -> any RemoteScreen {
        opens.append(device.id)
        let screen = FakeRemoteScreen(device: device, frame: frame)
        screens.append(screen)
        return screen
    }
}

@MainActor
private final class Received {
    var events: [RemoteSession.Event] = []
    var messages: [ServerMessage] { events.compactMap { if case .message(let m) = $0 { m } else { nil } } }
    var videos: [RemoteVideoPacket] { events.compactMap { if case .video(let v) = $0 { v } else { nil } } }
    var screenshots: [RemoteScreenshot] { events.compactMap { if case .screenshot(let s) = $0 { s } else { nil } } }
}

@MainActor
final class RemoteGatewayTests: XCTestCase {
    private var server: RemoteServer?
    private var session: RemoteSession?

    override func tearDown() async throws {
        session?.close()
        server?.stop()
        try await super.tearDown()
    }

    private func device(_ id: String, platform: String = "android", state: String = "ready",
                        connection: String = "usb") throws -> DeviceSummary {
        let data = try JSONSerialization.data(withJSONObject: [
            "udid": id, "platform": platform, "connection": connection, "name": "Device \(id)",
            "productVersion": "15", "state": state, "session": "closed",
        ])
        return try JSONDecoder().decode(DeviceSummary.self, from: data)
    }

    private func pixels(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), 120, CVPixelBufferGetBytesPerRow(pixels) * height)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    private func waitUntil(_ what: String = "condition", _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for \(what)")
        throw CancellationError()
    }

    /// A gateway behind a real TLS listener, and a paired client connected to it.
    private func connect(backend: FakeBackend) async throws -> (RemoteGateway, RemoteSession, Received) {
        let key = RemoteTransport.randomKey()
        let identity = RemoteClientIdentity(clientID: "client-\(UUID().uuidString.prefix(8))", clientName: "Test iPhone")
        let server = RemoteServer(hostID: "host-1", hostName: "Test Mac",
                                  clients: [RemoteClientRecord(id: identity.clientID, name: "Test iPhone", key: key)],
                                  advertise: false, addresses: { ["127.0.0.1"] })
        self.server = server
        let gateway = RemoteGateway(server: server, backend: backend)
        try await server.start()
        let port = try XCTUnwrap(server.port)
        let host = RemoteHost(hostID: "host-1", hostName: "Test Mac", port: port, addresses: ["127.0.0.1"])
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity,
                                                     endpoints: RemoteClient.endpoints(port: port, addresses: ["127.0.0.1"]))
        self.session = session
        let received = Received()
        Task { @MainActor in
            do { for try await event in session.events { received.events.append(event) } } catch {}
        }
        return (gateway, session, received)
    }

    func testClientListsOpensStreamsAndControlsADevice() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 64, height: 128))
        let (gateway, session, received) = try await connect(backend: backend)
        let android = try device("android-1")
        let snapshot = try device("snap-1", platform: "ios", state: "disconnected", connection: "snapshot")

        try await session.send(.subscribeDevices)
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([android, snapshot])
        try await waitUntil("device list") { !received.messages.isEmpty }
        guard case .devices(let listed) = received.messages.first else { return XCTFail("expected devices") }
        XCTAssertEqual(listed.map(\.id), ["android-1"], "hibernated simulators are left out")
        XCTAssertEqual(listed.first?.platform, .android)

        try await session.send(.open(deviceID: "android-1"))
        try await waitUntil("opened") { received.messages.contains { if case .opened = $0 { true } else { false } } }
        XCTAssertTrue(received.messages.contains(.opened(deviceID: "android-1", width: 200, height: 400,
                                                         capabilities: backend.screens[0].capabilities)))
        XCTAssertEqual(gateway.activity.map(\.deviceID), ["android-1"])

        // The first frame is a key frame with its parameter sets; an unchanged screen sends nothing more.
        try await waitUntil("video") { !received.videos.isEmpty }
        let first = try XCTUnwrap(received.videos.first)
        XCTAssertTrue(first.key)
        XCTAssertEqual(first.parameterSets.count, 2)
        XCTAssertEqual([first.width, first.height], [64, 128])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(received.videos.count, 1)

        // A turned stream arrives upright; touches map back to native coordinates.
        let screen = backend.screens[0]
        screen.frameRotation = .landscapeRight
        screen.previewOrientation = .landscapeRight
        try await waitUntil("rotated video") { received.videos.count == 2 }
        XCTAssertEqual([received.videos[1].width, received.videos[1].height], [128, 64])
        try await session.send(.touch(.began, x: 0.25, y: 0.5))
        try await session.send(.touch(.moved, x: 0.5, y: 0.5))
        try await waitUntil("touches") { screen.touches.count == 2 }
        XCTAssertEqual(screen.touches, ["began 0.5,0.75", "moved 0.5,0.5"])

        try await session.send(.press(button: "home"))
        try await session.send(.press(button: "siri"))
        try await session.send(.text("hi"))
        try await session.send(.text("你好"))
        try await session.send(.key(.enter))
        try await session.send(.rotate(.right))
        try await session.send(.screenshot)
        try await waitUntil("input") { !screen.rotations.isEmpty && !received.screenshots.isEmpty }
        XCTAssertEqual(screen.presses, [.home])
        XCTAssertTrue(received.messages.contains(.notice("不支持的按键：siri")))
        XCTAssertEqual(screen.keystrokes, [DeviceKeystroke(character: "h"), DeviceKeystroke(character: "i"),
                                           DeviceKeystroke(.enter)].compactMap { $0 })
        XCTAssertEqual(screen.typed, ["你好"])
        XCTAssertEqual(screen.rotations, [.right])
        XCTAssertEqual(screen.touches.last, "ended 0.5,0.5", "rotating lifts the held finger first")
        XCTAssertEqual(try XCTUnwrap(received.screenshots.first).png.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))

        // A device that drops off the list closes for the client.
        backend.push?.yield([])
        try await waitUntil("closed") { screen.closed }
        try await waitUntil("closed message") {
            received.messages.contains { if case .closed("android-1", _) = $0 { true } else { false } }
        }
        XCTAssertEqual(gateway.activity.map(\.deviceID), [nil])
    }

    func testDisconnectingReleasesTheDeviceAndRemovalEndsTheSession() async throws {
        let backend = FakeBackend()
        let (gateway, session, received) = try await connect(backend: backend)
        try await session.send(.open(deviceID: "android-1"))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("android-1")])
        try await waitUntil("opened") { backend.screens.count == 1 }
        try await session.send(.touch(.began, x: 0.1, y: 0.2))
        try await waitUntil("touch") { backend.screens[0].touches.count == 1 }

        server?.removeClient(try XCTUnwrap(gateway.activity.first?.clientID))
        try await waitUntil("session end") { gateway.activity.isEmpty }
        XCTAssertTrue(backend.screens[0].closed)
        XCTAssertEqual(backend.screens[0].touches.last, "ended 0.1,0.2", "a held finger is lifted")
        try await waitUntil("fatal error") {
            received.messages.contains { if case .error(_, fatal: true) = $0 { true } else { false } }
        }
    }
}
