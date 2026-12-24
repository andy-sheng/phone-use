import AppKit
import PhoneUseKit
import SwiftUI
import UniformTypeIdentifiers

/// The clipboard as of the last read. A late reply for a hidden panel or an old selection is dropped.
@MainActor
final class DeviceClipboardModel: ObservableObject {
    @Published private(set) var clipboard: DeviceClipboard?
    /// Scaled-down images by the index of their item.
    @Published private(set) var previews: [Int: CGImage] = [:]
    @Published private(set) var error: String?
    @Published private(set) var updatedAt: Date?
    @Published private(set) var isReading = false
    private var deviceID: String?
    private var generation = UUID()

    func clear() {
        generation = UUID()
        deviceID = nil
        clipboard = nil
        previews = [:]
        error = nil
        updatedAt = nil
        isReading = false
    }

    func read(deviceID: String, _ read: @MainActor () async throws -> DeviceClipboard?) async {
        guard !Task.isCancelled else { return }
        if self.deviceID != deviceID { clear() }
        self.deviceID = deviceID
        let token = UUID()
        generation = token
        isReading = true
        defer { if generation == token { isReading = false } }
        do {
            let result = try await read()
            let previews = await Self.previews(of: result)
            guard generation == token, !Task.isCancelled else { return }
            clipboard = result
            self.previews = previews
            updatedAt = result == nil ? nil : Date()
            error = result == nil ? L("The device connection has ended. Reconnect.") : nil
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            self.error = String(describing: error)
        }
    }

    /// Decoding a photo takes long enough to stall the window.
    private nonisolated static func previews(of clipboard: DeviceClipboard?) async -> [Int: CGImage] {
        var previews: [Int: CGImage] = [:]
        for (index, item) in (clipboard?.items ?? []).enumerated() {
            previews[index] = item.image?.preview(maxPixels: 1200)
        }
        return previews
    }
}

extension DeviceClipboard.Item {
    /// The item for this Mac's clipboard, or nil when nothing of it could be read.
    var pasteboardItem: NSPasteboardItem? {
        let item = NSPasteboardItem()
        if let image, let data = image.data {
            item.setData(data, forType: NSPasteboard.PasteboardType(image.type))
            // Many Mac apps paste only PNG and TIFF.
            if ![UTType.png, .tiff].map(\.identifier).contains(image.type), let tiff = NSImage(data: data)?.tiffRepresentation {
                item.setData(tiff, forType: .tiff)
            }
        }
        if !text.isEmpty { item.setString(text, forType: .string) }
        return item.types.isEmpty ? nil : item
    }
}

/// What the device clipboard holds. It is read when the panel opens and on request rather than
/// continuously: the clipboard can hold private data, and the panel forgets it when it closes.
public struct DeviceClipboardPanel: View {
    /// More text than this makes the panel slow to lay out; copying still takes all of it.
    private static let shownCharacters = 20_000
    private let device: DeviceSummary?
    @ObservedObject private var screen: ScreenModel
    @StateObject private var model = DeviceClipboardModel()
    @State private var refreshGeneration = 0

    public init(device: DeviceSummary?, screen: ScreenModel) {
        self.device = device
        self.screen = screen
    }

    private var isConnected: Bool {
        guard let device else { return false }
        return device.isReady && screen.isShowingDevice(device.id) && screen.stream != nil
    }

    private var readKey: String { "\(device?.id ?? "")|\(isConnected)|\(refreshGeneration)" }
    private var items: [DeviceClipboard.Item] { model.clipboard?.items ?? [] }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Clipboard")).font(.headline)
                    Text(isConnected ? L("Reading leaves the device clipboard unchanged") : L("Waiting for the device"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { refreshGeneration += 1 } label: { Label(L("Refresh Now"), systemImage: "arrow.clockwise") }
                    .help(L("Refresh Now"))
                    .disabled(!isConnected || model.isReading)
                copyButton(items, title: items.count > 1 ? L("Copy All to This Mac") : L("Copy to This Mac"))
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let updatedAt = model.updatedAt {
                Divider()
                HStack {
                    Text(model.error == nil ? L("Updated") : L("Last updated"))
                    Text(updatedAt, format: .dateTime.hour().minute().second())
                    Spacer()
                    if items.count > 1 {
                        Text(L("Items: \(items.count)"))
                    } else if let count = items.first?.text.count, count > 0 {
                        Text(L("Characters: \(count)"))
                    }
                }
                .font(.caption).foregroundStyle(.secondary).padding(12)
            }
        }
        .task(id: readKey) {
            guard let device, isConnected else { return model.clear() }
            await model.read(deviceID: device.id) { try await screen.clipboard(for: device.id) }
        }
        .onDisappear { model.clear() }
    }

    @ViewBuilder
    private var content: some View {
        if device == nil {
            ContentUnavailableView(L("No Device Selected"), systemImage: "iphone")
        } else if !isConnected {
            ContentUnavailableView(L("Connect to See the Clipboard"), systemImage: "link",
                                   description: Text(L("It is read once you start viewing the device screen.")))
        } else if model.clipboard != nil {
            VStack(spacing: 0) {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                if items.isEmpty {
                    ContentUnavailableView(device?.isAndroid == true ? L("No Text on the Clipboard") : L("The Clipboard Is Empty"),
                                           systemImage: "clipboard",
                                           description: Text(device?.isAndroid == true ? L("Android shares only copied text. Copy some, then refresh.")
                                                                 : L("Copy something on the device, then refresh.")))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                if index > 0 { Divider() }
                                itemView(item, at: index)
                            }
                        }
                        .padding(12)
                    }
                }
            }
        } else if let error = model.error {
            ContentUnavailableView {
                Label(L("Cannot Read the Clipboard"), systemImage: "exclamationmark.triangle")
            } description: {
                Text(error).textSelection(.enabled)
            }
        } else {
            ProgressView(L("Reading the clipboard…"))
        }
    }

    private func itemView(_ item: DeviceClipboard.Item, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if items.count > 1 {
                HStack {
                    Text(L("Item \(index + 1)")).font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    copyButton([item], title: L("Copy to This Mac")).labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            if let image = item.image {
                if let preview = model.previews[index] {
                    Image(preview, scale: 1, label: Text(L("Image")))
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: CGFloat(preview.width), maxHeight: min(420, CGFloat(preview.height)))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    Label(image.data == nil ? L("The image is too large to read") : L("The image cannot be shown"), systemImage: "photo")
                        .foregroundStyle(.secondary)
                }
                Text(description(of: image)).font(.caption).foregroundStyle(.secondary)
            }
            if !item.text.isEmpty {
                Text(item.text.prefix(Self.shownCharacters))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                if item.text.count > Self.shownCharacters {
                    Text(L("Only the beginning is shown. Copying takes all of it."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if item.image == nil {
                Text(L("Cannot be shown: \(item.types.joined(separator: L(", ")))"))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func description(of image: DeviceClipboard.Image) -> String {
        let name = UTType(image.type)?.preferredFilenameExtension?.uppercased() ?? image.type
        let size = image.pixelSize.map { "\($0.width) × \($0.height)" }
        return [name, size, ByteCountFormatter.string(fromByteCount: Int64(image.bytes), countStyle: .file)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func copyButton(_ items: [DeviceClipboard.Item], title: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(items.compactMap(\.pasteboardItem))
        } label: {
            Label(title, systemImage: "doc.on.doc")
        }
        .help(title)
        .disabled(!items.contains { !$0.text.isEmpty || $0.image?.data != nil })
    }
}
