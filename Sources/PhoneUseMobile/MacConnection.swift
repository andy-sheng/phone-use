import Foundation
import Photos
import PhoneUseRemote

/// Receives the open device's video.
@MainActor
protocol VideoSink: AnyObject {
    func enqueue(_ packet: RemoteVideoPacket)
    func reset()
}

/// One session with a paired Mac: its devices and the device this iPhone shows.
@MainActor
final class MacConnection: ObservableObject {
    enum State: Equatable {
        case connecting
        case connected
        case failed(String)
    }

    /// The device shown full screen.
    struct Screen: Equatable, Identifiable {
        let deviceID: String
        let name: String
        let platform: RemoteDevice.Platform
        var capabilities: RemoteDeviceCapabilities?
        /// Set when the Mac stops showing the device; the view offers to open it again.
        var closedReason: String?

        var id: String { deviceID }
        var isOpening: Bool { capabilities == nil && closedReason == nil }
    }

    @Published private(set) var state = State.connecting
    @Published private(set) var hostName: String
    @Published private(set) var devices: [RemoteDevice] = []
    @Published private(set) var hasDeviceList = false
    @Published var screen: Screen?
    @Published private(set) var notice: String?

    let host: RemoteHost
    weak var video: VideoSink?
    private let store: HostStore
    private var session: RemoteSession?
    private var events: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    init(host: RemoteHost, store: HostStore) {
        self.host = host
        self.store = store
        hostName = host.hostName
    }

    func connect() {
        events?.cancel()
        session?.close()
        session = nil
        state = .connecting
        events = Task { [weak self] in
            guard let self else { return }
            do {
                let session = try await store.connect(to: host)
                guard !Task.isCancelled else { session.close(); return }
                self.session = session
                hostName = session.hostName
                state = .connected
                session.post(.subscribeDevices)
                // Picks up where it left off after a dropped connection.
                if let screen {
                    video?.reset()
                    self.screen?.closedReason = nil
                    self.screen?.capabilities = nil
                    session.post(.open(deviceID: screen.deviceID))
                }
                for try await event in session.events {
                    handle(event)
                }
                if !Task.isCancelled { state = .failed("与 \(hostName) 的连接已断开") }
            } catch {
                if !Task.isCancelled { state = .failed(String(describing: error)) }
            }
        }
    }

    func disconnect() {
        events?.cancel()
        events = nil
        session?.close()
        session = nil
    }

    /// Reconnects after the app returns to the foreground, when the system dropped the connection.
    func resume() {
        if case .failed = state { connect() }
    }

    func open(_ device: RemoteDevice) {
        video?.reset()
        screen = Screen(deviceID: device.id, name: device.name, platform: device.platform)
        session?.post(.open(deviceID: device.id))
    }

    func reopen() {
        guard let screen else { return }
        video?.reset()
        self.screen?.closedReason = nil
        self.screen?.capabilities = nil
        session?.post(.open(deviceID: screen.deviceID))
    }

    func closeScreen() {
        if screen != nil { session?.post(.close) }
        screen = nil
    }

    func send(_ message: ClientMessage) {
        session?.post(message)
    }

    func requestKeyFrame() {
        session?.post(.keyframe)
    }

    func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.notice = nil }
        }
    }

    private func handle(_ event: RemoteSession.Event) {
        switch event {
        case .message(let message):
            switch message {
            case .devices(let list):
                devices = list
                hasDeviceList = true
            case let .opened(deviceID, _, _, capabilities):
                guard screen?.deviceID == deviceID else { return }
                screen?.capabilities = capabilities
                screen?.closedReason = nil
            case let .closed(deviceID, reason):
                guard screen?.deviceID == deviceID else { return }
                screen?.closedReason = reason ?? "设备画面已关闭"
            case .notice(let text):
                show(text)
            case let .error(text, fatal):
                if fatal { state = .failed(text) } else { show(text) }
            case .challenge, .welcome, .paired:
                break
            }
        case .video(let packet):
            guard screen?.capabilities != nil else { return }
            video?.enqueue(packet)
        case .screenshot(let screenshot):
            save(screenshot.png)
        }
    }

    private func save(_ png: Data) {
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                show("没有添加到照片的权限，请在“设置”中允许 PhoneUse")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: png, options: nil)
                }
                show("截图已存入照片")
            } catch {
                show("保存截图失败：\(error.localizedDescription)")
            }
        }
    }
}
