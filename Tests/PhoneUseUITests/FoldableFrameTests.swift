import AppKit
import PhoneUseKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

@MainActor
final class FoldableFrameTests: XCTestCase {
    private func device(_ productType: String, connection: String = "simulator") throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: Data("""
            {"udid":"\(connection):fixture","name":"\(productType)","productType":"\(productType)",
             "connection":"\(connection)","state":"ready","session":"closed"}
            """.utf8))
    }

    func testDuoUsesItsOwnCoverAndInnerFrames() throws {
        let duo = try device("iPhone Duo")
        XCTAssertEqual(DeviceFrameStyle(duo), .foldableCover)
        XCTAssertEqual(DeviceFrameStyle(duo, showsInnerPanel: true), .foldableInner)
        let physicalDuo = try device("iPhone19,4", connection: "usb")
        XCTAssertEqual(physicalDuo.modelName, "iPhone Duo")
        XCTAssertTrue(physicalDuo.isFoldablePhone)
        XCTAssertEqual(DeviceFrameStyle(physicalDuo), .foldableCover)
        XCTAssertEqual(DeviceFrameStyle(physicalDuo, showsInnerPanel: true), .foldableInner)
        XCTAssertEqual(DeviceFrameStyle(try device("iPhone 17 Pro"), showsInnerPanel: true), .iPhone)
        XCTAssertEqual(DeviceFrameStyle(try device("iPhone19,3", connection: "usb"), showsInnerPanel: true), .iPhone)
        // Before a stream reports its size, a stopped Duo shows its cover's proportions.
        XCTAssertEqual(DeviceFrameStyle(duo).defaultScreenAspectRatio, 1398.0 / 2034.0, accuracy: 0.0001)
        XCTAssertEqual(DeviceFrameStyle(physicalDuo).defaultScreenAspectRatio, 1398.0 / 2034.0, accuracy: 0.0001)
        XCTAssertNotNil(DeviceFrameStyle.foldableCover.hinge)
        XCTAssertNil(DeviceFrameStyle.iPhone.hinge)
    }

    func testCoverCornersStaySquareAlongTheHingeAsTheDeviceTurns() throws {
        let screen = CGSize(width: 466, height: 678)
        // Corners as (top-left, top-right, bottom-right, bottom-left); true where the frame is square.
        let cases: [(DeviceOrientation, [Bool])] = [
            (.portrait, [true, false, false, true]),
            (.landscapeRight, [true, true, false, false]),
            (.portraitUpsideDown, [false, true, true, false]),
            (.landscapeLeft, [false, false, true, true]),
        ]
        for (orientation, square) in cases {
            let upright = orientation.isLandscape ? CGSize(width: screen.height, height: screen.width) : screen
            let ratio = upright.width / upright.height
            let size = DeviceFrameStyle.foldableCover.outerSize(screenWidth: upright.width, screenAspectRatio: ratio)
            let frame = DeviceFrame(screenAspectRatio: ratio, style: .foldableCover, orientation: orientation) {
                Color.white
            }
            .frame(width: size.width, height: size.height)
            .environment(\.showsDeviceFrameShadow, false)
            let image = try XCTUnwrap(ImageRenderer(content: frame).cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            let inset = 8
            let points = [(inset, inset), (Int(size.width) - inset, inset),
                          (Int(size.width) - inset, Int(size.height) - inset), (inset, Int(size.height) - inset)]
            for (index, point) in points.enumerated() {
                let alpha = try XCTUnwrap(bitmap.colorAt(x: point.0, y: point.1)).alphaComponent
                if square[index] {
                    XCTAssertGreaterThan(alpha, 0.9, "\(orientation) corner \(index) should be square")
                } else {
                    XCTAssertLessThan(alpha, 0.1, "\(orientation) corner \(index) should be rounded")
                }
            }
        }
    }
}
