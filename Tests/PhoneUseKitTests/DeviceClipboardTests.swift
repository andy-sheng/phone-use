import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PhoneUseKit

final class DeviceClipboardTests: XCTestCase {
    /// Noise does not compress, so its size follows its pixels.
    private func noise(_ width: Int, _ height: Int, alpha: CGImageAlphaInfo, clearCorner: Bool = false) throws -> CGImage {
        var generator = SystemRandomNumberGenerator()
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for index in pixels.indices where index % 4 != 3 { pixels[index] = UInt8.random(in: 0...255, using: &generator) }
        if clearCorner {
            for row in 0..<height / 4 { for byte in 0..<width { pixels[row * width * 4 + byte] = 0 } }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func file(_ image: CGImage, _ type: UTType) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testCommonFormatsStayAsTheyAreAndOthersBecomePNG() throws {
        let image = try noise(40, 30, alpha: .premultipliedLast)
        for type in [UTType.png, .jpeg, .gif] {
            let data = try file(image, type)
            XCTAssertEqual(DeviceClipboard.Image(file: data), .init(type: type.identifier, data: data))
        }
        let converted = try XCTUnwrap(DeviceClipboard.Image(file: file(image, .tiff)))
        XCTAssertEqual(converted.type, "public.png")
        XCTAssertEqual(converted.pixelSize?.width, 40)
        XCTAssertNil(DeviceClipboard.Image(file: Data("%PDF-1.4 text".utf8)))
        XCTAssertNil(DeviceClipboard.Image(file: Data()))
    }

    func testLargeImagesAreCompressedToTheLimitAndOnlyTransparentOnesStayPNG() throws {
        let limit = IOSDeviceConnection.pasteboardLimit
        let opaque = DeviceClipboard.Image(type: "public.png", data: try file(noise(1000, 700, alpha: .premultipliedLast), .png))
        XCTAssertGreaterThan(opaque.data!.count, limit)
        let jpeg = try XCTUnwrap(opaque.fitted(to: limit))
        XCTAssertEqual(jpeg.type, "public.jpeg", "an unused alpha channel is no reason to scale a screenshot down")
        XCTAssertLessThanOrEqual(jpeg.data!.count, limit)
        XCTAssertEqual(jpeg.pixelSize?.width, 1000)

        let clear = DeviceClipboard.Image(type: "public.png", data: try file(noise(1000, 700, alpha: .premultipliedLast, clearCorner: true), .png))
        let png = try XCTUnwrap(clear.fitted(to: limit))
        XCTAssertEqual(png.type, "public.png")
        XCTAssertLessThanOrEqual(png.data!.count, limit)
        XCTAssertLessThan(try XCTUnwrap(png.pixelSize?.width), 1000)

        let small = DeviceClipboard.Image(type: "public.png", data: Data("as it is".utf8))
        XCTAssertEqual(small.fitted(to: limit), small)
        XCTAssertNil(DeviceClipboard.Image(type: "public.png", data: Data(count: limit + 1)).fitted(to: limit))
    }

    func testItemsReachTheDaemonAsAPrivatePropertyListThatIsRemovedAfterwards() async throws {
        let items = [DeviceClipboard.Item(text: "说明", image: .init(type: "public.png", data: Data([1, 2])))]
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var staged = ""
        try await DaemonClient.withPrivateFile(encoder.encode(items)) { path in
            staged = path
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
            let list = try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: path)), format: nil) as? [[String: Any]]
            XCTAssertEqual(list?.first?["text"] as? String, "说明")
            XCTAssertEqual((list?.first?["image"] as? [String: Any])?["data"] as? Data, Data([1, 2]), "raw bytes, as the daemon reads them")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged))
    }

    func testTheSimulatorGetsTheImageAheadOfItsText() {
        let copy = SimulatorDeviceConnection.pasteboardItem(.init(text: "caption", image: .init(type: "public.jpeg", data: Data([1]))))
        XCTAssertEqual(copy.types.map(\.rawValue), ["public.jpeg", "public.utf8-plain-text"])
        XCTAssertEqual(copy.data(forType: .init("public.jpeg")), Data([1]))
    }
}
