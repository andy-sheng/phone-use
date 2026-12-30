import AVFoundation
import CoreMediaIO
import Foundation
import QuartzCore

@MainActor
public enum USBScreenCapture {
    /// Returns when the re-enumeration began.
    private static var preparation: Task<Date, Never>?

    /// Opting in makes wired iOS devices re-enumerate over USB, which drops their tunnel and every
    /// service connection through it. Call this before opening sessions. Runs off the main thread:
    /// the call waits five seconds for macOS's capture service when that hangs.
    public static func prepare() async {
        let task = preparation ?? Task.detached {
            let start = Date()
            var address = CMIOObjectPropertyAddress(
                mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            var allow: UInt32 = 1
            CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                      UInt32(MemoryLayout<UInt32>.size), &allow)
            return start
        }
        preparation = task
        _ = await task.value
    }

    /// Waits out the re-enumeration triggered by `prepare()`; observed to take about three seconds.
    public static func waitUntilSettled() async {
        guard let preparedAt = await preparation?.value else { return }
        let remaining = 4 - Date().timeIntervalSince(preparedAt)
        if remaining > 0 {
            try? await Task.sleep(for: .seconds(remaining))
        }
    }
}

@MainActor
final class USBScreenStream: ScreenStream {
    let kind = ScreenStreamKind.usb
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    var layer: CALayer { previewLayer }

    private let udid: String
    private let name: String
    private let captureSession = AVCaptureSession()
    private let starter: CaptureSessionStarter
    private let previewLayer: AVCaptureVideoPreviewLayer
    private let recordingSink = ScreenRecordingSink()
    private var recordingAvailable = false
    var canRecord: Bool { recordingAvailable }
    /// CoreMediaIO delivers upright frames that turn with the foreground interface.
    var presentsInterfaceOrientation: Bool { true }
    /// CoreMediaIO sends about 60 frames a second even for a still screen, and none at all
    /// while the iPhone's display is off.
    var sendsFramesContinuously: Bool { true }
    func copyFrame() -> CGImage? { recordingSink.frameCapture.copyFrame() }
    func copyPixelBuffer() -> CVPixelBuffer? { recordingSink.frameCapture.copyPixelBuffer() }
    nonisolated func copyLatestFrameSource() -> VideoFrameSource? {
        recordingSink.frameCapture.copyPixelBuffer().map { .pixels($0) }
    }
    nonisolated func addNewFrameObserver(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        recordingSink.frameCapture.addObserver(handler)
    }
    nonisolated func removeNewFrameObserver(_ token: UUID) {
        recordingSink.frameCapture.removeObserver(token)
    }

    func startRecording(to destination: URL) throws -> any ScreenRecordingSession {
        guard canRecord else { throw DeviceHubError.capabilityUnavailable(L("USB screen recording")) }
        return try recordingSink.start(to: destination)
    }

    init(udid: String, name: String) {
        self.udid = udid
        self.name = name
        starter = CaptureSessionStarter(captureSession)
        previewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
        previewLayer.videoGravity = .resize
    }

    func start() async throws {
        await USBScreenCapture.prepare()
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw DeviceHubError.capabilityUnavailable(L("camera access for USB screen capture was denied"))
        }
        guard !CaptureSessionStarter.isBlocked else { throw CaptureSessionStarter.notResponding }
        let device = try await findCaptureDevice()
        let input = try AVCaptureDeviceInput(device: device)
        captureSession.beginConfiguration()
        guard captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            throw DeviceHubError.capabilityUnavailable(L("USB screen capture input"))
        }
        captureSession.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        let owner = WeakBox(self)
        recordingSink.onFrameRate = { fps in
            Task { @MainActor in owner.value?.onFrame?(fps) }
        }
        output.setSampleBufferDelegate(recordingSink, queue: DispatchQueue(label: "phoneuse.usb.recording"))
        if captureSession.canAddOutput(output) {
            captureSession.addOutput(output)
            recordingAvailable = true
        }
        captureSession.commitConfiguration()
        try await starter.start()
    }

    func stop() {
        recordingSink.frameCapture.reset()
        starter.stop(keeping: previewLayer)
    }

    /// Capture devices show up asynchronously after `USBScreenCapture.prepare()`.
    private func findCaptureDevice() async throws -> AVCaptureDevice {
        let wanted = udid.replacingOccurrences(of: "-", with: "").lowercased()
        for _ in 0..<30 {
            let devices = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.external], mediaType: .muxed, position: .unspecified
            ).devices
            if let match = devices.first(where: {
                $0.uniqueID.replacingOccurrences(of: "-", with: "").lowercased() == wanted
            }) ?? devices.first(where: { $0.localizedName == name }) {
                return match
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        // macOS lists no device at all to an app opened while its capture service hangs.
        throw DeviceHubError.serviceFailed(
            L("This Mac did not find \(name) for screen capture. Reconnect its cable, or restart the Mac if that does not help"))
    }
}
