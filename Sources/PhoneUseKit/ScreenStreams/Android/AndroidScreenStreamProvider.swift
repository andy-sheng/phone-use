import Foundation

@MainActor
enum AndroidScreenStreamProvider {
    static func prepare(_ device: DeviceSummary) async {
        // Preserve the shared controller while automation or another preview is using it.
    }

    static func makeStream(_ session: DeviceSession, captureFrames: Bool = false) async -> any ScreenStream {
        let video = AndroidScrcpyScreenStream(session: session)
        do {
            if captureFrames { _ = video.copyFrame() }
            try await video.start()
            return video
        } catch {
            video.stop()
            let message = L("Android video unavailable: \(String(describing: error)). Using screenshot preview.")
            // The feed tries video again, backing off, so a passing failure does not leave the
            // device on slow screenshots for good.
            let fallback = ScreenshotScreenStream(session: session, recoveryPolicy: .retryVideo,
                                                   statusMessage: message, stopOnError: true)
            if !Task.isCancelled { try? await fallback.start() }
            return fallback
        }
    }

    static func makeVideo(_ session: DeviceSession, captureFrames: Bool = false) async -> (any ScreenStream)? {
        let stream = AndroidScrcpyScreenStream(session: session)
        do {
            if captureFrames { _ = stream.copyFrame() }
            try await stream.start()
            return stream
        } catch {
            stream.stop()
            return nil
        }
    }
}
