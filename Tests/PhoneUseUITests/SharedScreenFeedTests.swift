import CoreGraphics
import CoreVideo
import QuartzCore
import XCTest
@testable import PhoneUseKit
@testable import PhoneUseUI

@MainActor
private final class SharedStream: ScreenStream {
    let kind = ScreenStreamKind.scrcpy
    let layer = CALayer()
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    var awaitsDisplayWake = false
    private(set) var stopped = false

    func start() async throws {}
    func stop() { stopped = true }
}

private final class SharedSession: ScreenFeedSession, @unchecked Sendable {
    let device: DeviceSummary
    var display = DisplayInfo(pixelWidth: 1080, pixelHeight: 2400, pointScale: 3)
    var previewOrientation = DeviceOrientation.portrait
    var frameOrientation: DeviceOrientation? = .portrait
    var screenCutouts: [CGRect] = []
    var showsInnerPanel = false
    var canRotate = true
    var canFold = false
    var onTouchError: (@Sendable (String) -> Void)?
    let makeStream: @MainActor () -> SharedStream

    init(device: DeviceSummary, makeStream: @escaping @MainActor () -> SharedStream) {
        self.device = device
        self.makeStream = makeStream
    }

    func preparePreviewRotation() async {}
    func refreshPhysicalDisplay() async -> Bool { false }
    func refreshPreviewOrientation() async -> Bool { false }
    func rotate(_ direction: DeviceRotationDirection) async throws {
        frameOrientation = direction == .right ? .landscapeRight : .landscapeLeft
        previewOrientation = frameOrientation!
    }
    func setPosture(_ posture: SimulatorPosture) async throws {}
    var canTurnOffDisplay: Bool { true }
    private(set) var panelRequests: [Bool] = []
    func setDisplayPanelOff(_ off: Bool) async throws -> Bool {
        panelRequests.append(off)
        return off
    }
    func restorePreviewRotation() async throws {}
    @MainActor func makeFeedStream(captureFrames: Bool) async -> any ScreenStream { makeStream() }
    @MainActor func makeFeedVideoStream(captureFrames: Bool) async -> (any ScreenStream)? { nil }
}

