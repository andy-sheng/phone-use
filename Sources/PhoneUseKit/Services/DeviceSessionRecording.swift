import Foundation

extension DeviceSession {
    /// Records the device even when no window is displaying its screen.
    @MainActor
    public func startScreenRecording(to destination: URL) async throws -> any ScreenRecordingSession {
        if device.isAndroid {
            // Android allows one video stream per device, so the recording joins the shared feed
            // (and any preview showing it) instead of opening its own.
            return try await FeedRecordingOwner.start(device: device, feeds: .shared, to: destination)
        }
        if device.isSimulator {
            return try SimctlSettings(identifier: device.deviceIdentifier, displayIdentifier: simulatorDisplay?.identifier)
                .startRecording(to: destination)
        }
        if let settings = await DeviceSettings.resolve(for: device), settings.canRecord {
            return try settings.startRecording(to: destination)
        }
        guard let stream = await makeVideoScreenStream(for: self) else {
            throw DeviceHubError.capabilityUnavailable(L("Screen recording on this connection"))
        }
        do {
            let recording = try stream.startRecording(to: destination)
            return StreamRecordingOwner(stream: stream, recording: recording)
        } catch {
            stream.stop()
            throw error
        }
    }
}

/// Keep a headless capture alive until its writer finishes, including on failure.
private final class StreamRecordingOwner: ScreenRecordingSession {
    @MainActor private let stream: any ScreenStream
    private let recording: any ScreenRecordingSession
    var destination: URL { recording.destination }
    var isRunning: Bool { recording.isRunning }

    @MainActor init(stream: any ScreenStream, recording: any ScreenRecordingSession) {
        self.stream = stream
        self.recording = recording
    }

    @MainActor func stop() async throws -> URL {
        defer { stream.stop() }
        return try await recording.stop()
    }
}

/// Holds the device's shared feed while it records from the feed's stream. The movie ends,
/// keeping what it has, when that stream is replaced, as after a turn or a reconnect.
@MainActor
final class FeedRecordingOwner: ScreenRecordingSession {
    private let lease: ScreenFeedLease
    private let recording: any ScreenRecordingSession
    nonisolated let destination: URL
    nonisolated var isRunning: Bool { recording.isRunning }

    private init(lease: ScreenFeedLease, recording: any ScreenRecordingSession) {
        self.lease = lease
        self.recording = recording
        destination = recording.destination
    }

    static func start(device: DeviceSummary, feeds: ScreenFeedCenter, to destination: URL) async throws -> FeedRecordingOwner {
        let lease = feeds.acquire(device)
        do {
            try await lease.connect()
            guard let stream = lease.feed.stream, stream.canRecord else {
                throw DeviceHubError.capabilityUnavailable(L("Screen recording while the device shows screenshots instead of video"))
            }
            let owner = FeedRecordingOwner(lease: lease, recording: try stream.startRecording(to: destination))
            lease.observe { [weak owner] event in owner?.handle(event) }
            return owner
        } catch {
            lease.release()
            throw error
        }
    }

    private func handle(_ event: ScreenFeedEvent) {
        switch event {
        case .streamWillChange, .ended, .phase(.failed(_)):
            (recording as? StreamRecording)?.fail(L("The device's video stream restarted. Start a new recording."))
        default: break
        }
    }

    func stop() async throws -> URL {
        defer { lease.release() }
        return try await recording.stop()
    }
}
