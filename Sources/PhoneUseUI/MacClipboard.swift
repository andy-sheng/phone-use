import AppKit
import PhoneUseKit
import UniformTypeIdentifiers

/// What a paste or a drop on this Mac offers for a device: text and images. Formatting stays behind.
struct MacClipboard: Sendable {
    private enum Picture: Sendable {
        case data(Data)
        /// An image file from Finder.
        case file(URL)
    }

    /// The texts of all items, on lines of their own.
    let text: String
    private let pictures: [Picture]

    var hasImages: Bool { !pictures.isEmpty }
    var isEmpty: Bool { text.isEmpty && pictures.isEmpty }

    init(_ pasteboard: NSPasteboard) {
        var texts: [String] = [], pictures: [Picture] = []
        for item in pasteboard.pasteboardItems ?? [] {
            if let path = item.string(forType: .fileURL), let file = URL(string: path) {
                // Finder adds the name and the icon of a file, which are not what was copied.
                if UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true { pictures.append(.file(file)) }
                continue
            }
            if let text = item.string(forType: .string), !text.isEmpty { texts.append(text) }
            if let image = Self.image(of: item) { pictures.append(.data(image)) }
        }
        text = texts.joined(separator: "\n")
        self.pictures = pictures
    }

    init(files: [URL], imageData: [Data] = []) {
        text = ""
        pictures = files.map(Picture.file) + imageData.map(Picture.data)
    }

    private static func image(of item: NSPasteboardItem) -> Data? {
        let images = item.types.filter { UTType($0.rawValue)?.conforms(to: .image) == true }
        guard let first = images.first.flatMap(item.types.firstIndex) else { return nil }
        // A picture listed after the text shows that text, as spreadsheet cells do.
        if let text = item.types.firstIndex(of: .string), text < first { return nil }
        let compact = images.first { [UTType.png, .jpeg, .heic, .gif].map(\.identifier).contains($0.rawValue) } ?? images[0]
        return item.data(forType: compact)
    }

    /// Reads and converts the images, which takes long enough to stall the window. Files that are
    /// no images are left out.
    nonisolated func images() async -> [ClipboardDraft.Picture] {
        pictures.compactMap { picture in
            let data: Data? = switch picture {
            case .data(let data): data
            case .file(let file): try? Data(contentsOf: file)
            }
            return data.flatMap(DeviceClipboard.Image.init(file:)).map { .init(image: $0, preview: $0.preview(maxPixels: 240)) }
        }
    }
}

/// What to put on the device clipboard, shown in full before it is sent.
struct ClipboardDraft: Equatable {
    struct Picture: Identifiable, Equatable, Sendable {
        let id = UUID()
        let image: DeviceClipboard.Image
        let preview: CGImage?
    }

    var text = ""
    var pictures: [Picture] = []

    /// The text comes first, then every image as an item of its own.
    func contents(takesImages: Bool) -> DeviceClipboard {
        DeviceClipboard(items: (text.isEmpty ? [] : [.init(text: text)]) + (takesImages ? pictures : []).map { .init(text: "", image: $0.image) })
    }
}
