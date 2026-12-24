import CoreGraphics
import Foundation
import ImageIO

/// What the device clipboard held when it was read. Reading it changes nothing on the device.
public struct DeviceClipboard: Decodable, Equatable, Sendable {
    public struct Image: Decodable, Equatable, Sendable {
        /// The uniform type identifier of `data`, such as `public.png`.
        public let type: String
        public let bytes: Int
        /// The image file, or nil when it is too large to be sent with the others.
        public let data: Data?

        public init(type: String, data: Data) {
            self.type = type
            self.bytes = data.count
            self.data = data
        }
    }

    public struct Item: Decodable, Equatable, Sendable {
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
