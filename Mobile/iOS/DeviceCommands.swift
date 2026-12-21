import PhoneUseRemote
import SwiftUI

/// What the menu bar and hardware keyboard shortcuts can do to the devices a window shows. The
/// shortcuts follow Simulator's where it has one, so they come naturally to developers.
struct RemoteScreenCommands {
    struct Device {
        let id: String
        let name: String
    }

    var buttons: [String]
    var canRotate: Bool
    var isOpen: Bool
    var isRecording: Bool
    var keyboardShown: Bool
    var canPlaySound: Bool
    var soundPlaying: Bool
    var isFullScreen: Bool
    /// Whether the devices can shrink into small windows; not in a window of their own.
    var canMinimize: Bool
    /// What fills the screen, once several devices are shown.
    var layout: RemoteLayoutChoice?
    /// The devices float in small windows over the device list, and none fills the screen.
    var minimized = false
    var devices: [Device]
    var focusedID: String?
    var perform: (RemoteScreenCommand) -> Void
}

enum RemoteScreenCommand {
    case press(String)
    case rotate(RemoteRotation)
    case screenshot
    case toggleRecording
    case toggleKeyboard
    case paste
    case copy
    case toggleSound
    case focus(String)
    case toggleFullScreen
    case minimize
    case setLayout(RemoteLayoutChoice)
    /// The stage in its last style, or the focused device alone.
    case toggleStage
    /// The stage's other style.
    case toggleStageStyle
    case addDevices
    case close
}

extension FocusedValues {
    /// The device screen of the window in front.
    @Entry var remoteScreen: RemoteScreenCommands?
}

/// The Device menu: in the iPad's menu bar, and its shortcuts in the list shown while ⌘ is held.
struct DeviceCommands: Commands {
    @FocusedValue(\.remoteScreen) private var screen

    var body: some Commands {
        CommandMenu("设备") {
            Section {
                press("主屏幕", "home", "h", [.command, .shift])
                press("返回", "back", "[", .command)
                press("最近使用", "app_switch", "h", [.command, .shift, .control])
                press("锁定", "lock", "l", .command)
                press("提高音量", "volume_up")
                press("降低音量", "volume_down")
            }
            Section {
                command("向左旋转", .rotate(.left), enabled: screen?.canRotate == true)
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                command("向右旋转", .rotate(.right), enabled: screen?.canRotate == true)
                    .keyboardShortcut(.rightArrow, modifiers: .command)
            }
            Section {
                command("保存截图", .screenshot)
                    .keyboardShortcut("s", modifiers: .command)
                command(screen?.isRecording == true ? "停止录屏" : "录制屏幕", .toggleRecording)
                    .keyboardShortcut("r", modifiers: .command)
            }
            Section {
                command(screen?.keyboardShown == true ? "收起键盘" : "显示键盘", .toggleKeyboard)
                    .keyboardShortcut("k", modifiers: .command)
                command("粘贴到设备", .paste)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                command("从设备拷贝", .copy)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                command(screen?.soundPlaying == true ? "关闭声音" : "播放设备声音", .toggleSound,
                        enabled: screen?.canPlaySound == true)
            }
            if let screen, screen.devices.count > 1 {
                Section("操控") {
                    ForEach(Array(screen.devices.enumerated()), id: \.element.id) { index, device in
                        let item = Toggle(device.name, isOn: Binding(get: { screen.focusedID == device.id },
                                                                     set: { _ in screen.perform(.focus(device.id)) }))
                        if index < 9 {
                            item.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                        } else {
                            item
                        }
                    }
                }
            }
            Section("布局") {
                ForEach(RemoteLayoutChoice.allCases) { choice in
                    Toggle(choice.title, isOn: Binding(get: { screen?.layout == choice && screen?.minimized != true },
                                                       set: { _ in screen?.perform(.setLayout(choice)) }))
                        .disabled(screen?.layout == nil)
                }
                Button(screen?.layout == nil || screen?.layout == .focused || screen?.minimized == true ? "进入舞台" : "退出舞台") {
                    screen?.perform(.toggleStage)
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(screen?.layout == nil)
                Button("切换舞台样式") { screen?.perform(.toggleStageStyle) }
                    .keyboardShortcut("0", modifiers: [.command, .shift])
                    .disabled(screen?.layout == nil)
            }
            Section {
                Button("添加设备…") { screen?.perform(.addDevices) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(screen == nil)
                Button(screen?.isFullScreen == true ? "退出全屏" : "全屏") { screen?.perform(.toggleFullScreen) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(screen == nil)
                Button("缩小为小窗") { screen?.perform(.minimize) }
                    .disabled(screen?.canMinimize != true)
                Button("关闭设备画面") { screen?.perform(.close) }
                    .disabled(screen == nil)
            }
        }
    }

    /// A device button, available when the focused device has it.
    @ViewBuilder
    private func press(_ title: String, _ button: String, _ key: KeyEquivalent? = nil,
                       _ modifiers: EventModifiers = .command) -> some View {
        let item = command(title, .press(button), enabled: screen?.buttons.contains(button) == true)
        if let key {
            item.keyboardShortcut(key, modifiers: modifiers)
        } else {
            item
        }
    }

    /// Acts on the focused device once its picture is open.
    private func command(_ title: String, _ command: RemoteScreenCommand, enabled: Bool = true) -> some View {
        Button(title) { screen?.perform(command) }
            .disabled(screen?.isOpen != true || !enabled)
    }
}
