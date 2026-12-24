import CoreGraphics
import PhoneUseKit
import XCTest
@testable import PhoneUseUI

@MainActor
final class DeviceClipboardModelTests: XCTestCase {
    private struct Failure: Error {}

    func testAFailedRefreshKeepsTheLastTextAndClosingForgetsIt() async {
        let model = DeviceClipboardModel()
        await model.read(deviceID: "one") { DeviceClipboard(items: [.init(text: "copied")]) }
        XCTAssertEqual(model.clipboard?.text, "copied")
        XCTAssertNotNil(model.updatedAt)
        await model.read(deviceID: "one") { throw Failure() }
        XCTAssertEqual(model.clipboard?.text, "copied")
        XCTAssertNotNil(model.error)
        XCTAssertFalse(model.isReading)
        model.clear()
        XCTAssertNil(model.clipboard)
        XCTAssertNil(model.error)
    }

    func testALateReplyOfThePreviousDeviceIsDropped() async throws {
        let model = DeviceClipboardModel()
        var reply: CheckedContinuation<DeviceClipboard?, Never>?
        let old = Task { await model.read(deviceID: "old") { await withCheckedContinuation { reply = $0 } } }
        while reply == nil { await Task.yield() }
        await model.read(deviceID: "new") { throw Failure() }
        reply?.resume(returning: DeviceClipboard(items: [.init(text: "secret of the old device")]))
        await old.value
        XCTAssertNil(model.clipboard)
        XCTAssertNotNil(model.error)
    }

    func testImagesArePreviewedByItemAndCopiedWithTheTextInOrder() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2400, height: 1200, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = try XCTUnwrap(ImageEncoding.jpeg(XCTUnwrap(context.makeImage())))
        let clipboard = DeviceClipboard(items: [.init(text: "one"), .init(text: "", types: ["public.jpeg"], image: .init(type: "public.jpeg", data: jpeg)),
                                                .init(text: "", types: ["public.png"], image: .init(type: "public.png", data: Data("broken".utf8))),
                                                .init(text: "", types: ["com.example.shape"])])
        let model = DeviceClipboardModel()
        await model.read(deviceID: "one") { clipboard }
        XCTAssertEqual(model.previews.keys.sorted(), [1])
        XCTAssertEqual(model.previews[1]?.width, 1200)
        XCTAssertEqual(model.previews[1]?.height, 600)
        let copies = clipboard.items.map(\.pasteboardItem)
        XCTAssertEqual(copies[0]?.string(forType: .string), "one")
        XCTAssertEqual(copies[1]?.data(forType: .init("public.jpeg")), jpeg)
        XCTAssertNotNil(copies[1]?.data(forType: .tiff), "apps that take no JPEG paste the TIFF")
        XCTAssertNil(copies[3])
        model.clear()
        XCTAssertTrue(model.previews.isEmpty)
    }

    func testAnEndedConnectionShowsNoText() async {
        let model = DeviceClipboardModel()
        await model.read(deviceID: "one") { DeviceClipboard(items: [.init(text: "copied")]) }
        await model.read(deviceID: "one") { nil }
        XCTAssertNil(model.clipboard)
        XCTAssertNotNil(model.error)
    }
}
