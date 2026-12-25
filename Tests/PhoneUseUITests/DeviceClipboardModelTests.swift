import AppKit
import CoreGraphics
import PhoneUseKit
import SwiftUI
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

    private func picture(_ type: NSBitmapImageRep.FileType) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(context.makeImage())).representation(using: type, properties: [:]))
    }

    private func item(_ contents: [(NSPasteboard.PasteboardType, Any)]) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for (type, value) in contents {
            if let text = value as? String { item.setString(text, forType: type) } else if let data = value as? Data { item.setData(data, forType: type) }
        }
        return item
    }

    /// Never this Mac's own clipboard.
    private func pasteboard(_ items: NSPasteboardItem...) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        return pasteboard
    }

    func testTheMacClipboardOffersItsTextsAndImages() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try picture(.png), tiff = try picture(.tiff)
        let photo = folder.appendingPathComponent("photo.png"), notes = folder.appendingPathComponent("notes.zip")
        try png.write(to: photo)
        let copied = MacClipboard(pasteboard(
            item([(.rtf, "{\\rtf1 x}"), (.string, "rich")]),
            item([(.tiff, tiff), (.png, png)]),
            item([(.string, "1\t2"), (.tiff, tiff)]),
            item([(.tiff, tiff), (.string, "caption")]),
            item([(.fileURL, photo.absoluteString), (.string, "photo.png"), (.tiff, tiff)]),
            item([(.fileURL, notes.absoluteString), (.string, "notes.zip")]),
            item([(.init("com.example.shape"), Data([1]))])))
        XCTAssertEqual(copied.text, "rich\n1\t2\ncaption", "the names of files are not what was copied")
        let images = await copied.images().map(\.image)
        XCTAssertEqual(images.map(\.type), ["public.png", "public.png", "public.png"], "cells are text, not their picture")
        XCTAssertEqual(images[0].data, png, "the compact format is taken as it is")
        XCTAssertEqual(images[2].data, png)
        XCTAssertTrue(MacClipboard(pasteboard(item([(.fileURL, notes.absoluteString), (.string, "notes.zip")]))).isEmpty)
    }

    func testPastingFillsTheDraftAndSendsNothing() async throws {
        let model = DeviceClipboardModel(), png = try picture(.png)
        await model.paste(takesImages: true, from: pasteboard(item([(.string, "one")]), item([(.png, png)])))
        await model.paste(takesImages: true, from: pasteboard(item([(.string, "two")])))
        XCTAssertEqual(model.draft.text, "one\ntwo")
        XCTAssertEqual(model.draft.pictures.map(\.image.data), [png])
        XCTAssertNotNil(model.draft.pictures.first?.preview)
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.draft.contents(takesImages: true).items.map(\.text), ["one\ntwo", ""])
        XCTAssertEqual(model.draft.contents(takesImages: false), DeviceClipboard(items: [.init(text: "one\ntwo")]))

        await model.paste(takesImages: true, from: pasteboard())
        XCTAssertEqual(model.notice?.isError, true, "an empty clipboard is pointed out")
        await model.paste(takesImages: false, from: pasteboard(item([(.png, png)])))
        XCTAssertEqual(model.notice?.isError, true, "Android takes no image")
        XCTAssertEqual(model.draft.pictures.count, 1)
        await model.add(MacClipboard(files: [URL(fileURLWithPath: "/missing.png")]), takesImages: true)
        XCTAssertEqual(model.notice?.isError, true)
    }

    func testTheEditorTakesPlainTextAtTheCaretAndPassesImagesOn() throws {
        let editor = ClipboardTextEditor.TextView.make()
        var received: [MacClipboard] = []
        editor.receiveImages = { received.append($0) }
        editor.string = "ab"
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        XCTAssertTrue(editor.readSelection(from: pasteboard(item([(.rtf, "{\\rtf1 x}"), (.string, "\"x\" -- ")]))))
        XCTAssertEqual(editor.string, "a\"x\" -- b", "quotes and dashes stay as they are")
        XCTAssertTrue(received.isEmpty)
        XCTAssertTrue(editor.readSelection(from: pasteboard(item([(.png, try picture(.png))]))))
        XCTAssertEqual(editor.string, "a\"x\" -- b")
        XCTAssertEqual(received.count, 1)
        XCTAssertGreaterThan(editor.height(width: 20), editor.height(width: 400))
    }

    func testLongTextIsNotCutOffBesideAScrollBar() throws {
        let editor = ClipboardTextEditor(text: .constant(String(repeating: "一二三四五六七八九十", count: 60)), placeholder: "") { _ in }
        let host = NSHostingView(rootView: editor.frame(width: 300))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        func scrollView(in view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView).first }
        let scroll = try XCTUnwrap(scrollView(in: host))
        XCTAssertEqual(scroll.frame.height, 160, "it scrolls from here on")
        for style in [NSScroller.Style.legacy, .overlay] {
            scroll.scrollerStyle = style
            scroll.tile()
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
            let text = try XCTUnwrap(scroll.documentView as? NSTextView)
            XCTAssertEqual(text.frame.width, scroll.contentSize.width)
            XCTAssertEqual(text.textContainer?.size.width, scroll.contentSize.width)
        }
    }

    func testTheDraftStaysUntilItHasArrived() async throws {
        let png = try picture(.png), model = DeviceClipboardModel()
        let image = ClipboardDraft.Picture(image: try XCTUnwrap(.init(file: png)), preview: nil)
        var written: [DeviceClipboard] = []
        func send(takesImages: Bool = true, reply: @escaping (DeviceClipboard) throws -> DeviceClipboard? = { $0 }) async -> Bool {
            await model.send(takesImages: takesImages) { written.append($0); return try reply($0) }
        }
        var arrived = await send()
        XCTAssertFalse(arrived)
        XCTAssertTrue(written.isEmpty, "nothing replaces the device clipboard with nothing")

        for reply in [{ _ in nil }, { _ in throw Failure() }] as [(DeviceClipboard) throws -> DeviceClipboard?] {
            model.draft = ClipboardDraft(text: "text", pictures: [image])
            arrived = await send(reply: reply)
            XCTAssertFalse(arrived)
            XCTAssertEqual(model.notice?.isError, true)
            XCTAssertFalse(model.isSending)
            XCTAssertEqual(model.draft, ClipboardDraft(text: "text", pictures: [image]))
        }
        arrived = await send()
        XCTAssertTrue(arrived)
        XCTAssertNil(model.notice)
        XCTAssertEqual(written.last, DeviceClipboard(items: [.init(text: "text"), .init(text: "", image: image.image)]))
        XCTAssertEqual(model.draft, ClipboardDraft())

        model.draft = ClipboardDraft(text: "text", pictures: [image])
        arrived = await send(takesImages: false)
        XCTAssertTrue(arrived)
        XCTAssertEqual(written.last, DeviceClipboard(items: [.init(text: "text")]))
        XCTAssertEqual(model.draft, ClipboardDraft(pictures: [image]), "what Android did not take is still there")

        arrived = await send { _ in DeviceClipboard(items: [.init(text: "", image: .init(type: "public.jpeg", data: Data([1])))]) }
        XCTAssertTrue(arrived)
        XCTAssertEqual(model.notice?.isError, false, "compressed images are pointed out")

        model.draft.text = "text"
        arrived = await send { model.clear(); return $0 }
        XCTAssertFalse(arrived, "another device was selected meanwhile")
        XCTAssertNil(model.notice)
        XCTAssertEqual(model.draft.text, "text")
    }

    func testAnEndedConnectionShowsNoText() async {
        let model = DeviceClipboardModel()
        await model.read(deviceID: "one") { DeviceClipboard(items: [.init(text: "copied")]) }
        await model.read(deviceID: "one") { nil }
        XCTAssertNil(model.clipboard)
        XCTAssertNotNil(model.error)
    }

    func testWebURLRecognizesOnlySingleHTTPOrHTTPSLinks() {
        XCTAssertEqual(DeviceClipboard.Item(text: "https://example.com/a?b=1").webURL?.absoluteString, "https://example.com/a?b=1")
        XCTAssertEqual(DeviceClipboard.Item(text: "  http://example.com  \n").webURL?.absoluteString, "http://example.com")
        XCTAssertNil(DeviceClipboard.Item(text: "see https://example.com").webURL)
        XCTAssertNil(DeviceClipboard.Item(text: "file:///tmp/a.txt").webURL)
        XCTAssertNil(DeviceClipboard.Item(text: "javascript:alert(1)").webURL)
        XCTAssertNil(DeviceClipboard.Item(text: "https://").webURL)
        XCTAssertNil(DeviceClipboard.Item(text: "").webURL)
    }

    func testDraftResetNoticeDismissalAndDroppedImageData() async throws {
        let png = try picture(.png)
        let dropped = MacClipboard(files: [], imageData: [png])
        XCTAssertTrue(dropped.hasImages)
        let model = DeviceClipboardModel()
        await model.add(dropped, takesImages: true)
        XCTAssertEqual(model.draft.pictures.count, 1)
        XCTAssertEqual(model.draft.pictures.first?.image.summary.contains("PNG"), true)
        XCTAssertEqual(model.draft.pictures.first?.image.summary.contains("8 × 4"), true)

        model.draft.text = "draft"
        model.showError("write failed")
        XCTAssertEqual(model.notice, .init(text: "write failed", isError: true))
        model.dismissNotice()
        XCTAssertNil(model.notice)

        model.showError("another notice")
        model.clearDraft()
        XCTAssertEqual(model.draft, ClipboardDraft())
        XCTAssertNil(model.notice)
    }
}
