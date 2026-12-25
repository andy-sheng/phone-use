import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the device clipboard held when it was read, which changes nothing on the device, or what to
/// put on it.
public struct DeviceClipboard: Decodable, Equatable, Sendable {
    public struct Image: Codable, Equatable, Sendable {
        /// The uniform type identifier of `data`, such as `public.png`.
        public let type: String
        /// Nil when the device kept the image back without telling its size.
        public let bytes: Int?
        /// The image file, or nil when it is too large to be read.
        public let data: Data?

        public init(type: String, data: Data) {
            self.type = type
            self.bytes = data.count
            self.data = data
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        /// Empty when the item holds nothing that can be read as text.
        public let text: String
        /// The uniform type identifiers the item offers, the preferred one first.
        public let types: [String]
        public let image: Image?

        public init(text: String, types: [String] = [], image: Image? = nil) {
            self.text = text
            self.types = types
            self.image = image
        }
    }

    public let items: [Item]

    /// The first text of the copy, empty when no item has any.
    public var text: String { items.first { !$0.text.isEmpty }?.text ?? "" }

    public init(items: [Item]) { self.items = items }

    private enum CodingKeys: CodingKey { case items, text }

    /// The texts of all items on lines of their own, for a device that takes a single text.
    var joinedText: String { items.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n") }

    /// Android reports only text, which stands for an item of its own.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let items = try values.decodeIfPresent([Item].self, forKey: .items) {
            self.items = items
        } else {
            let text = try values.decode(String.self, forKey: .text)
            items = text.isEmpty ? [] : [Item(text: text)]
        }
    }
}

extension DeviceClipboard.Image {
    /// An image file to put on a device, or nil when it is none. A format that few apps on a phone
    /// paste, such as the TIFF that Mac apps copy, becomes PNG.
    public init?(file data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = (CGImageSourceGetType(source) as String?).flatMap(UTType.init), type.conforms(to: .image) else { return nil }
        let original = Self(type: type.identifier, data: data)
        guard let size = original.pixelSize else { return nil }
        if [.png, .jpeg, .gif, .heic].contains(type) {
            self = original
        } else {
            guard let image = original.preview(maxPixels: max(size.width, size.height)), let png = ImageEncoding.png(image) else { return nil }
            self.init(type: UTType.png.identifier, data: png)
        }
    }

    /// The image in at most `limit` bytes: unchanged when it fits, otherwise compressed and, when
    /// that is not enough, scaled down. Only an image that shows what is behind it stays PNG.
    func fitted(to limit: Int) -> Self? {
        guard let data else { return nil }
        if data.count <= limit { return self }
        guard let size = pixelSize else { return nil }
        var side = max(size.width, size.height)
        let isOpaque = preview(maxPixels: 512).map { !$0.hasTransparentPixels } ?? true
        while side >= 64, let image = preview(maxPixels: side) {
            for quality in isOpaque ? [0.9, 0.7, 0.5] : [1] {
                if let smaller = isOpaque ? ImageEncoding.jpeg(image, quality: quality) : ImageEncoding.png(image), smaller.count <= limit {
                    return Self(type: (isOpaque ? UTType.jpeg : .png).identifier, data: smaller)
                }
            }
            side = side * 3 / 4
        }
        return nil
    }

    /// The size as shown, with the photo's rotation applied.
    public var pixelSize: (width: Int, height: Int)? {
        guard let source, let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int,
              let height = values[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let turned = (values[kCGImagePropertyOrientation] as? Int).map { (5...8).contains($0) } ?? false
        return turned ? (height, width) : (width, height)
    }

    /// The upright image, no larger than `maxPixels` on its longer side.
    public func preview(maxPixels: Int) -> CGImage? {
        guard let source else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }

    private var source: CGImageSource? {
        data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
    }
}

private extension CGImage {
    /// Many screenshots have an alpha channel that they do not use.
    var hasTransparentPixels: Bool {
        guard ![.none, .noneSkipFirst, .noneSkipLast].contains(alphaInfo) else { return false }
        var alpha = [UInt8](repeating: 0, count: width * height)
        return alpha.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return true }
            context.draw(self, in: CGRect(x: 0, y: 0, width: width, height: height))
            return buffer.contains { $0 < 255 }
        }
    }
}
