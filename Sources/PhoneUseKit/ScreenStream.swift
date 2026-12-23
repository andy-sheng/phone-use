import Foundation
import CoreGraphics
import CoreVideo
import QuartzCore

public enum ScreenStreamKind: String, Sendable {
    case mirror = "Mirror"
    case usb = "USB video"
    case scrcpy = "Android video"
    case simulator = "Simulator display"
    case screenshots = "Screenshots"

    /// The name in the app's language.
    public var title: String {
        switch self {
        case .mirror: L("Mirror")
        case .usb: L("USB video")
        case .scrcpy: L("Android video")
        case .simulator: L("Simulator display")
        case .screenshots: L("Screenshots")
        }
    }
}

public enum ScreenStreamRecoveryPolicy: Equatable, Sendable {
    case none
    case retryVideo
}

/// Platform-neutral display surface and lifecycle. Platform providers own transport selection.
@MainActor
public protocol ScreenStream: AnyObject {
    var kind: ScreenStreamKind { get }
    var layer: CALayer { get }
    var recoveryPolicy: ScreenStreamRecoveryPolicy { get }
    var statusMessage: String? { get }
    var onFrame: ((Double) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    var canRecord: Bool { get }
    func startRecording(to destination: URL) throws -> any ScreenRecordingSession
    func start() async throws
    func stop()
    /// Copies the latest video frame without issuing a device screenshot request.
    /// Returns nil until a frame is available. Callers should limit their sampling rate.
    func copyFrame() -> CGImage?
    /// Retains the latest decoded pixels, avoiding a CPU image copy for video encoders.
    /// Never modify the returned buffer. Streams without pixel-buffer output return nil.
    func copyPixelBuffer() -> CVPixelBuffer?
    /// Whether frames already follow the device's interface orientation, such as USB screen
    /// capture of a physical iPhone. Other streams deliver the native portrait framebuffer.
    var presentsInterfaceOrientation: Bool { get }
    /// Whether frames keep coming while the screen is still, so a pause means the device stopped
    /// sending them, as an iPhone does once its display turns off. Streams that send frames only
    /// on change return false.
    var sendsFramesContinuously: Bool { get }
    /// Whether the stream is connected but has sent nothing because the device's display is off.
    /// Its first frame comes once the display wakes, so clients show the screen as off until then.
    var awaitsDisplayWake: Bool { get }
    /// Thread-safe latest frame reader for off-main-actor encoders, when supported by the stream.
    nonisolated func copyLatestFrameSource() -> VideoFrameSource?
    /// Registers a callback invoked on the stream's delivery queue whenever a new frame arrives.
    nonisolated func addNewFrameObserver(_ handler: @escaping @Sendable () -> Void) -> UUID?
    nonisolated func removeNewFrameObserver(_ token: UUID)
}

public extension ScreenStream {
    func copyFrame() -> CGImage? { nil }
    func copyPixelBuffer() -> CVPixelBuffer? { nil }
    var recoveryPolicy: ScreenStreamRecoveryPolicy { .none }
    var statusMessage: String? { nil }
    var canRecord: Bool { false }
    var presentsInterfaceOrientation: Bool { false }
    var sendsFramesContinuously: Bool { false }
    var awaitsDisplayWake: Bool { false }
    nonisolated func copyLatestFrameSource() -> VideoFrameSource? { nil }
    nonisolated func addNewFrameObserver(_ handler: @escaping @Sendable () -> Void) -> UUID? { nil }
    nonisolated func removeNewFrameObserver(_ token: UUID) {}
    func startRecording(to destination: URL) throws -> any ScreenRecordingSession {
        throw DeviceHubError.capabilityUnavailable(L("Recording this screen stream"))
    }
}

@MainActor
public func prepareScreenSession(for device: DeviceSummary) async {
    if device.isAndroid {
        await AndroidScreenStreamProvider.prepare(device)
    } else if device.isSimulator {
        // No USB capture to settle; an existing in-process session can be reused.
    } else {
        await IOSScreenStreamProvider.prepare(device)
    }
}

@MainActor
public func makeScreenStream(for session: DeviceSession, captureFrames: Bool = false) async -> any ScreenStream {
    if session.device.isAndroid { return await AndroidScreenStreamProvider.makeStream(session, captureFrames: captureFrames) }
    if session.device.isSimulator { return await SimulatorScreenStreamProvider.makeStream(session) }
    return await IOSScreenStreamProvider.makeStream(session, captureFrames: captureFrames)
}

@MainActor
public func makeVideoScreenStream(for session: DeviceSession, captureFrames: Bool = false) async -> (any ScreenStream)? {
    if session.device.isAndroid { return await AndroidScreenStreamProvider.makeVideo(session, captureFrames: captureFrames) }
    if session.device.isSimulator { return await SimulatorScreenStreamProvider.makeVideo(session) }
    return await IOSScreenStreamProvider.makeVideo(session, captureFrames: captureFrames)
}
