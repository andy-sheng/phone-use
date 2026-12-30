import CoreGraphics
import CoreVideo
import QuartzCore
import XCTest
@testable import PhoneUseKit

@MainActor
private final class FakeStream: ScreenStream {
    let kind: ScreenStreamKind
    let layer = CALayer()
    let recoveryPolicy: ScreenStreamRecoveryPolicy
    var statusMessage: String? { nil }
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    let canRecord: Bool
    var presentsInterfaceOrientation: Bool { false }
    var sendsFramesContinuously: Bool { false }
    private(set) var stopped = false
    private(set) var pixelCopies = 0
    let name: String

    init(_ name: String, kind: ScreenStreamKind = .scrcpy, recoveryPolicy: ScreenStreamRecoveryPolicy = .none,
         canRecord: Bool = false) {
        self.name = name
        self.kind = kind
        self.recoveryPolicy = recoveryPolicy
        self.canRecord = canRecord
    }

    func startRecording(to destination: URL) throws -> any ScreenRecordingSession {
        guard canRecord else { throw DeviceHubError.connectionClosed }
        return try StreamRecording(destination: destination)
    }
    func start() async throws {}
    func stop() { stopped = true }
    func copyPixelBuffer() -> CVPixelBuffer? { pixelCopies += 1; return nil }
}

private final class FakeSession: ScreenFeedSession, @unchecked Sendable {
    let device: DeviceSummary
    var display = DisplayInfo(pixelWidth: 1080, pixelHeight: 2400, pointScale: 3)
    var previewOrientation = DeviceOrientation.portrait
    var frameOrientation: DeviceOrientation? = .portrait
    var screenCutouts: [CGRect] = []
    var showsInnerPanel = false
    var canRotate = true
    var canFold = false
    var onTouchError: (@Sendable (String) -> Void)?
    var log: (String) -> Void
    var makeStream: @MainActor (Bool) -> any ScreenStream
    var makeVideo: @MainActor (Bool) -> (any ScreenStream)? = { _ in nil }
    var restore: () async -> Void = {}

    init(device: DeviceSummary, log: @escaping (String) -> Void, makeStream: @escaping @MainActor (Bool) -> any ScreenStream) {
        self.device = device
        self.log = log
        self.makeStream = makeStream
    }

    func preparePreviewRotation() async { log("probe") }
    func refreshPhysicalDisplay() async -> Bool { false }
    func refreshPreviewOrientation() async -> Bool { false }
    func rotate(_ direction: DeviceRotationDirection) async throws {
        log("rotate \(direction.rawValue)")
        frameOrientation = direction == .right ? .landscapeRight : .landscapeLeft
        previewOrientation = frameOrientation!
    }
    func setPosture(_ posture: SimulatorPosture) async throws { log("posture") }
    var canResizeScreen = true
    var screenSize: DeviceScreenSize?
    var showsResizableScene = false
    func setScreenSize(_ size: DeviceScreenSize?) async throws {
        log("size " + (size.map { "\($0.width)x\($0.height)" } ?? "reset"))
        screenSize = size
        showsResizableScene = size != nil && device.isSimulator
        display = size.map { DisplayInfo(pixelWidth: Double($0.width * 3), pixelHeight: Double($0.height * 3), pointScale: 3) }
            ?? DisplayInfo(pixelWidth: 1080, pixelHeight: 2400, pointScale: 3)
    }
    var canTurnOffDisplay = true
    func setDisplayPanelOff(_ off: Bool) async throws -> Bool {
        log("display \(off ? "off" : "on")")
        return off
    }
    func restorePreviewRotation() async throws { await restore(); log("restore") }
    @MainActor func makeFeedStream(captureFrames: Bool) async -> any ScreenStream {
        log("stream capture=\(captureFrames)")
        return makeStream(captureFrames)
    }
    @MainActor func makeFeedVideoStream(captureFrames: Bool) async -> (any ScreenStream)? { makeVideo(captureFrames) }
}

