import CoreGraphics
import Foundation
import PhoneUseRemote

/// Remote clients see the daemon's devices and join the same screen feeds as the Mac preview.
@MainActor
final class FeedRemoteBackend: RemoteDeviceBackend {
    private let feeds: ScreenFeedCenter
    private let prepare: @MainActor () async throws -> Void

    init(feeds: ScreenFeedCenter? = nil, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.feeds = feeds ?? .shared
        self.prepare = prepare
    }

    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        try await prepare()
        return try await DeviceHub.shared.deviceUpdates()
    }

    func open(_ device: DeviceSummary) async throws -> any RemoteScreen {
        try await prepare()
        let lease = feeds.acquire(device, options: .capturesFrames)
        do {
            try await lease.connect()
        } catch {
            lease.release()
            throw error
        }
        return FeedRemoteScreen(lease: lease)
    }
}

/// One remote client's hold on a device's shared screen feed.
@MainActor
final class FeedRemoteScreen: RemoteScreen {
    private let lease: ScreenFeedLease
    private var feed: ScreenFeed { lease.feed }
    var onEvent: (@MainActor (RemoteScreenEvent) -> Void)?

    init(lease: ScreenFeedLease) {
        self.lease = lease
        lease.observe { [weak self] event in self?.handle(event) }
    }

    var device: DeviceSummary { feed.device }

    var capabilities: RemoteDeviceCapabilities {
        let buttons: [HardwareButton] = device.isAndroid
            ? [.back, .home, .appSwitch, .volumeUp, .volumeDown, .lock]
            : [.home, .lock, .volumeUp, .volumeDown]
        // Every platform takes hardware keys and pasted text, including iOS before 27.
        return RemoteDeviceCapabilities(buttons: buttons.map(\.rawValue), canRotate: feed.canRotate, keyboard: true,
                                        keyboardUnavailableReason: nil)
    }

    var uprightSize: (width: Int, height: Int)? {
        feed.geometry.map { (Int($0.display.pixelWidth), Int($0.display.pixelHeight)) }
    }

    var frameRotation: DeviceOrientation { feed.frameRotation }
    var previewOrientation: DeviceOrientation { feed.geometry?.previewOrientation ?? .portrait }
    var isChangingGeometry: Bool { feed.isChangingGeometry }

    func latestFrame() -> VideoFrameSource? {
        feed.stream.flatMap { VideoFrameSource.latest(from: $0) }
    }

    func touch(_ phase: TouchPhase, x: Double, y: Double) {
        feed.session?.touch(phase, x: x, y: y)
    }

    func enqueueKeystroke(_ key: DeviceKeystroke) {
        feed.session?.enqueueKeystroke(key)
    }

    func typeText(_ text: String) async throws {
        try await liveSession().typeText(text)
    }

    func press(_ button: HardwareButton) async throws {
        try await liveSession().press(button)
    }

    func rotate(_ direction: DeviceRotationDirection) async throws {
        try await feed.changeGeometry(.rotation(direction))
    }

    func screenshot() async throws -> CGImage {
        let session = try liveSession()
        let orientation = previewOrientation
        return try orientation.image(await session.screenshot())
    }

    func close() {
        onEvent = nil
        lease.release()
    }

    private func liveSession() throws -> DeviceSession {
        guard let session = feed.session else { throw DeviceHubError.deviceNotReady("设备画面正在重新连接") }
        return session
    }

    private func handle(_ event: ScreenFeedEvent) {
        switch event {
        case .streamChanged: onEvent?(.streamChanged)
        case .streamError(let message), .touchError(let message): onEvent?(.notice(message))
        case .phase(.preparing): onEvent?(.notice("正在重新连接画面…"))
        case .phase(.failed(let message)): onEvent?(.ended(message))
        case .ended: onEvent?(.ended("设备会话已在 Mac 上关闭"))
        default: break
        }
    }
}
