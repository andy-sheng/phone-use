import PhoneUseKit
import SwiftUI

/// Common screen sizes and a custom one for the device in the preview. A simulator moves its
/// foreground app into a resizable scene, like Resize Mode in Xcode's DeviceHub; Android changes
/// its display size. Either reverts when the preview ends.
struct ScreenSizeControl: View {
    @ObservedObject var screen: ScreenModel
    let isAndroid: Bool
    @State private var editing = false
    @State private var width = ""
    @State private var height = ""

    struct Preset: Identifiable {
        let name: String
        let size: DeviceScreenSize
        var id: DeviceScreenSize { size }

        init(_ name: String, _ width: Int, _ height: Int) {
            self.name = name
            // Every preset is within DeviceScreenSize's range.
            size = try! DeviceScreenSize(width: width, height: height)
        }
    }

    /// Simulator scenes in points; Android displays in pixels, in their natural orientation.
    static func presets(android: Bool) -> [Preset] {
        android ? [
            Preset("HD", 720, 1280),
            Preset("Full HD", 1080, 1920),
            Preset("Full HD+", 1080, 2400),
            Preset("QHD+", 1440, 3200),
            Preset("折叠屏展开", 1812, 2176),
            Preset("平板", 1600, 2560),
        ] : [
            Preset("iPhone SE", 375, 667),
            Preset("iPhone", 402, 874),
            Preset("iPhone Pro Max", 440, 956),
            Preset("iPad mini", 744, 1133),
            Preset("iPad 11 英寸", 834, 1194),
            Preset("iPhone 横屏", 874, 402),
        ]
    }

    private var unit: String { isAndroid ? "像素" : "点" }

    var body: some View {
        Menu {
            Section(isAndroid ? "显示尺寸（像素）" : "App 窗口尺寸（点）") {
                ForEach(Self.presets(android: isAndroid)) { preset in
                    Toggle("\(preset.name)　\(preset.size.description)", isOn: Binding {
                        screen.screenSize == preset.size
                    } set: { chosen in
                        if chosen { screen.setScreenSize(preset.size) }
                    })
                }
            }
            Divider()
            Button("自定义尺寸…", action: beginEditing)
            Button("恢复原始尺寸") { screen.setScreenSize(nil) }
                .disabled(screen.screenSize == nil)
        } label: {
            Image(systemName: "aspectratio")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 36, height: 32)
                .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(screen.screenSize == nil ? Color.primary : Color.accentColor)
        .help(screen.screenSize.map { "屏幕尺寸：\($0.description) \(unit)" } ?? "调整屏幕尺寸")
        .accessibilityLabel("屏幕尺寸")
        .accessibilityIdentifier("device.screenSize")
        .popover(isPresented: $editing, arrowEdge: .bottom) { editor }
    }

    private func beginEditing() {
        if let size = screen.screenSize {
            width = String(size.width)
            height = String(size.height)
        } else if let display = screen.display {
            width = String(Int((isAndroid ? display.pixelWidth : display.pointWidth).rounded()))
            height = String(Int((isAndroid ? display.pixelHeight : display.pointHeight).rounded()))
        }
        editing = true
    }

    private var customSize: DeviceScreenSize? {
        guard let width = Int(width.trimmingCharacters(in: .whitespaces)),
              let height = Int(height.trimmingCharacters(in: .whitespaces)) else { return nil }
        return try? DeviceScreenSize(width: width, height: height)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isAndroid ? "显示尺寸" : "App 窗口尺寸").font(.headline)
            HStack(spacing: 6) {
                TextField("宽", text: $width).frame(width: 72)
                Text("×")
                TextField("高", text: $height).frame(width: 72)
                Text(unit).foregroundStyle(.secondary)
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit(apply)
            Text(isAndroid
                 ? "按设备竖直时的宽 × 高设置显示尺寸，断开预览后恢复。"
                 : "前台 App 移到一个可调尺寸的窗口中，App 可能按自身限制调整实际尺寸。断开预览后恢复。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading)
            HStack {
                Spacer()
                Button("应用", action: apply)
                    .glassButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(customSize == nil)
            }
        }
        .padding(16)
    }

    private func apply() {
        guard let size = customSize else { return }
        editing = false
        screen.setScreenSize(size)
    }
}
