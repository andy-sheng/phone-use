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
    /// What to send next. It stays when the connection or the device changes, until it has arrived.
    @Published var draft = ClipboardDraft()
    /// How adding to the draft or sending it went, when there is more to say than what the panel then shows.
    @Published private(set) var notice: Notice?
    /// Set while the draft is on its way.
    @Published private var sending: UUID?
    var isSending: Bool { sending != nil }
    private var deviceID: String?
    private var generation = UUID()

    struct Notice: Equatable {
        let text: String
        let isError: Bool
    }

    func clear() {
        generation = UUID()
        deviceID = nil
        clipboard = nil
        previews = [:]
        error = nil
        updatedAt = nil
        isReading = false
        notice = nil
        sending = nil
    }

    func dismissNotice() {
        notice = nil
    }

    func clearDraft() {
        draft = ClipboardDraft()
        notice = nil
    }

    func showError(_ message: String) {
        notice = Notice(text: message, isError: true)
    }

    /// Adds what this Mac's clipboard holds, so that it can be checked before it is sent.
    func paste(takesImages: Bool, from pasteboard: NSPasteboard = .general) async {
        let copied = MacClipboard(pasteboard)
        guard !copied.isEmpty else {
            notice = Notice(text: L("The clipboard of this Mac holds no text or image."), isError: true)
            return
        }
        if !copied.text.isEmpty {
            draft.text += (draft.text.isEmpty || draft.text.hasSuffix("\n") ? "" : "\n") + copied.text
        }
        await add(copied, takesImages: takesImages)
    }

    /// Adds the images; the text went in where the caret was.
    func add(_ copied: MacClipboard, takesImages: Bool) async {
        notice = nil
        guard copied.hasImages else { return }
        guard takesImages else {
            notice = Notice(text: L("Android takes only text."), isError: true)
            return
        }
        let pictures = await copied.images()
        draft.pictures += pictures
        if pictures.isEmpty { notice = Notice(text: L("The image cannot be read."), isError: true) }
    }

    /// Puts the draft on the device and returns whether the panel should read it back.
    func send(takesImages: Bool, to write: @MainActor (DeviceClipboard) async throws -> DeviceClipboard?) async -> Bool {
        let sent = draft, contents = draft.contents(takesImages: takesImages)
        guard !isSending, !contents.items.isEmpty else { return false }
        let token = UUID()
        sending = token
        notice = nil
        let result: Notice?
        do {
            if let held = try await write(contents) {
                result = held.items.map(\.image) == contents.items.map(\.image) ? nil
                    : Notice(text: L("Images over 1 MB were compressed, as the device drops larger ones."), isError: false)
            } else {
                result = Notice(text: L("The device connection has ended. Reconnect."), isError: true)
            }
        } catch {
            result = Notice(text: String(describing: error), isError: true)
        }
        // The panel closed or shows another device by now.
        guard sending == token else { return false }
        sending = nil
        notice = result
        guard result?.isError != true else { return false }
        if draft == sent {
            draft.text = ""
            if takesImages { draft.pictures = [] }
        }
        return true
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

extension DeviceClipboard.Image {
    /// Format, pixel dimensions and byte size, e.g. "JPEG · 3000 × 1582 · 812 KB".
    var summary: String {
        let name = UTType(type)?.preferredFilenameExtension?.uppercased() ?? type
        let size = pixelSize.map { "\($0.width) × \($0.height)" }
        return [name, size, bytes.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }]
            .compactMap { $0 }.joined(separator: " · ")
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

    /// The item's text as an HTTP(S) URL when the entire item is a single web link.
    var webURL: URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    var isCopyable: Bool { !text.isEmpty || image?.data != nil }
}

/// What the device clipboard holds. It is read when the panel opens and on request rather than
/// continuously: the clipboard can hold private data, and the panel forgets it when it closes.
public struct DeviceClipboardPanel: View {
    /// More text than this makes the panel slow to lay out; copying still takes all of it.
    static let shownCharacters = 20_000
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

    public var body: some View {
        DeviceClipboardPanelBody(
            model: model,
            hasDevice: device != nil,
            isConnected: isConnected,
            isAndroid: device?.isAndroid == true,
            onRefresh: { refreshGeneration += 1 },
            onSend: {
                if let device { send(to: device) }
            }
        )
        .task(id: readKey) {
            guard let device, isConnected else { return model.clear() }
            await model.read(deviceID: device.id) { try await screen.clipboard(for: device.id) }
        }
        .onDisappear { model.clear() }
    }

    private func send(to device: DeviceSummary) {
        Task {
            if await model.send(takesImages: !device.isAndroid, to: { try await screen.setClipboard($0, for: device.id) }) {
                refreshGeneration += 1
            }
        }
    }
}

/// The presentation of `DeviceClipboardPanel`, separated from `ScreenModel` so every state can be
/// rendered directly in previews and layout checks.
struct DeviceClipboardPanelBody: View {
    @ObservedObject var model: DeviceClipboardModel
    let hasDevice: Bool
    let isConnected: Bool
    let isAndroid: Bool
    let onRefresh: () -> Void
    let onSend: () -> Void

    private var items: [DeviceClipboard.Item] { model.clipboard?.items ?? [] }
    private var hasCopyableItems: Bool { items.contains(where: \.isCopyable) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if isConnected {
                Divider()
                ClipboardComposer(model: model, takesImages: !isAndroid, send: onSend)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(L("Clipboard")).font(.headline)
                subtitle
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            ClipboardIconButton(
                title: L("Refresh Now — reading leaves the device clipboard unchanged"),
                systemImage: "arrow.clockwise",
                isBusy: model.isReading && model.clipboard != nil,
                action: onRefresh
            )
            .disabled(!isConnected || model.isReading)
            if items.count > 1 && hasCopyableItems {
                CopyFeedbackButton(title: L("Copy All"), help: L("Copy All to This Mac"), showsLabel: true) {
                    copyToMac(items)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var subtitle: some View {
        if !isConnected {
            Text(L("Waiting for the device"))
        } else if let updatedAt = model.updatedAt {
            HStack(spacing: 4) {
                Text(model.error == nil ? L("Updated") : L("Last updated"))
                Text(updatedAt, format: .dateTime.hour().minute().second())
                if items.count > 1 {
                    Text("·")
                    Text(L("\(items.count) items"))
                }
            }
        } else {
            Text(L("Reading leaves the device clipboard unchanged"))
        }
    }

    @ViewBuilder
    private var content: some View {
        if !hasDevice {
            ContentUnavailableView(L("No Device Selected"), systemImage: "iphone")
        } else if !isConnected {
            ContentUnavailableView(L("Connect to See the Clipboard"), systemImage: "link",
                                   description: Text(L("It is read once you start viewing the device screen.")))
        } else if model.clipboard != nil {
            VStack(spacing: 0) {
                if let error = model.error {
                    ClipboardNoticeBanner(text: error, isError: true)
                        .padding(.horizontal, 12)
                        .padding(.top, 10)
                }
                if items.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                                ClipboardItemCard(
                                    item: item,
                                    index: index,
                                    totalCount: items.count,
                                    preview: model.previews[index],
                                    onCopy: { copyToMac([item]) },
                                    onSaveImage: { image in saveImage(image, index: items.count > 1 ? index + 1 : 0) }
                                )
                            }
                        }
                        .padding(12)
                    }
                }
            }
        } else if let error = model.error {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.orange)
                Text(L("Cannot Read the Clipboard"))
                    .font(.headline)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 280)
                ClipboardActionPill(title: L("Retry"), systemImage: "arrow.clockwise", action: onRefresh)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView(L("Reading the clipboard…"))
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "clipboard")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text(isAndroid ? L("No Text on the Clipboard") : L("The Clipboard Is Empty"))
                .font(.callout.weight(.semibold))
            Text(isAndroid
                 ? L("Android shares only copied text. Copy some, then refresh.")
                 : L("Copy something on the device, then refresh."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 250)
            Text(L("Reading leaves the device clipboard unchanged"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func copyToMac(_ items: [DeviceClipboard.Item]) {
        let objects = items.compactMap(\.pasteboardItem)
        guard !objects.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(objects)
    }

    private func saveImage(_ image: DeviceClipboard.Image, index: Int) {
        guard let data = image.data else { return }
        let utType = UTType(image.type) ?? .png
        let ext = utType.preferredFilenameExtension ?? "png"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [utType]
        panel.nameFieldStringValue = index > 0 ? "clipboard-\(index).\(ext)" : "clipboard.\(ext)"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                model.showError(String(describing: error))
            }
        }
    }
}

// MARK: Item Card

private struct ClipboardItemCard: View {
    let item: DeviceClipboard.Item
    let index: Int
    let totalCount: Int
    let preview: CGImage?
    let onCopy: () -> Void
    let onSaveImage: (DeviceClipboard.Image) -> Void

    @State private var showsImagePopover = false

    private var webURL: URL? { item.webURL }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader
            if let image = item.image {
                ClipboardImagePreview(
                    image: image,
                    preview: preview,
                    showsPopover: $showsImagePopover,
                    onCopy: onCopy,
                    onSave: { onSaveImage(image) }
                )
            }
            if !item.text.isEmpty {
                textBody
            } else if item.image == nil {
                unsupportedBody
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private var cardHeader: some View {
        HStack(spacing: 6) {
            if totalCount > 1 {
                Text("\(index + 1)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background(.primary.opacity(0.07), in: Capsule())
            }
            kindSummary
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                if let url = webURL {
                    ClipboardIconButton(title: L("Open Link"), systemImage: "arrow.up.right.square") {
                        NSWorkspace.shared.open(url)
                    }
                }
                if let image = item.image, image.data != nil {
                    ClipboardIconButton(title: L("Save Image…"), systemImage: "square.and.arrow.down") {
                        onSaveImage(image)
                    }
                }
                if item.isCopyable {
                    CopyFeedbackButton(
                        title: L("Copy"),
                        help: L("Copy to This Mac"),
                        showsLabel: totalCount == 1,
                        action: onCopy
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var kindSummary: some View {
        if let image = item.image {
            Label {
                Text(image.summary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: preview != nil ? "photo" : "photo.badge.exclamationmark")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        } else if webURL != nil {
            Label(L("Link"), systemImage: "link")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        } else if !item.text.isEmpty {
            HStack(spacing: 4) {
                Label(L("Text"), systemImage: "text.alignleft")
                    .font(.caption.weight(.medium))
                Text("·")
                Text(L("\(item.text.count) characters"))
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else {
            Label(L("Unsupported Format"), systemImage: "doc.questionmark")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private var textBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.text.prefix(DeviceClipboardPanel.shownCharacters))
                .font(.body)
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            if item.text.count > DeviceClipboardPanel.shownCharacters {
                Label(L("Only the beginning is shown. Copying takes all of it."), systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var unsupportedBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(item.types.enumerated()), id: \.offset) { _, type in
                Text(type)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
    }
}

// MARK: Image Preview

private struct ClipboardImagePreview: View {
    let image: DeviceClipboard.Image
    let preview: CGImage?
    @Binding var showsPopover: Bool
    let onCopy: () -> Void
    let onSave: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var isHovered = false

    private static let cardMaxHeight: CGFloat = 240

    private func mayHaveAlpha(_ cgImage: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
    }

    var body: some View {
        if let preview {
            let scale = max(displayScale, 1)
            let naturalWidth = CGFloat(preview.width) / scale
            let naturalHeight = CGFloat(preview.height) / scale
            let hasAlpha = mayHaveAlpha(preview)
            let isEdgeToEdgePhoto = !hasAlpha && naturalWidth >= 260 && naturalWidth >= naturalHeight

            Button { showsPopover = true } label: {
                Group {
                    if isEdgeToEdgePhoto {
                        Image(preview, scale: scale, label: Text(L("Image")))
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: min(Self.cardMaxHeight, naturalHeight))
                    } else {
                        ZStack {
                            if hasAlpha {
                                CheckerboardBackground(squareSize: 7)
                            } else {
                                Color.primary.opacity(0.04)
                            }
                            Image(preview, scale: scale, label: Text(L("Image")))
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: naturalWidth, maxHeight: min(Self.cardMaxHeight - 16, naturalHeight))
                                .clipShape(RoundedRectangle(cornerRadius: hasAlpha ? 0 : 6, style: .continuous))
                                .shadow(color: hasAlpha ? .clear : .black.opacity(0.14), radius: 4, y: 1)
                                .padding(8)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: min(max(naturalHeight + 16, 68), Self.cardMaxHeight),
                               maxHeight: Self.cardMaxHeight)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.primary.opacity(isHovered ? 0.18 : 0.08), lineWidth: 0.75)
                )
                .overlay(alignment: .bottomTrailing) {
                    if isHovered {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(5)
                            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(6)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.14), value: isHovered)
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help(L("Preview Image"))
            .popover(isPresented: $showsPopover, arrowEdge: .leading) {
                popoverContent(preview: preview, scale: scale, hasAlpha: hasAlpha)
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "photo.badge.exclamationmark")
                    .foregroundStyle(.secondary)
                Text(image.data == nil ? L("The image is too large to read") : L("The image cannot be shown"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func popoverContent(preview: CGImage, scale: CGFloat, hasAlpha: Bool) -> some View {
        let naturalWidth = CGFloat(preview.width) / scale
        let naturalHeight = CGFloat(preview.height) / scale
        return VStack(spacing: 12) {
            ZStack {
                if hasAlpha { CheckerboardBackground(squareSize: 8) }
                Image(preview, scale: scale, label: Text(L("Image")))
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: min(480, max(naturalWidth, 160)), maxHeight: min(480, max(naturalHeight, 120)))
                    .padding(hasAlpha ? 12 : 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
            )
            HStack(spacing: 8) {
                Text(image.summary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 12)
                if image.data != nil {
                    Button(L("Save"), systemImage: "square.and.arrow.down", action: onSave)
                        .controlSize(.small)
                    CopyFeedbackButton(title: L("Copy"), help: L("Copy to This Mac"), showsLabel: true, action: onCopy)
                }
            }
        }
        .padding(14)
    }
}

// MARK: Shared Controls

/// Subtle low-contrast checkerboard so transparent light and dark assets remain legible.
struct CheckerboardBackground: View {
    var squareSize: CGFloat = 7

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(0.025)))
            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            var squares = Path()
            for row in 0..<rows {
                for col in 0..<cols where (row + col).isMultiple(of: 2) {
                    squares.addRect(CGRect(
                        x: CGFloat(col) * squareSize,
                        y: CGFloat(row) * squareSize,
                        width: squareSize,
                        height: squareSize
                    ))
                }
            }
            context.fill(squares, with: .color(.primary.opacity(0.055)))
        }
    }
}

/// Compact borderless icon button with a subtle hover pill, for panel and card headers.
struct ClipboardIconButton: View {
    let title: String
    let systemImage: String
    var isBusy = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isBusy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .foregroundStyle(isHovered && isEnabled ? .primary : .secondary)
            .frame(width: 24, height: 24)
            .background(
                isHovered && isEnabled ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Copy button that briefly confirms with a green checkmark.
struct CopyFeedbackButton: View {
    let title: String
    let help: String
    var showsLabel = false
    let action: () -> Void

    @State private var copied = false
    @State private var isHovered = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            action()
            resetTask?.cancel()
            withAnimation(.easeInOut(duration: 0.15)) { copied = true }
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.2)) { copied = false }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: showsLabel ? 11 : 12, weight: copied ? .semibold : .medium))
                    .contentTransition(.symbolEffect(.replace))
                if showsLabel {
                    Text(copied ? L("Copied") : title)
                        .font(.caption.weight(.medium))
                }
            }
            .foregroundStyle(copied ? Color.green : (isHovered ? Color.primary : Color.secondary))
            .padding(.horizontal, showsLabel ? 8 : 0)
            .frame(minWidth: 24, minHeight: 24)
            .background(pillBackground, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDisappear { resetTask?.cancel() }
        .help(help)
        .accessibilityLabel(copied ? L("Copied") : help)
    }

    private var pillBackground: some ShapeStyle {
        if copied { return AnyShapeStyle(Color.green.opacity(0.12)) }
        if showsLabel { return AnyShapeStyle(.primary.opacity(isHovered ? 0.10 : 0.05)) }
        return isHovered ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(.clear)
    }
}

/// Inline status or warning banner with optional dismiss action.
struct ClipboardNoticeBanner: View {
    let text: String
    let isError: Bool
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.caption)
                .foregroundStyle(isError ? Color.orange : Color.accentColor)
            Text(text)
                .font(.caption)
                .foregroundStyle(isError ? .primary : .secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L("Dismiss"))
                .accessibilityLabel(L("Dismiss"))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            (isError ? Color.orange.opacity(0.12) : Color.accentColor.opacity(0.10)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isError ? Color.orange.opacity(0.25) : Color.accentColor.opacity(0.2), lineWidth: 0.5)
        )
    }
}

/// Subtle capsule button with icon and text, matching the panel's compact controls.
struct ClipboardActionPill: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(isHovered ? .primary : .secondary)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(.primary.opacity(isHovered ? 0.12 : 0.07), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
