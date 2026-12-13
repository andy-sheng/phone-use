import PhoneUseRemote
import SwiftUI

/// The device's live screen with hardware buttons, keyboard, rotation and screenshots.
struct RemoteScreenView: View {
    @ObservedObject var connection: MacConnection
    @State private var keyboard = false
    @State private var videoSize = CGSize.zero

    private var screen: MacConnection.Screen? { connection.screen }
    private var capabilities: RemoteDeviceCapabilities? { screen?.capabilities }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ZStack {
                Color.black
                VideoSurface(connection: connection, keyboard: $keyboard, videoSize: $videoSize)
                    .opacity(capabilities == nil ? 0 : 1)
                overlay
            }
            .ignoresSafeArea(.container, edges: .horizontal)
            controlBar
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .overlay(alignment: .bottom) {
            if let notice = connection.notice {
                NoticeView(text: notice).padding(.bottom, 64)
            }
        }
        .animation(.smooth, value: connection.notice)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            keyboard = false
        }
        .onChange(of: capabilities?.keyboard) { _, available in
            if available != true { keyboard = false }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                keyboard = false
                connection.closeScreen()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("关闭")
            Spacer()
            VStack(spacing: 1) {
                Text(screen?.name ?? "").font(.subheadline.weight(.semibold))
                Text(connection.hostName).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                connection.send(.screenshot)
            } label: {
                Image(systemName: "camera")
                    .frame(width: 36, height: 36)
            }
            .disabled(capabilities == nil)
            .accessibilityLabel("截图")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .foregroundStyle(.white)
    }

    @ViewBuilder
    private var overlay: some View {
        if case .failed(let message) = connection.state {
            StatusView(systemImage: "wifi.exclamationmark", text: message, action: ("重新连接", connection.connect))
        } else if connection.state == .connecting {
            StatusView(systemImage: nil, text: "正在连接 \(connection.hostName)…")
        } else if let reason = screen?.closedReason {
            StatusView(systemImage: "rectangle.slash", text: reason, action: ("重新打开", connection.reopen))
        } else if screen?.isOpening == true {
            StatusView(systemImage: nil, text: "正在打开 \(screen?.name ?? "")…")
        }
    }

    private var controlBar: some View {
        let buttons = capabilities?.buttons ?? []
        return HStack(spacing: 0) {
            ForEach(Self.buttonOrder.filter { buttons.contains($0.name) }, id: \.name) { button in
                ControlButton(title: button.title, systemImage: button.symbol) {
                    connection.send(.press(button: button.name))
                }
            }
            if capabilities?.canRotate == true {
                ControlButton(title: "向左旋转", systemImage: "rotate.left") { connection.send(.rotate(.left)) }
                ControlButton(title: "向右旋转", systemImage: "rotate.right") { connection.send(.rotate(.right)) }
            }
            ControlButton(title: "键盘", systemImage: keyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                if let capabilities, !capabilities.keyboard {
                    connection.show(capabilities.keyboardUnavailableReason ?? "这台设备不支持键盘输入")
                } else {
                    keyboard.toggle()
                }
            }
        }
        .disabled(capabilities == nil)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .foregroundStyle(.white)
    }

    private static let buttonOrder: [(name: String, title: String, symbol: String)] = [
        ("back", "返回", "chevron.backward"),
        ("home", "主屏幕", "circle"),
        ("app_switch", "最近使用", "square.on.square"),
        ("volume_down", "音量 −", "speaker.wave.1"),
        ("volume_up", "音量 +", "speaker.wave.3"),
        ("lock", "锁定", "lock"),
    ]
}

private struct ControlButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18))
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}

private struct StatusView: View {
    let systemImage: String?
    let text: String
    var action: (title: String, run: () -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            if let systemImage {
                Image(systemName: systemImage).font(.largeTitle).foregroundStyle(.secondary)
            } else {
                ProgressView().tint(.white)
            }
            Text(text)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
            if let action {
                Button(action.title, action: action.run).buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
    }
}
