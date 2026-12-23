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
            Preset(L("Foldable, unfolded"), 1812, 2176),
            Preset(L("Tablet"), 1600, 2560),
        ] : [
            Preset("iPhone SE", 375, 667),
            Preset("iPhone", 402, 874),
            Preset("iPhone Pro Max", 440, 956),
            Preset("iPad mini", 744, 1133),
            Preset(L("iPad 11-inch"), 834, 1194),
            Preset(L("iPhone landscape"), 874, 402),
        ]
    }

    private var unit: String { isAndroid ? L("pixels") : L("points") }

    var body: some View {
        Menu {
            Section(isAndroid ? L("Display Size (Pixels)") : L("App Window Size (Points)")) {
                ForEach(Self.presets(android: isAndroid)) { preset in
                    Toggle("\(preset.name)　\(preset.size.description)", isOn: Binding {
                        screen.screenSize == preset.size
                    } set: { chosen in
                        if chosen { screen.setScreenSize(preset.size) }
                    })
                }
            }
            Divider()
            Button(L("Custom Size…"), action: beginEditing)
            Button(L("Restore Original Size")) { screen.setScreenSize(nil) }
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
        .help(screen.screenSize.map { L("Screen size: \($0.description) \(unit)") } ?? L("Change screen size"))
        .accessibilityLabel(L("Screen size"))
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
            Text(isAndroid ? L("Display Size") : L("App Window Size")).font(.headline)
            HStack(spacing: 6) {
                TextField(L("Width"), text: $width).frame(width: 72)
                Text("×")
                TextField(L("Height"), text: $height).frame(width: 72)
                Text(unit).foregroundStyle(.secondary)
            }
            .textFieldStyle(.roundedBorder)
            .onSubmit(apply)
            Text(isAndroid
                 ? L("Sets the display size as width × height with the device upright. It is restored when the preview disconnects.")
                 : L("The foreground app moves into a resizable window. The app may adjust the actual size to its own limits. It is restored when the preview disconnects."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading)
            HStack {
                Spacer()
                Button(L("Apply"), action: apply)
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
