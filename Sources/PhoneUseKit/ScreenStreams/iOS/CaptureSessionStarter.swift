import AVFoundation
import Foundation

/// The `AVCaptureSession` calls that block until macOS has started or stopped the capture.
protocol BlockingCaptureSession: AnyObject {
    func startRunning()
    func stopRunning()
}

extension AVCaptureSession: BlockingCaptureSession {}

/// Starts and stops a capture session off the main thread, and tells whether it really started.
///
/// `startRunning()` returns nothing. After a failure the session still reports that it is running
/// and still posts that it started; only the runtime error posted just before that says otherwise.
/// While macOS's capture service hangs, the call blocks for about 25 seconds before it fails.
@MainActor
final class CaptureSessionStarter {
    nonisolated static let startLimit: Duration = .seconds(10)

    /// Whether macOS still holds a start that was given up on. Another one would wait as well.
    static var isBlocked: Bool { blockedStarts > 0 }
    private static var blockedStarts = 0

    private let session: any BlockingCaptureSession
    /// Serial, so a stop waits for the start before it.
    private let queue = DispatchQueue(label: "phoneuse.usb.session")
    private var hasReturned = false
    private var gaveUp = false

    init(_ session: any BlockingCaptureSession) {
        self.session = session
    }

    static var notResponding: DeviceHubError {
        .serviceFailed(L("This Mac's screen capture service is not responding. Restart the Mac if it stays that way"))
    }

    func start(limit: Duration = CaptureSessionStarter.startLimit) async throws {
        // Only the first outcome counts: a failed start posts its error and then that it started.
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Void, DeviceHubError>.self,
                                                         bufferingPolicy: .bufferingOldest(1))
        let center = NotificationCenter.default
        let observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) {
                outcome.yield(.failure(Self.failure($0.userInfo?[AVCaptureSessionErrorKey] as? NSError)))
            },
            center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { _ in
                outcome.yield(.success(()))
            },
        ]
        defer { observers.forEach(center.removeObserver) }

        hasReturned = false
        nonisolated(unsafe) let session = session
        queue.async {
            session.startRunning()
            Task { @MainActor in self.startReturned() }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            if hasReturned {
                outcome.yield(.success(()))
            } else {
                gaveUp = true
                Self.blockedStarts += 1
                outcome.yield(.failure(Self.notResponding))
            }
        }
        defer { timer.cancel() }

        var results = outcomes.makeAsyncIterator()
        guard let result = await results.next() else { throw CancellationError() }
        try result.get()
    }

    /// Stops the session once a start still under way has returned. `layer` lives until then,
    /// because releasing a preview layer reconfigures its session on the main thread.
    func stop(keeping layer: AnyObject? = nil) {
        nonisolated(unsafe) let session = session
        queue.async {
            session.stopRunning()
            DispatchQueue.main.async { withExtendedLifetime(layer) {} }
        }
    }

    private func startReturned() {
        hasReturned = true
        guard gaveUp else { return }
        gaveUp = false
        Self.blockedStarts -= 1
    }

    private nonisolated static func failure(_ error: NSError?) -> DeviceHubError {
        let codes = [error, error?.userInfo[NSUnderlyingErrorKey] as? NSError].compactMap { $0.map { String($0.code) } }
        return .serviceFailed(L("This Mac could not start screen capture (error \(codes.joined(separator: ", ")))"))
    }
}