/// The Mac preview is one client of the device's shared feed; a remote client may hold the same feed.
@MainActor
final class SharedScreenFeedTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        var opens = 0
        @MainActor var asleep = false
        @MainActor var streams: [SharedStream] = []
    }

    private let counter = Counter()

    private func device() throws -> DeviceSummary {
        let data = try JSONSerialization.data(withJSONObject: [
            "udid": "android-1", "platform": "android", "connection": "usb", "name": "Pixel",
            "productVersion": "15", "state": "ready", "session": "closed",
        ])
        return try JSONDecoder().decode(DeviceSummary.self, from: data)
    }

    private func feeds() -> ScreenFeedCenter {
        let counter = counter
        return ScreenFeedCenter(environment: ScreenFeedEnvironment(
            prepare: { _ in },
            open: { device in
                counter.opens += 1
                return SharedSession(device: device) {
                    let stream = SharedStream()
                    stream.awaitsDisplayWake = counter.asleep
                    counter.streams.append(stream)
                    return stream
                }
            },
            reset: { _ in },
            connectionAttempts: 1, retryDelay: .zero, maintenanceInterval: { _ in .seconds(3600) }))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("Condition not met")
    }

    func testPreviewJoinsAnotherClientsFeedAndFollowsItsRotation() async throws {
        let feeds = feeds()
        let target = try device()
        let remote = feeds.acquire(target)
        try await remote.connect()

        let model = ScreenModel(feeds: feeds)
        model.requestConnection(to: target)
        let task = Task { await model.run(device: target) }
        try await waitUntil { model.stream != nil && !model.isConnecting }
        XCTAssertTrue(model.stream === counter.streams.first)
        XCTAssertEqual(counter.opens, 1, "the preview reuses the running session")
        XCTAssertEqual(model.display?.pixelWidth, 1080)

        // The remote client rotates; Android needs a new stream, which the preview picks up.
        try await remote.feed.changeGeometry(.rotation(.right))
        XCTAssertEqual(counter.streams.count, 2)
        XCTAssertTrue(model.stream === counter.streams.last)
        XCTAssertEqual(model.rotationTurns, 1)
        XCTAssertEqual(model.previewOrientation, .landscapeRight)
        XCTAssertEqual(model.display?.pixelWidth, 2400)
        XCTAssertFalse(model.isChangingGeometry)

        // Closing the preview leaves the remote client's stream running.
        model.cancelConnection()
        await task.value
        XCTAssertNil(model.stream)
        XCTAssertFalse(try XCTUnwrap(counter.streams.last).stopped)
        XCTAssertEqual(remote.feed.phase, .live)
        remote.release()
        XCTAssertTrue(try XCTUnwrap(counter.streams.last).stopped)
    }

    /// Android video connects to a sleeping display and sends its first frame once it wakes.
    func testPreviewOfASleepingDisplayShowsTheScreenOffUntilItsFirstFrame() async throws {
        counter.asleep = true
        let feeds = feeds()
        let target = try device()
        let model = ScreenModel(feeds: feeds)
        model.requestConnection(to: target)
        let task = Task { await model.run(device: target) }
        try await waitUntil { model.stream != nil && !model.isConnecting }
        XCTAssertTrue(model.isScreenOff)

        let stream = try XCTUnwrap(counter.streams.first)
        stream.awaitsDisplayWake = false
        stream.onFrame?(30)
        XCTAssertFalse(model.isScreenOff)

        // Android says its display went off, which a still screen's missing frames cannot.
        model.observeLockState(for: target)
        await model.refreshLockState(for: target) { _ in DeviceScreenState(lock: .unlocked, displayOn: true) }
        XCTAssertFalse(model.isScreenOff)
        await model.refreshLockState(for: target) { _ in DeviceScreenState(lock: .locked, displayOn: false) }
        XCTAssertTrue(model.isScreenOff)
        XCTAssertEqual(model.lockState, .locked)
        stream.onFrame?(30)
        XCTAssertFalse(model.isScreenOff, "frames come again once the display is on")
        model.cancelConnection()
        await task.value
    }

    func testPanelTurnedOffInThePreviewReachesOtherClientsAndLightsOnceTheDeviceSleeps() async throws {
        let feeds = feeds()
        let target = try device()
        let remote = feeds.acquire(target)
        try await remote.connect()
        let model = ScreenModel(feeds: feeds)
        model.requestConnection(to: target)
        let task = Task { await model.run(device: target) }
        try await waitUntil { model.stream != nil && !model.isConnecting }
        XCTAssertTrue(model.canTurnOffDisplay)

        model.setDisplayPanelOff(true)
        try await waitUntil { model.isDisplayPanelOff && !model.isChangingDisplayPanel }
        XCTAssertTrue(remote.feed.isDisplayPanelOff)

        // The panel stays off while the device is awake. Once it sleeps, waking lights the panel.
        model.observeLockState(for: target)
        await model.refreshLockState(for: target) { _ in DeviceScreenState(lock: .unlocked, displayOn: true) }
        XCTAssertTrue(model.isDisplayPanelOff)
        await model.refreshLockState(for: target) { _ in DeviceScreenState(lock: .locked, displayOn: false) }
        try await waitUntil { !model.isDisplayPanelOff && !model.isChangingDisplayPanel }
        XCTAssertFalse(remote.feed.isDisplayPanelOff)
        let session = try XCTUnwrap(remote.feed.current as? SharedSession)
        XCTAssertEqual(session.panelRequests, [true, false])
        model.cancelConnection()
        await task.value
        remote.release()
    }

    func testTerminatingTheFeedEndsThePreview() async throws {
        let feeds = feeds()
        let target = try device()
        let model = ScreenModel(feeds: feeds)
        model.requestConnection(to: target)
        let task = Task { await model.run(device: target) }
        try await waitUntil { model.stream != nil }

        await feeds.terminate(deviceID: target.id)
        await task.value
        XCTAssertNil(model.stream)
        XCTAssertNil(model.requestedDeviceID)
        XCTAssertTrue(try XCTUnwrap(counter.streams.first).stopped)
        XCTAssertNil(feeds.feed(for: target.id))
    }
}