/// Shared with closures that may outlive a test, unlike the test case itself. Session calls run
/// off the main actor, so the log is locked.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var log: [String] {
        get { lock.withLock { entries } }
        set { lock.withLock { entries = newValue } }
    }
    func append(_ entry: String) { lock.withLock { entries.append(entry) } }
    @MainActor var streams: [FakeStream] = []
    @MainActor var sessions: [FakeSession] = []
}

@MainActor
final class ScreenFeedTests: XCTestCase {
    private let recorder = Recorder()
    private var log: [String] {
        get { recorder.log }
        set { recorder.log = newValue }
    }
    private var streams: [FakeStream] { recorder.streams }

    private func device(_ id: String = "dev", platform: String = "android", connection: String = "usb") throws -> DeviceSummary {
        let data = try JSONSerialization.data(withJSONObject: [
            "udid": id, "platform": platform, "connection": connection, "name": "Test Device",
            "productVersion": "15", "state": "ready", "session": "closed",
        ])
        return try JSONDecoder().decode(DeviceSummary.self, from: data)
    }

    private func center(attempts: Int = 1, interval: Duration = .seconds(3600),
                        open: (@MainActor (DeviceSummary) async throws -> Void)? = nil,
                        configure: @escaping (FakeSession) -> Void = { _ in }) -> ScreenFeedCenter {
        let recorder = recorder
        return ScreenFeedCenter(environment: ScreenFeedEnvironment(
            prepare: { _ in recorder.append("prepare") },
            open: { device in
                recorder.append("open")
                try await open?(device)
                let session = FakeSession(device: device, log: { recorder.append($0) }) { _ in
                    let stream = FakeStream("s\(recorder.streams.count)")
                    recorder.streams.append(stream)
                    return stream
                }
                configure(session)
                recorder.sessions.append(session)
                return session
            },
            reset: { _ in recorder.append("reset") },
            connectionAttempts: attempts, retryDelay: .zero, maintenanceInterval: { _ in interval }))
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testLeasesShareOnePreparationSessionAndStream() async throws {
        let feeds = center()
        let target = try device()
        let first = feeds.acquire(target), second = feeds.acquire(target)
        var firstEvents: [String] = [], secondEvents: [String] = []
        first.observe { if case .frame = $0 { firstEvents.append("frame") } }
        second.observe { if case .frame = $0 { secondEvents.append("frame") } }
        async let a: Void = first.connect()
        async let b: Void = second.connect()
        _ = try await (a, b)
        XCTAssertEqual(log, ["prepare", "open", "probe", "stream capture=false"])
        XCTAssertEqual(first.feed.phase, .live)
        XCTAssertTrue(first.feed === second.feed)
        streams[0].onFrame?(60)
        XCTAssertEqual(firstEvents, ["frame"])
        XCTAssertEqual(secondEvents, ["frame"])
        XCTAssertEqual(first.feed.geometry?.display.pixelWidth, 1080)

        // A late joiner finds the live feed without another pipeline.
        let third = feeds.acquire(target)
        try await third.connect()
        XCTAssertEqual(log.filter { $0 == "open" }.count, 1)
    }

    func testLastReleaseStopsTheStreamAndRestoresRotationOnce() async throws {
        let feeds = center()
        let target = try device()
        let first = feeds.acquire(target), second = feeds.acquire(target)
        try await first.connect()
        try await second.connect()
        first.release()
        XCTAssertFalse(streams[0].stopped)
        XCTAssertNotNil(feeds.feed(for: target.id))
        second.release()
        second.release()
        XCTAssertTrue(streams[0].stopped)
        XCTAssertNil(feeds.feed(for: target.id))
        await settle()
        XCTAssertEqual(log.filter { $0 == "restore" }.count, 1)
        XCTAssertEqual(second.feed.phase, .idle)
    }

    func testReacquiringDuringTeardownRestoresBeforePreparingAgain() async throws {
        var resumeRestore: CheckedContinuation<Void, Never>?
        let restoring = expectation(description: "restore started")
        var held = false
        let feeds = center { session in
            // Only the first restore is held; later ones (when this test's leases go away) run through.
            session.restore = {
                guard !held else { return }
                held = true
                await withCheckedContinuation { resumeRestore = $0; restoring.fulfill() }
            }
        }
        let target = try device()
        let first = feeds.acquire(target)
        try await first.connect()
        first.release()
        await fulfillment(of: [restoring], timeout: 1)
        log.removeAll()
        let second = feeds.acquire(target)
        let connecting = Task { try await second.connect() }
        await settle()
        XCTAssertEqual(log, [], "preparation waits for the restore")
        resumeRestore?.resume()
        try await connecting.value
        XCTAssertEqual(Array(log.prefix(2)), ["restore", "prepare"])
    }

    func testReleasingWhileOpeningDiscardsTheLateSession() async throws {
        var resumeOpen: CheckedContinuation<Void, Never>?
        let opening = expectation(description: "opening")
        let feeds = center(open: { _ in await withCheckedContinuation { resumeOpen = $0; opening.fulfill() } })
        let lease = feeds.acquire(try device())
        let connecting = Task { try await lease.connect() }
        await fulfillment(of: [opening], timeout: 1)
        lease.release()
        do { try await connecting.value; XCTFail("A released lease stops waiting") } catch is CancellationError {}
        resumeOpen?.resume()
        await settle()
        XCTAssertTrue(streams.isEmpty)
        XCTAssertFalse(log.contains("probe"))
        XCTAssertEqual(lease.feed.phase, .idle)
    }

    func testFailuresRetryUntilTheLimitButNotAfterARefusedPairing() async throws {
        var refuse = false
        let feeds = center(attempts: 3, open: { _ in
            throw refuse ? DeviceHubError.daemon(code: "wirelessPairingRejected", message: "Connect it with USB once")
                         : DeviceHubError.deviceNotReady("offline")
        })
        let target = try device()
        let lease = feeds.acquire(target)
        var phases: [ScreenFeedPhase] = []
        lease.observe { if case .phase(let phase) = $0 { phases.append(phase) } }
        do { try await lease.connect(); XCTFail() } catch let error as ScreenFeedError {
            XCTAssertEqual(error, .failed(String(describing: DeviceHubError.deviceNotReady("offline"))))
        }
        XCTAssertEqual(log.filter { $0 == "open" }.count, 3)
        XCTAssertTrue(phases.contains(.waiting(attempt: 1)))

        // A failed feed starts over on the next connect, preparing again.
        log.removeAll()
        refuse = true
        do { try await lease.connect(); XCTFail() } catch {}
        XCTAssertEqual(log, ["prepare", "open"])
    }

    func testALockedDeviceKeepsAskingForAnUnlockUntilItOpens() async throws {
        var refusals = 2
        let feeds = center(attempts: 4, open: { _ in
            guard refusals > 0 else { return }
            refusals -= 1
            throw DeviceHubError.daemon(code: "deviceLocked", message: "Unlock it, then connect again.")
        })
        let lease = feeds.acquire(try device(platform: "ios", connection: "network"))
        var phases: [ScreenFeedPhase] = []
        lease.observe { if case .phase(let phase) = $0 { phases.append(phase) } }
        try await lease.connect()
        XCTAssertEqual(log.filter { $0 == "open" }.count, 3)
        // After the first refusal, every wait and retry asks for the unlock instead of "Waiting for".
        let attempts = phases.filter {
            switch $0 { case .opening, .waiting, .waitingForUnlock: true; default: false }
        }
        XCTAssertEqual(attempts, [.opening(attempt: 1), .waitingForUnlock(attempt: 1), .waitingForUnlock(attempt: 2),
                                  .waitingForUnlock(attempt: 3)])
        XCTAssertEqual(lease.feed.phase, .live)
    }

    func testScreenshotFallbackUpgradesToVideoForEveryClient() async throws {
        let recorder = recorder
        let feeds = center(interval: .milliseconds(5)) { session in
            session.makeStream = { _ in
                let stream = FakeStream("shots", kind: .screenshots, recoveryPolicy: .retryVideo)
                recorder.streams.append(stream)
                return stream
            }
            session.makeVideo = { capture in
                let stream = FakeStream("video capture=\(capture)")
                recorder.streams.append(stream)
                return stream
            }
        }
        let target = try device()
        let preview = feeds.acquire(target), remote = feeds.acquire(target, options: .capturesFrames)
        var events: [String] = []
        preview.observe {
            switch $0 {
            case .streamWillChange: events.append("will")
            case .streamChanged(let stream): events.append((stream as! FakeStream).name)
            default: break
            }
        }
        try await preview.connect()
        try await remote.connect()
        XCTAssertEqual(streams[0].pixelCopies, 1, "joining with frame capture turns it on")
        for _ in 0..<200 where streams.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(events, ["shots", "will", "video capture=true"])
        XCTAssertTrue(streams[0].stopped)
        XCTAssertTrue(preview.feed.stream === streams[1])
        XCTAssertEqual(streams[1].pixelCopies, 1)
    }

    /// Each Android try starts a scrcpy server and may wait seconds for a frame, and a USB try may
    /// wait for macOS, so a fallback that keeps failing tries again less and less often; other
    /// devices try at every check.
    func testFailedAndroidAndUSBVideoTriesBackOffWhileOtherDevicesTryAtEveryCheck() async throws {
        for (platform, connection) in [("android", "wifi"), ("ios", "usb"), ("ios", "wifi")] {
            var tries = 0
            let feeds = center(interval: .milliseconds(5)) { session in
                session.makeStream = { _ in FakeStream("shots", kind: .screenshots, recoveryPolicy: .retryVideo) }
                session.makeVideo = { _ in tries += 1; return nil }
            }
            let lease = feeds.acquire(try device(platform: platform, connection: connection))
            try await lease.connect()
            try await Task.sleep(for: .milliseconds(300))
            if platform == "android" || connection == "usb" {
                XCTAssertEqual(tries, 1, "the next try waits five seconds")
            } else {
                XCTAssertGreaterThan(tries, 5)
            }
            lease.release()
        }
        let delay = ScreenFeedEnvironment.live.videoRetryDelay
        for slow in [try device(platform: "android", connection: "wifi"), try device(platform: "ios", connection: "usb")] {
            XCTAssertEqual((1...6).map { delay(slow, $0) }, [5, 10, 20, 40, 60, 60].map { Duration.seconds($0) })
        }
        XCTAssertEqual(delay(try device(platform: "ios", connection: "wifi"), 3), .zero)
    }

    func testFoldNotifiesPreviewAfterRecordingAndBeforePanelSwitch() async throws {
        let feeds = center(configure: { $0.canFold = true })
        let target = try device(platform: "ios", connection: "simulator")
        let preview = feeds.acquire(target), remote = feeds.acquire(target)
        try await preview.connect()
        try await remote.connect()
        let recorder = recorder
        preview.willChangeGeometry = { recorder.append("finish recording") }
        preview.observe {
            switch $0 {
            case .postureWillChange(.partiallyOpen): recorder.append("animate")
            case .posture(.partiallyOpen): recorder.append("mirror")
            case .geometryChanging(false): recorder.append("settled")
            default: break
            }
        }
        log.removeAll()
        try await remote.feed.changeGeometry(.posture(.partiallyOpen))
        XCTAssertEqual(log, ["finish recording", "animate", "posture", "mirror", "settled"])
    }

    func testAndroidRotationAwaitsEveryClientThenReplacesTheStream() async throws {
        let feeds = center()
        let target = try device()
        let preview = feeds.acquire(target), remote = feeds.acquire(target)
        try await preview.connect()
        try await remote.connect()
        var resumeHook: CheckedContinuation<Void, Never>?
        let hooked = expectation(description: "preview hook")
        let recorder = recorder
        preview.willChangeGeometry = {
            recorder.append("finish recording")
            await withCheckedContinuation { resumeHook = $0; hooked.fulfill() }
        }
        var turned: [String] = []
        var changing: [Bool] = []
        remote.observe {
            switch $0 {
            case let .orientationTurned(from, to, preferring): turned.append("\(from.rawValue)->\(to.rawValue) \(preferring.rawValue)")
            case .geometryChanging(let value): changing.append(value)
            default: break
            }
        }
        log.removeAll()
        let rotating = Task { try await remote.feed.changeGeometry(.rotation(.right)) }
        await fulfillment(of: [hooked], timeout: 1)
        do { try await preview.feed.changeGeometry(.rotation(.left)); XCTFail("one change at a time") } catch {}
        resumeHook?.resume()
        try await rotating.value
        XCTAssertEqual(log, ["finish recording", "rotate right", "stream capture=false"])
        XCTAssertTrue(streams[0].stopped)
        XCTAssertTrue(remote.feed.stream === streams[1])
        XCTAssertEqual(turned, ["portrait->landscapeRight right"])
        XCTAssertEqual(changing, [true, false])
        XCTAssertEqual(remote.feed.geometry?.display.pixelWidth, 2400, "landscape swaps the upright size")
        XCTAssertEqual(remote.feed.frameRotation, .landscapeRight)
    }

    /// Android allows one video stream per device: a headless recording joins the preview's feed
    /// instead of opening another, and ends when the feed replaces that stream.
    func testHeadlessRecordingJoinsTheSharedFeedAndEndsWhenItsStreamIsReplaced() async throws {
        let recorder = recorder
        let feeds = center { session in
            session.makeStream = { _ in
                let stream = FakeStream("s\(recorder.streams.count)", canRecord: true)
                recorder.streams.append(stream)
                return stream
            }
        }
        let target = try device()
        let preview = feeds.acquire(target)
        try await preview.connect()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let recording = try await FeedRecordingOwner.start(device: target, feeds: feeds, to: url)
        XCTAssertTrue(recording.isRunning)
        XCTAssertEqual(log.filter { $0 == "open" }.count, 1)
        XCTAssertEqual(streams.count, 1, "the recording uses the preview's stream")
        try await preview.feed.changeGeometry(.rotation(.right))
        XCTAssertEqual(streams.count, 2)
        XCTAssertFalse(recording.isRunning)
        do { _ = try await recording.stop(); XCTFail("a replaced stream must report why the recording ended") }
        catch { XCTAssertTrue(String(describing: error).contains("restarted")) }
        preview.release()
        await settle()
        XCTAssertNil(feeds.feed(for: target.id), "stopping the recording releases its hold on the feed")
    }

    func testHeadlessRecordingRefusesAScreenshotFeedAndLetsItGo() async throws {
        let feeds = center()
        let target = try device()
        do {
            _ = try await FeedRecordingOwner.start(device: target, feeds: feeds, to: FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID()).mp4"))
            XCTFail("a stream without recording support cannot record")
        } catch {
            XCTAssertTrue(String(describing: error).contains("screenshots"))
        }
        await settle()
        XCTAssertNil(feeds.feed(for: target.id))
    }

    func testScreenSizeReplacesOnlyTheAndroidStreamAndReachesEveryClient() async throws {
        let feeds = center()
        let android = feeds.acquire(try device())
        try await android.connect()
        XCTAssertTrue(android.feed.canResizeScreen)
        log.removeAll()
        let size = try DeviceScreenSize(width: 300, height: 600)
        try await android.feed.changeGeometry(.screenSize(size))
        XCTAssertEqual(log, ["size 300x600", "stream capture=false"])
        XCTAssertTrue(streams[0].stopped)
        XCTAssertTrue(android.feed.stream === streams[1])
        XCTAssertEqual(android.feed.geometry?.screenSize, size)
        XCTAssertEqual(android.feed.geometry?.display.pixelWidth, 900)
        XCTAssertEqual(android.feed.geometry?.showsResizableScene, false)

        let simulator = feeds.acquire(try device("sim", platform: "ios", connection: "simulator"))
        try await simulator.connect()
        let streamCount = streams.count
        log.removeAll()
        var scenes: [Bool] = []
        simulator.observe { if case .geometry(let geometry) = $0 { scenes.append(geometry.showsResizableScene) } }
        try await simulator.feed.changeGeometry(.screenSize(size))
        try await simulator.feed.changeGeometry(.screenSize(nil))
        XCTAssertEqual(log, ["size 300x600", "size reset"])
        XCTAssertEqual(streams.count, streamCount, "the simulator stream follows its framebuffer")
        XCTAssertEqual(scenes, [true, false])
        XCTAssertNil(simulator.feed.geometry?.screenSize)
    }

    func testDisplayPanelStateReachesEveryClientAndClearsWhenTheFeedStartsOver() async throws {
        let feeds = center()
        let target = try device()
        let first = feeds.acquire(target), second = feeds.acquire(target)
        try await first.connect()
        try await second.connect()
        XCTAssertTrue(second.feed.canTurnOffDisplay)
        var seen: [Bool] = []
        second.observe { if case .displayPanel(let off) = $0 { seen.append(off) } }
        log.removeAll()
        try await first.feed.setDisplayPanelOff(true)
        XCTAssertTrue(second.feed.isDisplayPanelOff)
        try await first.feed.setDisplayPanelOff(false)
        try await first.feed.setDisplayPanelOff(true)
        XCTAssertEqual(log, ["display off", "display on", "display off"])
        XCTAssertEqual(seen, [true, false, true])
        // A reset closes the device's worker, which lights the panel for every client.
        try await first.feed.reset()
        XCTAssertFalse(first.feed.isDisplayPanelOff)
        XCTAssertEqual(seen, [true, false, true, false])
        for _ in 0..<100 where first.feed.phase != .live { await Task.yield() }
        first.release()
        second.release()
        await settle()
        XCTAssertFalse(first.feed.isDisplayPanelOff)
    }

    func testTerminateEndsEveryClientAndWaitsForTheStop() async throws {
        let feeds = center()
        let target = try device()
        let first = feeds.acquire(target), second = feeds.acquire(target)
        try await first.connect()
        try await second.connect()
        var ended = 0
        first.observe { if case .ended = $0 { ended += 1 } }
        second.observe { if case .ended = $0 { ended += 1 } }
        await feeds.terminate(deviceID: target.id)
        XCTAssertEqual(ended, 2)
        XCTAssertTrue(first.isReleased && second.isReleased)
        XCTAssertTrue(streams[0].stopped)
        XCTAssertEqual(log.last, "restore")
        XCTAssertNil(feeds.feed(for: target.id))
    }

    func testAnotherLinkRestartsTheSharedPipeline() async throws {
        let feeds = center()
        let remote = feeds.acquire(try device(connection: "usb"))
        try await remote.connect()
        var changes = 0
        remote.observe { if case .streamChanged = $0 { changes += 1 } }
        let preview = feeds.acquire(try device(connection: "network"))
        try await preview.connect()
        XCTAssertEqual(log.filter { $0 == "prepare" }.count, 2)
        XCTAssertTrue(streams[0].stopped)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(remote.feed.device.connection, "network")
    }

    func testResetStartsOverForCurrentClients() async throws {
        let feeds = center()
        let lease = feeds.acquire(try device())
        try await lease.connect()
        log.removeAll()
        try await lease.feed.reset()
        for _ in 0..<100 where lease.feed.phase != .live { await Task.yield() }
        XCTAssertEqual(log, ["reset", "prepare", "open", "probe", "stream capture=false"])
        XCTAssertTrue(streams[0].stopped)
        XCTAssertEqual(lease.feed.phase, .live)
    }

    func testPrepareIsSkippedWhileAFeedUsesTheDevice() async throws {
        let feeds = center()
        let target = try device()
        await feeds.prepareSessionIfIdle(for: target)
        let lease = feeds.acquire(target)
        try await lease.connect()
        await feeds.prepareSessionIfIdle(for: target)
        XCTAssertEqual(log.filter { $0 == "prepare" }.count, 2, "once idle, once for the feed itself")
    }
}
