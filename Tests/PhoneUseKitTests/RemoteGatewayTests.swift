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
    var wakes = 0
    var onEvent: (@MainActor (RemoteScreenEvent) -> Void)?
    var frame: VideoFrameSource?
    var touches: [String] = []
    var keystrokes: [DeviceKeystroke] = []
    var typed: [String] = []
    var clipboard = "复制的文字"
    var presses: [HardwareButton] = []
    var rotations: [DeviceRotationDirection] = []
    var closed = false
    /// The sound a listener hears, and whether that listener went away.
    var sound: AsyncThrowingStream<DeviceAudioPacket, Error>.Continuation?
    var soundListeners = 0
    var soundEnded = 0

    init(device: DeviceSummary, frame: VideoFrameSource?) {
        self.device = device
        self.frame = frame
    }

    func latestFrame() -> VideoFrameSource? { frame }
    func touch(_ phase: TouchPhase, x: Double, y: Double) { touches.append("\(phase) \(x),\(y)") }
    func enqueueKeystroke(_ key: DeviceKeystroke) { keystrokes.append(key) }
    func typeText(_ text: String) async throws { typed.append(text) }
    func clipboardText() async throws -> String { clipboard }
    func press(_ button: HardwareButton) async throws { presses.append(button) }
    func wake() async throws { wakes += 1 }
    func rotate(_ direction: DeviceRotationDirection) async throws { rotations.append(direction) }
    func screenshot() async throws -> CGImage {
        let context = CGContext(data: nil, width: 4, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return context.makeImage()!
    }
    func audio() -> AsyncThrowingStream<DeviceAudioPacket, Error> {
        let (stream, continuation) = AsyncThrowingStream<DeviceAudioPacket, Error>.makeStream()
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.soundEnded += 1 } }
        sound = continuation
        soundListeners += 1
        return stream
    }
    func close() { closed = true }
}

@MainActor
private final class FakeBackend: RemoteDeviceBackend {
    var push: AsyncStream<[DeviceSummary]>.Continuation?
    var screens: [FakeRemoteScreen] = []
    var frame: VideoFrameSource?
    /// Devices that take `wake`.
    var wakeable: Set<String> = []
    /// What each device's screen shows, and the devices read so far.
    var screenStates: [String: DeviceScreenState] = [:]
    var screenReads: [String] = []
    var opens: [String] = []
    var starts: [String] = []
    /// What discovery reports once a start finishes, and the identifier the device then runs under.
    var started: (list: [DeviceSummary], readyID: String)?

    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        let (stream, continuation) = AsyncStream<[DeviceSummary]>.makeStream()
        push = continuation
        return stream
    }

    func open(_ device: DeviceSummary) async throws -> any RemoteScreen {
        opens.append(device.id)
        let screen = FakeRemoteScreen(device: device, frame: frame)
        if wakeable.contains(device.id) {
            screen.capabilities = RemoteDeviceCapabilities(buttons: ["back", "home"], canRotate: true, keyboard: true,
                                                           keyboardUnavailableReason: nil, wake: true)
        }
        screens.append(screen)
        return screen
    }

    func screenState(of device: DeviceSummary) async -> DeviceScreenState? {
        screenReads.append(device.id)
        return screenStates[device.id]
    }

    func start(_ device: DeviceSummary) async throws -> String {
        starts.append(device.id)
        guard let started else { throw DeviceHubError.serviceFailed("boot failed") }
        push?.yield(started.list)
        return started.readyID
    }
}

