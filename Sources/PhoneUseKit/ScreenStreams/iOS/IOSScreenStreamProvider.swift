import Foundation

@MainActor
enum IOSScreenStreamProvider {
    static func prepare(_ device: DeviceSummary) async {
        if device.isWired {
            await USBScreenCapture.prepare()
            await USBScreenCapture.waitUntilSettled()
        }
        await DeviceHub.shared.closeSession(for: device.udid)
    }

    static func makeStream(_ session: DeviceSession, captureFrames: Bool = false) async -> any ScreenStream {
        let video = await startFirst(candidates(for: session), device: session.device, captureFrames: captureFrames)
        if let stream = video.stream { return stream }
        // Wi-Fi devices without Mirror always use screenshots, so only a USB failure is worth a notice.
        let message = video.usbError.map {
            L("USB video unavailable: \(String(describing: $0)). Using screenshot preview.")
        }
        let fallback = ScreenshotScreenStream(session: session, recoveryPolicy: .retryVideo,
                                              statusMessage: message, stopOnError: false)
        try? await fallback.start()
        return fallback
    }

    static func makeVideo(_ session: DeviceSession, captureFrames: Bool = false) async -> (any ScreenStream)? {
        await startFirst(candidates(for: session), device: session.device, captureFrames: captureFrames).stream
    }

    private static func candidates(for session: DeviceSession) -> [any ScreenStream] {
        var candidates: [any ScreenStream] = []
        if session.device.osMajorVersion >= 27 { candidates.append(MirrorScreenStream(session: session)) }
        if session.device.isWired {
            candidates.append(USBScreenStream(udid: session.device.udid, name: session.device.name))
        }
        return candidates
    }

    /// The first candidate that starts, or why USB video did not.
    static func startFirst(_ candidates: [any ScreenStream], device: DeviceSummary,
                           captureFrames: Bool) async -> (stream: (any ScreenStream)?, usbError: (any Error)?) {
        var usbError: (any Error)?
        for candidate in candidates {
            guard !Task.isCancelled else { break }
            do {
                if captureFrames { _ = candidate.copyFrame() }
                try await Diagnostics.operation("preview.video.start", ["device": Diagnostics.deviceID(device.udid),
                                                                        "kind": String(describing: candidate.kind)]) {
                    try await candidate.start()
                }
                return (candidate, nil)
            } catch {
                candidate.stop()
                FileHandle.standardError.write(Data("\(candidate.kind.rawValue) unavailable: \(error)\n".utf8))
                if candidate.kind == .usb { usbError = error }
            }
        }
        return (nil, usbError)
    }
}
