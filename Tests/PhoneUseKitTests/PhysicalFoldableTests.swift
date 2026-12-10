import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseKit

final class PhysicalFoldableTests: XCTestCase {
    private func decodeDevice(productType: String, platform: String = "ios", connection: String = "usb") throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: Data("""
            {"udid":"test-udid","platform":"\(platform)","connection":"\(connection)",
             "name":"iPhone","productType":"\(productType)","state":"ready","session":"closed"}
            """.utf8))
    }

    func testRecentIPhoneMarketingNamesAndFoldableDetection() throws {
        let duo = try decodeDevice(productType: "iPhone19,4")
        XCTAssertEqual(duo.modelName, "iPhone Duo")
        XCTAssertTrue(duo.isFoldablePhone)

        XCTAssertEqual(try decodeDevice(productType: "iPhone18,5").modelName, "iPhone 17e")
        XCTAssertEqual(try decodeDevice(productType: "iPhone19,2").modelName, "iPhone 18 Pro")
        let proMax = try decodeDevice(productType: "iPhone19,3")
        XCTAssertEqual(proMax.modelName, "iPhone 18 Pro Max")
        XCTAssertFalse(proMax.isFoldablePhone)

        let androidDuo = try decodeDevice(productType: "Surface Duo", platform: "android")
        XCTAssertFalse(androidDuo.isFoldablePhone)
    }

    private func duoDisplayReply(coverActive: Bool, innerActive: Bool) -> PhoneUseKit.XPCDictionary {
        let cover: XPCValue = [
            "external": false, "primary": true, "displayId": .int64(1), "uniqueId": "987-654-321",
            "nativeSize": [.double(1398), .double(2034)],
            "currentMode": ["size": [.double(1398), .double(2034)], "preferredUIScale": .int64(3)],
            "pointScale": .int64(3), "currentOrientation": "rot0",
            "active": .bool(coverActive), "backlightState": .string(coverActive ? "activeOn" : "off"),
        ]
        let inner: XPCValue = [
            "external": false, "primary": false, "displayId": .int64(2), "uniqueId": "123-456-789",
            "nativeSize": [.double(1878), .double(2670)],
            "currentMode": ["size": [.double(2007), .double(2853)], "preferredUIScale": .int64(3)],
            "pointScale": .int64(3), "currentOrientation": "rot90",
            "active": .bool(innerActive), "backlightState": .string(innerActive ? "activeOn" : "off"),
        ]
        let external: XPCValue = [
            "external": true, "primary": false, "displayId": .int64(4),
            "nativeSize": [.double(1408), .double(2048)],
            "currentMode": ["size": [.double(0), .double(0)]],
            "active": false, "backlightState": "off",
        ]
        return ["CoreDevice.output": ["displays": [cover, inner, external]]]
    }

    func testDisplayQuerySelectsActivePanelOnPhysicalDuo() throws {
        let inner = try DisplayQuery.activeDisplay(from: duoDisplayReply(coverActive: false, innerActive: true))
        XCTAssertTrue(inner.isFoldable)
        XCTAssertTrue(inner.showsInnerPanel)
        XCTAssertEqual(inner.displayID, 2)
        XCTAssertEqual(inner.uniqueID, "123-456-789")
        XCTAssertEqual(inner.display.pixelWidth, 2007)
        XCTAssertEqual(inner.display.pixelHeight, 2853)
        XCTAssertEqual(inner.display.pointScale, 3)
        XCTAssertEqual(inner.currentOrientation, .landscapeRight)

        let cover = try DisplayQuery.activeDisplay(from: duoDisplayReply(coverActive: true, innerActive: false))
        XCTAssertTrue(cover.isFoldable)
        XCTAssertFalse(cover.showsInnerPanel)
        XCTAssertEqual(cover.displayID, 1)
        XCTAssertEqual(cover.uniqueID, "987-654-321")
        XCTAssertEqual(cover.display.pixelWidth, 1398)
        XCTAssertEqual(cover.display.pixelHeight, 2034)
        XCTAssertEqual(cover.currentOrientation, .portrait)

        // When both screens dim/lock, retain the previously active inner panel instead of jumping to cover.
        let locked = try DisplayQuery.activeDisplay(from: duoDisplayReply(coverActive: false, innerActive: false),
                                                    preferredDisplayID: 2)
        XCTAssertEqual(locked.displayID, 2)
        XCTAssertTrue(locked.showsInnerPanel)
    }

    func testDisplayQuerySingleScreenFallsBackToNativeSize() throws {
        let reply: PhoneUseKit.XPCDictionary = [
            "CoreDevice.output": [
                "displays": [[
                    "primary": true,
                    "nativeSize": [.double(1206), .double(2622)],
                    "pointScale": .double(3),
                ]],
            ],
        ]
        let single = try DisplayQuery.activeDisplay(from: reply)
        XCTAssertFalse(single.isFoldable)
        XCTAssertFalse(single.showsInnerPanel)
        XCTAssertEqual(single.displayID, 1)
        XCTAssertEqual(single.display.pixelWidth, 1206)
        XCTAssertEqual(single.display.pixelHeight, 2622)
    }

    func testTouchscreenServiceIDMappingMatchesDisplayUUIDs() {
        let reply: PhoneUseKit.XPCDictionary = [
            "connectedServices": [
                ["DeviceTypeHint": "Digitizer", "displayUUID": "987-654-321", "_ServiceID": .uint64(257)],
                ["DeviceTypeHint": "Digitizer", "displayUUID": "123-456-789", "_ServiceID": .uint64(258)],
                ["DeviceTypeHint": "Keyboard", "_ServiceID": .uint64(512)],
                ["DeviceTypeHint": "Trackpad", "_ServiceID": .uint64(1281)],
            ],
        ]
        XCTAssertEqual(HIDReports.touchscreenServiceIDs(from: reply), [
            "987-654-321": 257,
            "123-456-789": 258,
        ])
    }

    func testScreenCaptureRequestIncludesDisplayUniqueID() {
        let inner = ScreenCapture.request(displayUniqueID: "123-456-789")
        XCTAssertEqual(inner["CoreDevice.input"]?["displayUniqueID"]?.stringValue, "123-456-789")
        let defaultReq = ScreenCapture.request()
        XCTAssertEqual(defaultReq["CoreDevice.input"]?["displayUniqueID"], .null)
    }

    func testNormalizeScreenshotUnrotatesLandscapeInnerCaptureToNativePortrait() throws {
        let inner = PhysicalDisplay(
            display: DisplayInfo(pixelWidth: 2007, pixelHeight: 2853, pointScale: 3),
            displayID: 2, uniqueID: "123-456-789", isFoldable: true, showsInnerPanel: true,
            currentOrientation: .landscapeRight
        )
        let landscapeCapture = try makeTestImage(width: 280, height: 200)
        let normalized = IOSDeviceConnection.normalizeScreenshot(landscapeCapture, for: inner)
        XCTAssertEqual(normalized.width, 200)
        XCTAssertEqual(normalized.height, 280)

        let portraitCapture = try makeTestImage(width: 140, height: 200)
        let cover = PhysicalDisplay(
            display: DisplayInfo(pixelWidth: 1398, pixelHeight: 2034, pointScale: 3),
            displayID: 1, uniqueID: "987-654-321", isFoldable: true, showsInnerPanel: false,
            currentOrientation: .portrait
        )
        let untouched = IOSDeviceConnection.normalizeScreenshot(portraitCapture, for: cover)
        XCTAssertEqual(untouched.width, 140)
        XCTAssertEqual(untouched.height, 200)
    }

    private func makeTestImage(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