@MainActor
private final class Received {
    var events: [RemoteSession.Event] = []
    var messages: [ServerMessage] { events.compactMap { if case .message(let m) = $0 { m } else { nil } } }
    var videos: [RemoteVideoPacket] { events.compactMap { if case .video(let v) = $0 { v } else { nil } } }
    var screenshots: [RemoteScreenshot] { events.compactMap { if case .screenshot(let s) = $0 { s } else { nil } } }
    var sounds: [RemoteAudioPacket] { events.compactMap { if case .audio(let a) = $0 { a } else { nil } } }
    /// Streams of opened devices, by device.
    var streams: [String: Int?] {
        var streams: [String: Int?] = [:]
        for case let .opened(deviceID, _, _, _, stream) in messages { streams[deviceID] = stream }
        return streams
    }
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
                        connection: String = "usb", simulatorState: String? = nil) throws -> DeviceSummary {
        var fields: [String: Any] = [
            "udid": id, "platform": platform, "connection": connection, "name": "Device \(id)",
            "productVersion": "15", "state": state, "session": "closed",
        ]
        if let simulatorState { fields["simulatorState"] = simulatorState }
        return try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: fields))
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
    private func connect(backend: FakeBackend,
                         screenStateInterval: Duration = .seconds(1)) async throws -> (RemoteGateway, RemoteSession, Received) {
        let key = RemoteTransport.randomKey()
        let identity = RemoteClientIdentity(clientID: "client-\(UUID().uuidString.prefix(8))", clientName: "Test iPhone")
        let server = RemoteServer(hostID: "host-1", hostName: "Test Mac",
                                  clients: [RemoteClientRecord(id: identity.clientID, name: "Test iPhone", key: key)],
                                  advertise: false, addresses: { ["127.0.0.1"] })
        self.server = server
        let gateway = RemoteGateway(server: server, backend: backend, screenStateInterval: screenStateInterval)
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
        XCTAssertEqual(listed.map(\.id), ["android-1", "snap-1"])
        XCTAssertEqual(listed.map(\.canStart), [false, true], "a hibernated simulator can be resumed remotely")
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
        try await session.send(.ping(sentAt: 42_000))
        try await waitUntil("input") {
            !screen.rotations.isEmpty && !received.screenshots.isEmpty
                && received.messages.contains { if case .pong(42_000, _) = $0 { true } else { false } }
        }
        if case .pong(_, let encodeMs) = received.messages.first(where: { if case .pong(42_000, _) = $0 { true } else { false } }) {
            XCTAssertNotNil(encodeMs)
        } else {
            XCTFail("expected pong")
        }
        XCTAssertEqual(screen.presses, [.home])
        XCTAssertTrue(received.messages.contains(.notice("Unsupported button: siri")))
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

    func testClientStartsSimulatorsAndWaitsUntilTheyAreReady() async throws {
        let backend = FakeBackend()
        let (gateway, session, received) = try await connect(backend: backend)
        gateway.readyTimeout = .milliseconds(300)
        let shutDown = try device("simulator:A", platform: "ios", state: "disconnected", connection: "simulator",
                                  simulatorState: "Shutdown")
        let snapshot = try device("snapshot:S", platform: "ios", state: "disconnected", connection: "snapshot")
        let unplugged = try device("android-2", state: "disconnected")
        let android = try device("android-1")

        try await session.send(.subscribeDevices)
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([android, shutDown, snapshot, unplugged])
        try await waitUntil("device list") { !received.messages.isEmpty }
        guard case .devices(let listed) = received.messages.first else { return XCTFail("expected devices") }
        XCTAssertEqual(listed.filter(\.canStart).map(\.id), ["simulator:A", "snapshot:S"])

        // An Android emulator that is not running starts under its adb serial.
        let avd = try device("avd:Pixel_8_API_35", state: "disconnected", connection: "emulator", simulatorState: "Shutdown")
        XCTAssertEqual(RemoteDevice(avd).canStart, true)
        XCTAssertTrue(RemoteDevice(avd).isVirtual)

        // A booted simulator is reported only once discovery lists it as ready.
        backend.started = ([android, try device("simulator:A", platform: "ios", connection: "simulator",
                                                simulatorState: "Booted"), snapshot, unplugged], "simulator:A")
        try await session.send(.start(deviceID: "simulator:A"))
        try await waitUntil("started") { received.messages.contains(.started(deviceID: "simulator:A", readyID: "simulator:A")) }

        // A resumed snapshot runs as a new simulator.
        let resumed = try device("simulator:B", platform: "ios", connection: "simulator", simulatorState: "Booted")
        backend.started = ([android, resumed, unplugged], "simulator:B")
        try await session.send(.start(deviceID: "snapshot:S"))
        try await waitUntil("resumed") { received.messages.contains(.started(deviceID: "snapshot:S", readyID: "simulator:B")) }
        XCTAssertEqual(backend.starts, ["simulator:A", "snapshot:S"])

        // A ready device needs no boot; hardware and failed boots are refused.
        try await session.send(.start(deviceID: "android-1"))
        try await session.send(.start(deviceID: "android-2"))
        try await waitUntil("answers") {
            received.messages.contains(.started(deviceID: "android-1", readyID: "android-1"))
                && received.messages.contains { if case .startFailed("android-2", _) = $0 { true } else { false } }
        }
        backend.push?.yield([android, shutDown, unplugged])
        backend.started = nil
        try await waitUntil("list") { gateway.listedDevices?.count == 3 }
        try await session.send(.start(deviceID: "simulator:A"))
        try await waitUntil("failure") {
            received.messages.contains { if case .startFailed("simulator:A", let reason) = $0 { reason.contains("boot failed") } else { false } }
        }
        // A boot that never shows up as ready times out instead of leaving the client waiting.
        backend.started = ([android, shutDown, unplugged], "simulator:A")
        try await session.send(.start(deviceID: "simulator:A"))
        try await waitUntil("timeout") {
            received.messages.contains { if case .startFailed("simulator:A", let reason) = $0 { reason.contains("has not recognized it yet") } else { false } }
        }
        XCTAssertEqual(backend.starts, ["simulator:A", "snapshot:S", "simulator:A", "simulator:A"])
    }

    func testClientPastesIntoAndCopiesFromTheOpenDevice() async throws {
        let backend = FakeBackend()
        let (_, session, received) = try await connect(backend: backend)
        try await session.send(.readClipboard)
        try await session.send(.open(deviceID: "android-1"))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("android-1")])
        try await waitUntil("opened") { backend.screens.count == 1 }
        let screen = backend.screens[0]

        try await session.send(.paste("第一行\nsecond line"))
        try await session.send(.readClipboard)
        try await waitUntil("clipboard") { received.messages.contains { if case .clipboard = $0 { true } else { false } } }
        XCTAssertEqual(screen.typed, ["第一行\nsecond line"], "pasted text goes through the device clipboard as one paste")
        XCTAssertEqual(received.messages.filter { if case .clipboard = $0 { true } else { false } },
                       [.clipboard(deviceID: "android-1", text: "复制的文字")], "nothing is read before a device is open")

        screen.clipboard = String(repeating: "长", count: remoteClipboardLimit + 50)
        try await session.send(.readClipboard)
        try await waitUntil("long clipboard") {
            received.messages.contains { if case .clipboard(_, let text) = $0 { text.count == remoteClipboardLimit } else { false } }
        }
    }

    func testClientsSeeWhichAgentOperatesEachDevice() async throws {
        let backend = FakeBackend()
        let (gateway, session, received) = try await connect(backend: backend)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let claude = DeviceOccupant(holderID: "agent-1", name: "Claude Code", detail: "phone-use", since: start,
                                    lastActive: start, brand: .init(background: 0xC15F3C, mark: .claude))
        // Set before any client subscribes, as the app does when remote access turns on.
        gateway.setOccupants(["android-1": claude])

        try await session.send(.subscribeDevices)
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("android-1"), try device("android-2")])
        try await waitUntil("device list") { !received.messages.isEmpty }
        guard case .devices(let listed) = received.messages.last else { return XCTFail("expected devices") }
        XCTAssertEqual(listed.map(\.occupant?.name), ["Claude Code", nil])
        let occupant = try XCTUnwrap(listed[0].occupant)
        XCTAssertTrue(occupant.isOperating, "a running call has no expiry")
        XCTAssertEqual(occupant.detail, "phone-use")
        XCTAssertEqual(occupant.brand?.mark, "claude")
        XCTAssertEqual(occupant.brand?.background, 0xC15F3C)
        XCTAssertEqual(occupant.brand?.darkForeground, 0xFFFFFF)

        // The call finishes: the list goes out again with the idle claim.
        let finished = start.addingTimeInterval(4)
        gateway.setOccupants(["android-1": DeviceOccupant(
            holderID: "agent-1", name: "Claude Code", detail: "phone-use", since: start, lastActive: finished,
            expires: finished.addingTimeInterval(300), brand: claude.brand)])
        try await waitUntil("idle agent") { received.messages.count == 2 }
        guard case .devices(let idle) = received.messages.last else { return XCTFail("expected devices") }
        XCTAssertEqual(idle[0].occupant?.isOperating, false)
        XCTAssertEqual(idle[0].occupant?.lastActive, finished)
        XCTAssertEqual(idle[0].occupant?.expires, finished.addingTimeInterval(300))

        // Unchanged claims send nothing; a released one clears the device.
        gateway.setOccupants(["android-1": DeviceOccupant(
            holderID: "agent-1", name: "Claude Code", detail: "phone-use", since: start, lastActive: finished,
            expires: finished.addingTimeInterval(300), brand: claude.brand)])
        gateway.setOccupants([:])
        try await waitUntil("released agent") { received.messages.count >= 3 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(received.messages.count, 3)
        guard case .devices(let released) = received.messages.last else { return XCTFail("expected devices") }
        XCTAssertEqual(released.map(\.occupant), [nil, nil])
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

    func testClientShowsDevicesTogetherAndControlsTheFocusedOne() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 64, height: 128))
        let (gateway, session, received) = try await connect(backend: backend)
        XCTAssertEqual(session.features, [RemoteFeature.multiview, RemoteFeature.audio, RemoteFeature.thumbnails])
        try await session.send(.subscribeDevices)
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b"), try device("c")])

        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("both opened") { received.streams.count == 2 }
        let streams = received.streams.compactMapValues { $0 }
        XCTAssertEqual(Set(streams.keys), ["a", "b"], "devices shown together carry a stream each")
        XCTAssertNotEqual(streams["a"], streams["b"])
        XCTAssertEqual(gateway.activity.map(\.deviceIDs), [["a", "b"]])
        try await waitUntil("video of both") {
            Set(received.videos.compactMap(\.stream).map(Int.init)) == Set(streams.values)
        }
        XCTAssertTrue(received.videos.allSatisfy { $0.stream != nil }, "no untagged video while showing several")
        XCTAssertEqual(received.videos.first.map { [$0.width, $0.height] }, [64, 128])

        // Input goes to the first device until the client focuses another, which lifts a held finger.
        let a = try XCTUnwrap(backend.screens.first { $0.device.id == "a" })
        let b = try XCTUnwrap(backend.screens.first { $0.device.id == "b" })
        try await session.send(.touch(.began, x: 0.5, y: 0.5))
        try await session.send(.focus(deviceID: "b"))
        try await session.send(.touch(.moved, x: 0.25, y: 0.25))
        try await session.send(.press(button: "home"))
        try await waitUntil("press") { b.presses == [.home] }
        XCTAssertEqual(a.touches, ["began 0.5,0.5", "ended 0.5,0.5"])
        XCTAssertTrue(b.touches.isEmpty, "a finger that went down on one device does not move on another")
        XCTAssertTrue(a.presses.isEmpty)

        // A new set keeps the device still shown, closes the one left out and opens the new one.
        try await session.send(.show(deviceIDs: ["b", "c"]))
        try await waitUntil("c opened") { received.streams["c"] != nil }
        XCTAssertTrue(a.closed)
        XCTAssertFalse(b.closed)
        XCTAssertEqual(backend.opens.sorted(), ["a", "b", "c"])
        XCTAssertFalse(received.messages.contains { if case .closed("a", _) = $0 { true } else { false } },
                       "the client left it out itself")
        XCTAssertEqual(gateway.activity.map(\.deviceIDs), [["b", "c"]])
        try await session.send(.press(button: "back"))
        try await waitUntil("focus kept") { b.presses == [.home, .back] }

        // The Mac taking one device back closes only that one.
        gateway.closeDevice("c", reason: "Mac 正在使用")
        try await waitUntil("c closed") { received.messages.contains(.closed(deviceID: "c", reason: "Mac 正在使用")) }
        XCTAssertEqual(gateway.activity.map(\.deviceIDs), [["b"]])

        try await session.send(.close)
        try await waitUntil("all closed") { b.closed && backend.screens.allSatisfy(\.closed) }
        XCTAssertEqual(gateway.activity.map(\.deviceIDs), [[]])
    }

    func testDevicesDrawnSmallSendSmallVideoAndLeaveTheLinkToTheLargeOne() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 1440, height: 2880))
        let (_, session, received) = try await connect(backend: backend)
        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b")])
        try await waitUntil("both opened") { received.streams.count == 2 }
        let a = try XCTUnwrap(received.streams["a"] ?? nil), b = try XCTUnwrap(received.streams["b"] ?? nil)
        func size(_ stream: Int) -> [Int]? {
            received.videos.last { $0.stream.map(Int.init) == stream }.map { [$0.width, $0.height] }
        }
        try await waitUntil("two sharing the screen") { size(a) == [640, 1280] && size(b) == [640, 1280] }

        try await session.send(.thumbnails(deviceIDs: ["b"]))
        try await waitUntil("b small, a as if alone") { size(b) == [360, 720] && size(a) == [960, 1920] }

        try await session.send(.thumbnails(deviceIDs: []))
        try await waitUntil("both large again") { size(a) == [640, 1280] && size(b) == [640, 1280] }
    }

    /// The stage with previews: one device large, any number small, and the large one swapped
    /// without opening any device again.
    func testOneLargeDeviceAmongPreviewsKeepsTheLinkAndSwapsWithoutReopening() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 1440, height: 2880))
        let (_, session, received) = try await connect(backend: backend)
        // Announced first, the previews start small.
        try await session.send(.thumbnails(deviceIDs: ["b", "c"]))
        try await session.send(.show(deviceIDs: ["a", "b", "c"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b"), try device("c")])
        try await waitUntil("all opened") { received.streams.count == 3 }
        let a = try XCTUnwrap(received.streams["a"] ?? nil), b = try XCTUnwrap(received.streams["b"] ?? nil)
        let c = try XCTUnwrap(received.streams["c"] ?? nil)
        func size(_ stream: Int) -> [Int]? {
            received.videos.last { $0.stream.map(Int.init) == stream }.map { [$0.width, $0.height] }
        }
        try await waitUntil("a large, b and c small") {
            size(a) == [960, 1920] && size(b) == [360, 720] && size(c) == [360, 720]
        }

        try await session.send(.focus(deviceID: "c"))
        try await session.send(.thumbnails(deviceIDs: ["a", "b"]))
        try await waitUntil("c large, a and b small") {
            size(c) == [960, 1920] && size(a) == [360, 720] && size(b) == [360, 720]
        }
        XCTAssertEqual(backend.screens.count, 3, "Swapping the large device opens none again")
        XCTAssertFalse(backend.screens.contains(where: \.closed))
    }

    func testOpeningOneDeviceReplacesThoseShownTogether() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 64, height: 128))
        let (gateway, session, received) = try await connect(backend: backend)
        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b")])
        try await waitUntil("both opened") { received.streams.count == 2 }

        try await session.send(.open(deviceID: "a"))
        try await waitUntil("a reopened alone") { backend.screens.count == 3 && backend.screens[0...1].allSatisfy(\.closed) }
        try await waitUntil("untagged video") { received.videos.last?.stream == nil }
        XCTAssertEqual(gateway.activity.map(\.deviceIDs), [["a"]])
        XCTAssertEqual(received.streams["a"], .some(nil), "a device opened alone carries no stream")
    }

    /// While a client is connected, the Mac lists whether each ready Android device's display is
    /// off and its lock screen up, and other devices' only while a client shows them. A client
    /// wakes a device that takes `wake`, and the list follows soon after, not at the next read.
    func testDeviceListsSayWhichDisplaysAreOffOrLockedAndFollowAWake() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 64, height: 128))
        backend.wakeable = ["a"]
        backend.screenStates = ["a": DeviceScreenState(lock: .locked, displayOn: false),
                                "b": DeviceScreenState(lock: .unlocked, displayOn: true),
                                "i": DeviceScreenState(lock: .locked)]
        // Only the reads the test asks for, and the one a wake asks for.
        let (gateway, session, received) = try await connect(backend: backend, screenStateInterval: .seconds(3600))
        try await session.send(.subscribeDevices)
        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b"), try device("c", state: "unauthorized"),
                             try device("i", platform: "ios")])
        try await waitUntil("both opened") { received.streams.count == 2 }
        func listed(_ id: String) -> RemoteDevice? {
            for case .devices(let list) in received.messages.reversed() { return list.first { $0.id == id } }
            return nil
        }
        XCTAssertNil(listed("a")?.screenOff, "nothing is said before the first read")

        await gateway.readScreenStates()
        try await waitUntil("states listed") { listed("a")?.screenOff == true }
        XCTAssertEqual(listed("a")?.locked, true)
        XCTAssertEqual(listed("b")?.screenOff, false)
        XCTAssertEqual(listed("b")?.locked, false)
        XCTAssertEqual(Set(backend.screenReads), ["a", "b"], "not a device that is not ready, nor one nobody shows")
        XCTAssertNil(listed("i")?.locked)
        for case let .opened(deviceID, _, _, capabilities, _) in received.messages {
            XCTAssertEqual(capabilities.wake, deviceID == "a")
        }

        // The device's display comes on with the wake; its lock screen stays up.
        backend.screenStates["a"] = DeviceScreenState(lock: .locked, displayOn: true)
        try await session.send(.focus(deviceID: "a"))
        try await session.send(.wake)
        let a = try XCTUnwrap(backend.screens.first { $0.device.id == "a" })
        try await waitUntil("woken") { a.wakes == 1 }
        try await waitUntil("listed again after the wake") { listed("a")?.screenOff == false }
        XCTAssertEqual(listed("a")?.locked, true)

        try await session.send(.focus(deviceID: "b"))
        try await session.send(.wake)
        try await waitUntil("refused") { received.messages.contains(.notice("This device's screen cannot be woken remotely")) }
        XCTAssertEqual(backend.screens.first { $0.device.id == "b" }?.wakes, 0)
    }

    /// A client reopens a shown device whose picture did not arrive. `show` keeps the devices it
    /// lists and answers nothing for them, so the client leaves the device out first; showing the
    /// same devices again alone would leave it waiting for `opened` forever.
    func testReopeningAShownDeviceLeavesItOutAndKeepsTheOthers() async throws {
        let backend = FakeBackend()
        backend.frame = .pixels(try pixels(width: 64, height: 128))
        let (_, session, received) = try await connect(backend: backend)
        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a"), try device("b")])
        try await waitUntil("both opened") { received.streams.count == 2 }
        func opened(_ id: String) -> [Int?] {
            received.messages.compactMap { if case let .opened(id2, _, _, _, stream) = $0, id2 == id { stream } else { nil } }
        }

        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await session.send(.ping(sentAt: 7))
        try await waitUntil("pong") { received.messages.contains { if case .pong(7, _) = $0 { true } else { false } } }
        XCTAssertEqual(opened("a").count, 1, "showing the same devices again opens none of them anew")
        XCTAssertEqual(backend.opens.sorted(), ["a", "b"])

        try await session.send(.show(deviceIDs: ["b"]))
        try await session.send(.show(deviceIDs: ["a", "b"]))
        try await waitUntil("a opened anew") { opened("a").count == 2 }
        let stream = try XCTUnwrap(opened("a").last ?? nil)
        XCTAssertNotEqual(opened("a").first, opened("a").last, "the reopened device gets a new stream")
        try await waitUntil("a key frame on the new stream") {
            received.videos.contains { $0.stream.map(Int.init) == stream && $0.key }
        }
        XCTAssertEqual(backend.opens.sorted(), ["a", "a", "b"])
        let screens = backend.screens.filter { $0.device.id == "a" }
        XCTAssertEqual(screens.map(\.closed), [true, false])
        XCTAssertFalse(try XCTUnwrap(backend.screens.first { $0.device.id == "b" }).closed, "the other device goes on")
        XCTAssertEqual(opened("b").count, 1)
    }

    func testClientHearsOneShownDevice() async throws {
        let backend = FakeBackend()
        let (_, session, received) = try await connect(backend: backend)
        try await session.send(.show(deviceIDs: ["a"]))
        try await waitUntil("discovery") { backend.push != nil }
        backend.push?.yield([try device("a")])
        try await waitUntil("opened") { received.streams["a"] != nil }
        let stream = try XCTUnwrap(received.streams["a"] ?? nil)
        let screen = backend.screens[0]
        screen.capabilities = RemoteDeviceCapabilities(buttons: [], canRotate: false, keyboard: true,
                                                       keyboardUnavailableReason: nil, audio: true)

        try await session.send(.audio(deviceID: "elsewhere"))
        try await waitUntil("refused") {
            received.messages.contains { if case .audio("elsewhere", false, .some) = $0 { true } else { false } }
        }

        try await session.send(.audio(deviceID: "a"))
        try await waitUntil("listening") { screen.sound != nil }
        let config = DeviceAudioPacket(isConfiguration: true, presentationTime: 0, data: Data([0x11, 0x90]))
        screen.sound?.yield(config)
        screen.sound?.yield(DeviceAudioPacket(isConfiguration: false, presentationTime: 1_000, data: Data([1, 2, 3])))
        screen.sound?.yield(DeviceAudioPacket(isConfiguration: false, presentationTime: 22_333, data: Data([4])))
        try await waitUntil("sound") { received.sounds.count == 3 }
        XCTAssertTrue(received.messages.contains(.audio(deviceID: "a", playing: true, reason: nil)))
        XCTAssertEqual(received.sounds.map(\.stream), Array(repeating: UInt8(stream), count: 3))
        XCTAssertEqual(received.sounds.map(\.config), [true, false, false])
        XCTAssertEqual(received.sounds.map(\.payload), [Data([0x11, 0x90]), Data([1, 2, 3]), Data([4])])
        XCTAssertEqual(received.sounds[2].timestamp - received.sounds[1].timestamp, 21_333,
                       "device timing carries over onto the video clock")

        try await session.send(.audio(deviceID: nil))
        try await waitUntil("stopped listening") { screen.soundEnded == 1 }

        // Capture that fails says why.
        try await session.send(.audio(deviceID: "a"))
        try await waitUntil("listening again") { screen.soundListeners == 2 }
        screen.sound?.finish(throwing: DeviceHubError.daemon(code: "androidAudioUnsupported", message: "Android 10"))
        try await waitUntil("failure") {
            received.messages.contains(.audio(deviceID: "a", playing: false, reason: "Forwarding sound requires Android 11 or later"))
        }

        // Closing the device stops its sound.
        try await session.send(.audio(deviceID: "a"))
        try await waitUntil("listening a third time") { screen.soundListeners == 3 }
        try await session.send(.show(deviceIDs: []))
        try await waitUntil("closed with its sound") { screen.closed && screen.soundEnded == 3 }
    }
}
