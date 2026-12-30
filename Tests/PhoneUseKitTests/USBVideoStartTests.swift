import AVFoundation
import QuartzCore
import XCTest
@testable import PhoneUseKit

/// Posts what `AVCaptureSession` posts, on the main thread like it does.
private final class FakeCaptureSession: BlockingCaptureSession, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var calls: [String] { lock.withLock { entries } }
    let onStart: @Sendable (FakeCaptureSession) -> Void

    init(onStart: @escaping @Sendable (FakeCaptureSession) -> Void) { self.onStart = onStart }

    func startRunning() {
        onStart(self)
        lock.withLock { entries.append("started") }
    }
    func stopRunning() { lock.withLock { entries.append("stopped") } }

    func post(_ names: Notification.Name..., error: NSError? = nil) {
        DispatchQueue.main.async {
            for name in names {
                NotificationCenter.default.post(name: name, object: self, userInfo: error.map { [AVCaptureSessionErrorKey: $0] })
            }
        }
    }
}

@MainActor
private final class FakeVideo: ScreenStream {
    let kind: ScreenStreamKind
    let layer = CALayer()
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    private let error: DeviceHubError?
    private(set) var calls: [String] = []

    init(_ kind: ScreenStreamKind, error: DeviceHubError? = nil) {
        self.kind = kind
        self.error = error
    }
    func start() async throws {
        calls.append("start")
        if let error { throw error }
    }
    func stop() { calls.append("stop") }
}

@MainActor
final class USBVideoStartTests: XCTestCase {
    private func error(starting starter: CaptureSessionStarter, limit: Duration = .seconds(5)) async -> String? {
        do { try await starter.start(limit: limit); return nil }
        catch { return String(describing: error) }
    }

    func testSessionThatStartedIsAccepted() async {
        let session = FakeCaptureSession { $0.post(AVCaptureSession.didStartRunningNotification) }
        let error = await error(starting: CaptureSessionStarter(session))
        XCTAssertNil(error)
    }

    /// macOS 27 posts both when the capture service fails: the error, then that the session started.
    func testRuntimeErrorFailsTheStartAlthoughTheSessionSaysItStarted() async {
        let session = FakeCaptureSession {
            $0.post(AVCaptureSession.runtimeErrorNotification, AVCaptureSession.didStartRunningNotification,
                    error: NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [
                        NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: 268_435_460)]))
        }
        let error = await error(starting: CaptureSessionStarter(session))
        XCTAssertEqual(error?.contains("-11800, 268435460"), true, error ?? "started")
    }

    func testBlockedStartIsGivenUpAndStoppedOnceItReturns() async throws {
        let release = DispatchSemaphore(value: 0)
        let session = FakeCaptureSession { _ in release.wait() }
        let starter = CaptureSessionStarter(session)
        let error = await error(starting: starter, limit: .milliseconds(50))
        XCTAssertEqual(error, String(describing: CaptureSessionStarter.notResponding))
        XCTAssertTrue(CaptureSessionStarter.isBlocked)

        weak var layer: CALayer?
        do {
            let preview = CALayer()
            layer = preview
            starter.stop(keeping: preview)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(session.calls, [])
        XCTAssertNotNil(layer, "the layer outlives the start")

        release.signal()
        for _ in 0..<200 where CaptureSessionStarter.isBlocked || layer != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(session.calls, ["started", "stopped"])
        XCTAssertFalse(CaptureSessionStarter.isBlocked)
        XCTAssertNil(layer)
    }

    func testStartThatReturnedWithoutAnyNotificationIsAccepted() async {
        let error = await error(starting: CaptureSessionStarter(FakeCaptureSession { _ in }), limit: .milliseconds(100))
        XCTAssertNil(error)
        XCTAssertFalse(CaptureSessionStarter.isBlocked)
    }

    func testFirstVideoThatStartsIsUsedAndOnlyUSBFailuresAreReported() async throws {
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "dev", "platform": "ios", "connection": "usb", "name": "Test iPhone",
            "productVersion": "27.0", "state": "ready", "session": "closed"]))
        let mirror = FakeVideo(.mirror, error: .connectionClosed), usb = FakeVideo(.usb)
        let started = await IOSScreenStreamProvider.startFirst([mirror, usb], device: device, captureFrames: false)
        XCTAssertTrue(started.stream === usb)
        XCTAssertNil(started.usbError)
        XCTAssertEqual(mirror.calls, ["start", "stop"])
        XCTAssertEqual(usb.calls, ["start"])

        let hung = FakeVideo(.usb, error: CaptureSessionStarter.notResponding)
        let failed = await IOSScreenStreamProvider.startFirst([hung], device: device, captureFrames: false)
        XCTAssertNil(failed.stream)
        XCTAssertEqual(failed.usbError.map { String(describing: $0) }, String(describing: CaptureSessionStarter.notResponding))
        XCTAssertEqual(hung.calls, ["start", "stop"])

        let mirrorOnly = await IOSScreenStreamProvider.startFirst([FakeVideo(.mirror, error: .connectionClosed)],
                                                                  device: device, captureFrames: false)
        XCTAssertNil(mirrorOnly.stream)
        XCTAssertNil(mirrorOnly.usbError)
    }
}
