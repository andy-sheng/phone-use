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
        CommandMenu(L("Devices")) {
            Section {
                press(L("Home"), "home", "h", [.command, .shift])
                press(L("Back"), "back", "[", .command)
                press(L("Recents"), "app_switch", "h", [.command, .shift, .control])
                press(L("Lock"), "lock", "l", .command)
                press(L("Volume Up"), "volume_up")
                press(L("Volume Down"), "volume_down")
                press(L("Action Button"), "action")
                press(L("Camera Control"), "camera_control")
                press("Siri", "siri")
                press(L("Take Screenshot on Device"), "screenshot")
            }
            Section {
                command(L("Rotate Left"), .rotate(.left), enabled: screen?.canRotate == true)
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                command(L("Rotate Right"), .rotate(.right), enabled: screen?.canRotate == true)
                    .keyboardShortcut(.rightArrow, modifiers: .command)
            }
            Section {
                command(L("Save Screenshot"), .screenshot)
                    .keyboardShortcut("s", modifiers: .command)
                command(screen?.isRecording == true ? L("Stop Recording") : L("Record Screen"), .toggleRecording)
                    .keyboardShortcut("r", modifiers: .command)
            }
            Section {
                command(screen?.keyboardShown == true ? L("Hide Keyboard") : L("Show Keyboard"), .toggleKeyboard)
                    .keyboardShortcut("k", modifiers: .command)
                command(L("Paste to Device"), .paste)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                command(L("Copy from Device"), .copy)
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                command(screen?.soundPlaying == true ? L("Turn Off Sound") : L("Play Device Sound"), .toggleSound,
                        enabled: screen?.canPlaySound == true)
            }
            if let screen, screen.devices.count > 1 {
                Section(L("Control")) {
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
            Section(L("Layout")) {
                ForEach(RemoteLayoutChoice.allCases) { choice in
                    Toggle(choice.title, isOn: Binding(get: { screen?.layout == choice && screen?.minimized != true },
                                                       set: { _ in screen?.perform(.setLayout(choice)) }))
                        .disabled(screen?.layout == nil)
                }
                Button(screen?.layout == nil || screen?.layout == .focused || screen?.minimized == true ? L("Enter Stage") : L("Exit Stage")) {
                    screen?.perform(.toggleStage)
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(screen?.layout == nil)
                Button(L("Switch Stage Style")) { screen?.perform(.toggleStageStyle) }
                    .keyboardShortcut("0", modifiers: [.command, .shift])
                    .disabled(screen?.layout == nil)
            }
            Section {
                Button(L("Add Devices…")) { screen?.perform(.addDevices) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(screen == nil)
                Button(screen?.isFullScreen == true ? L("Exit Full Screen") : L("Full Screen")) { screen?.perform(.toggleFullScreen) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(screen == nil)
                Button(L("Minimize to Floating Window")) { screen?.perform(.minimize) }
                    .disabled(screen?.canMinimize != true)
                Button(L("Close Device Screen")) { screen?.perform(.close) }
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
