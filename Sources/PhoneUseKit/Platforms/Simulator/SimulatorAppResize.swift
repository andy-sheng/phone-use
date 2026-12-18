import Foundation

/// Xcode's Resize Mode on one simulator, through `devicectl device appResize`.
///
/// `start` moves the foreground app onto the simulator's Resizable display and keeps it there
/// while the command runs; `set` changes the scene's preferred size, which the app may clamp to its
/// own limits. Interrupting `start`, as Ctrl+C does, ends the session and returns the app to the
/// main display. The session also ends on its own, for example when the app quits.
final class SimulatorAppResize: @unchecked Sendable {
    private let identifier: String
    private let process: Process
    private let finished: ProcessTermination
    /// `start`'s JSON report, written when the command ends: the reason it could not start.
    private let report: URL
    private let lock = NSLock()
    private var stopping = false

    private init(identifier: String, process: Process, finished: ProcessTermination, report: URL) {
        self.identifier = identifier
        self.process = process
        self.finished = finished
        self.report = report
    }

    deinit {
        try? FileManager.default.removeItem(at: report)
    }

    static func arguments(_ command: String, device: String, size: DeviceScreenSize) -> [String] {
        ["device", "appResize", command, "--device", device, "--preferred-size", "\(size.width)x\(size.height)"]
    }

    /// CoreDeviceError 24001: no app is in the foreground. An app that just launched is not
    /// reported as one for a few seconds.
    static let noForegroundApp = 24001

    /// The device ends a session it cannot keep: the app does not support resizing, or quit.
    /// After SpringBoard restarts, iOS 27.0 simulators end every session until they reboot.
    static let endedByDevice = DeviceHubError.serviceFailed(
        "The simulator ended app resizing. Bring an app that supports resizing to the front; "
        + "if the simulator's home screen restarted, reboot the simulator first")

    /// Starts a session and returns once the device reports it. `ended` runs if the session
    /// later ends without `stop`.
    static func start(identifier: String, size: DeviceScreenSize,
                      ended: @escaping @Sendable () -> Void) async throws -> SimulatorAppResize {
        var attempt = 1
        while true {
            do {
                return try await startOnce(identifier: identifier, size: size, ended: ended)
            } catch StartFailure.refused(let code, let message) {
                guard code == noForegroundApp, attempt < 4 else { throw DeviceHubError.serviceFailed(message) }
                attempt += 1
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    private enum StartFailure: Error {
        case refused(code: Int?, message: String)
    }

    private static func startOnce(identifier: String, size: DeviceScreenSize,
                                  ended: @escaping @Sendable () -> Void) async throws -> SimulatorAppResize {
        let report = FileManager.default.temporaryDirectory
            .appendingPathComponent("devicectl-appresize-\(UUID().uuidString).json")
        let process = try DeviceCtl.process(arguments("start", device: identifier, size: size)
                                            + ["--json-output", report.path])
        // The command reports each scene change until it ends; nothing reads that.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = ProcessTermination(process)
        try process.run()
        let session = SimulatorAppResize(identifier: identifier, process: process, finished: finished, report: report)
        do {
            try await session.waitUntilActive()
        } catch {
            await session.stop()
            throw error
        }
        Task.detached { [weak session] in
            _ = await finished.wait()
            guard let session, !session.lock.withLock({ session.stopping }) else { return }
            ended()
        }
        return session
    }

    private var hasExited: Bool { !process.isRunning }
    var isActive: Bool { process.isRunning && !lock.withLock { stopping } }

    private func waitUntilActive() async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if hasExited {
                _ = await finished.wait()
                let document = (try? Data(contentsOf: report))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                if let message = DeviceCtl.failure(in: document) {
                    throw StartFailure.refused(code: (document?["error"] as? [String: Any])?["code"] as? Int, message: message)
                }
                // The session started, but the device ended it before it could be used.
                if (document?["info"] as? [String: Any])?["outcome"] as? String == "success" { throw Self.endedByDevice }
                throw DeviceHubError.serviceFailed("Xcode could not start resizing the app")
            }
            if (try? await DeviceCtl.run(["device", "info", "appResize", "--device", identifier], timeout: 5)) != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw DeviceHubError.timeout("waiting for the app to move to the resizable display")
    }

    func resize(to size: DeviceScreenSize) async throws {
        guard !hasExited else { throw DeviceHubError.deviceNotReady("The resizable app session has ended") }
        _ = try await DeviceCtl.run(Self.arguments("set", device: identifier, size: size), timeout: 10)
    }

    /// Ends the session and waits for the app to return to the main display.
    func stop() async {
        lock.withLock { stopping = true }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGINT)
        let timeout = Task { [self] in
            try await Task.sleep(for: .seconds(5))
            if process.isRunning { process.terminate() }
        }
        _ = await finished.wait()
        timeout.cancel()
    }
}
