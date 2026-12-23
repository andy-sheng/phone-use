import CoreGraphics
import Foundation
import PhoneUseRemote

/// Remote clients see the daemon's devices and join the same screen feeds as the Mac preview.
@MainActor
final class FeedRemoteBackend: RemoteDeviceBackend {
    private let feeds: ScreenFeedCenter
    private let audio = RemoteAudioFeeds()
    private let prepare: @MainActor () async throws -> Void

    init(feeds: ScreenFeedCenter? = nil, prepare: @escaping @MainActor () async throws -> Void = {}) {
        self.feeds = feeds ?? .shared
        self.prepare = prepare
    }

    /// The daemon's devices, followed by installed Android emulators that are not running.
    func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        try await prepare()
        let updates = try await DeviceHub.shared.deviceUpdates()
        let catalog = AndroidEmulatorCatalog { try await DeviceHub.shared.androidADBPath() }
        return AsyncStream { continuation in
            let task = Task { @MainActor in
                var latest: [DeviceSummary] = []
                var refreshing: Task<Void, Never>?
                for await devices in updates {
                    latest = devices
                    continuation.yield(catalog.listing(devices))
                    guard refreshing == nil else { continue }
                    refreshing = Task { @MainActor in
                        // Later updates while this runs are listed again once it finishes.
                        while true {
                            let current = latest
                            let changed = await catalog.refresh(current)
                            if changed || current != latest { continuation.yield(catalog.listing(latest)) }
                            if current == latest { break }
                        }
                        refreshing = nil
                    }
                }
                refreshing?.cancel()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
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
        return FeedRemoteScreen(lease: lease, audio: audio)
    }

    func screenState(of device: DeviceSummary) async -> DeviceScreenState? {
        await DeviceHub.shared.frequentScreenState(for: device)
    }

    func start(_ device: DeviceSummary) async throws -> String {
        try await prepare()
        if let avd = device.stoppedAVDName {
            let adb = try await DeviceHub.shared.androidADBPath()
            guard let emulator = AndroidEmulators.emulatorPath(adb: adb) else {
                throw DeviceHubError.capabilityUnavailable(L("The Android SDK emulator tool (not found on the Mac)"))
            }
            return try await AndroidEmulators.start(avd, emulator: emulator, adb: adb,
                                                    logDirectory: PhoneUseConfiguration.current.logDirectory)
        }
        // A stale session for a powered-off simulator must not outlive its boot.
        await feeds.terminate(deviceID: device.id)
        await DeviceHub.shared.closeSession(for: device.id)
        if device.isHibernated { return try await SimulatorSnapshots.resume(device).device }
        try await SimulatorLifecycle.start(device)
        return device.id
    }
}

/// One remote client's hold on a device's shared screen feed.
@MainActor
final class FeedRemoteScreen: RemoteScreen {
    private let lease: ScreenFeedLease
    private var feed: ScreenFeed { lease.feed }
    private let videoSource = RemoteVideoFrameSource()
    private let audioFeeds: RemoteAudioFeeds
    var onEvent: (@MainActor (RemoteScreenEvent) -> Void)?

    init(lease: ScreenFeedLease, audio: RemoteAudioFeeds) {
        self.lease = lease
        audioFeeds = audio
        videoSource.update(stream: lease.feed.stream, rotation: lease.feed.frameRotation)
        lease.observe { [weak self] event in self?.handle(event) }
    }

    var device: DeviceSummary { feed.device }

    var capabilities: RemoteDeviceCapabilities {
        let buttons: [HardwareButton] = device.isAndroid
            ? [.back, .home, .appSwitch, .volumeUp, .volumeDown, .lock]
            : [.home, .lock, .volumeUp, .volumeDown]
        // Every platform takes hardware keys and pasted text, including iOS before 27.
        // scrcpy captures sound from Android 11; an unknown version is tried and reports why it failed.
        let audio = device.isAndroid && (device.osMajorVersion == 0 || device.osMajorVersion >= 11)
        // Android video starts on a sleeping display and shows it once it wakes; Home does not wake it.
        return RemoteDeviceCapabilities(buttons: buttons.map(\.rawValue), canRotate: feed.canRotate, keyboard: true,
                                        keyboardUnavailableReason: nil, clipboard: true, audio: audio,
                                        wake: device.isAndroid)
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

    nonisolated func makeVideoFrameSource() -> RemoteVideoFrameSource? {
        videoSource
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

    func clipboardText() async throws -> String {
        try await liveSession().clipboardText()
    }

    func press(_ button: HardwareButton) async throws {
        try await liveSession().press(button)
    }

    func wake() async throws {
        try await liveSession().wakeScreen()
    }

    func rotate(_ direction: DeviceRotationDirection) async throws {
        try await feed.changeGeometry(.rotation(direction))
    }

    func screenshot() async throws -> CGImage {
        let session = try liveSession()
        let orientation = previewOrientation
        return try orientation.image(await session.screenshot())
    }

    func audio() -> AsyncThrowingStream<DeviceAudioPacket, Error> {
        let feed = feed
        return audioFeeds.listen(to: device.id) {
            guard let session = feed.session else { throw DeviceHubError.deviceNotReady(L("The device screen is reconnecting")) }
            return try await session.androidAudio()
        }
    }

    func close() {
        onEvent = nil
        videoSource.stop()
        lease.release()
    }

    private func liveSession() throws -> DeviceSession {
        guard let session = feed.session else { throw DeviceHubError.deviceNotReady(L("The device screen is reconnecting")) }
        return session
    }

    private func handle(_ event: ScreenFeedEvent) {
        switch event {
        case .streamWillChange:
            videoSource.update(stream: nil, rotation: feed.frameRotation)
        case .streamChanged:
            videoSource.update(stream: feed.stream, rotation: feed.frameRotation)
            onEvent?(.streamChanged)
        case .geometry:
            videoSource.update(stream: feed.stream, rotation: feed.frameRotation)
        case .streamError(let message), .touchError(let message): onEvent?(.notice(message))
        case .phase(.preparing): onEvent?(.notice(L("Reconnecting to the screen…")))
        case .phase(.failed(let message)): onEvent?(.ended(message))
        case .ended: onEvent?(.ended(L("The device session was closed on the Mac")))
        default: break
        }
    }
}
