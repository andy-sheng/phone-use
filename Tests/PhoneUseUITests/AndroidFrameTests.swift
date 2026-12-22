import AppKit
import PhoneUseKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

@MainActor
final class AndroidFrameTests: XCTestCase {
    /// A notch at the top center of the upright screen, as the daemon reports it.
    private let notch = CGRect(x: 0.45, y: 0, width: 0.1, height: 0.03)

    private func render(_ style: DeviceFrameStyle, orientation: DeviceOrientation = .portrait,
                        cutouts: [CGRect] = [], dimming: Double = 0) throws -> (NSBitmapImageRep, CGSize) {
        let screen = CGSize(width: 600, height: 1300)
        let upright = orientation.isLandscape ? CGSize(width: screen.height, height: screen.width) : screen
        let ratio = upright.width / upright.height
        let size = style.outerSize(screenWidth: upright.width, screenAspectRatio: ratio)
        let frame = DeviceFrame(screenAspectRatio: ratio, style: style, orientation: orientation,
                                screenCutouts: cutouts) { Color.white }
            .frame(width: size.width, height: size.height)
            .environment(\.showsDeviceFrameShadow, false)
            .environment(\.deviceScreenDimming, dimming)
        let image = try XCTUnwrap(ImageRenderer(content: frame).cgImage)
        return (NSBitmapImageRep(cgImage: image), size)
    }

    private func brightness(_ bitmap: NSBitmapImageRep, _ point: CGPoint) throws -> CGFloat {
        let color = try XCTUnwrap(bitmap.colorAt(x: Int(point.x), y: Int(point.y))?.usingColorSpace(.deviceRGB))
        return (color.redComponent + color.greenComponent + color.blueComponent) / 3
    }

    /// A point given normalized to the screen inside a frame of the given size.
    private func screenPoint(_ x: CGFloat, _ y: CGFloat, in size: CGSize) -> CGPoint {
        let bezel = min(size.width, size.height) * DeviceFrameStyle.android.bezelFraction
        return CGPoint(x: bezel + x * (size.width - 2 * bezel), y: bezel + y * (size.height - 2 * bezel))
    }

    func testCutoutsTurnWithTheDevice() {
        XCTAssertEqual(notch.normalizedTurned(to: .portrait), notch)
        XCTAssertEqual(notch.normalizedTurned(to: .portraitUpsideDown).minY, 0.97, accuracy: 0.0001)
        XCTAssertEqual(notch.normalizedTurned(to: .portraitUpsideDown).midX, 0.5, accuracy: 0.0001)
        // The top of the upright device faces right after a clockwise turn, and left after the other.
        XCTAssertEqual(notch.normalizedTurned(to: .landscapeRight).maxX, 1, accuracy: 0.0001)
        XCTAssertEqual(notch.normalizedTurned(to: .landscapeLeft).minX, 0, accuracy: 0.0001)
        XCTAssertEqual(notch.normalizedTurned(to: .landscapeLeft).midY, 0.5, accuracy: 0.0001)
        XCTAssertEqual([notch].topReach(turnedTo: .portrait), 0.03, accuracy: 0.0001)
        XCTAssertEqual([notch].topReach(turnedTo: .portraitUpsideDown), 0)
    }

    func testCutoutMarksTheTopOfAnUpsideDownDevice() throws {
        let (upright, size) = try render(.android, cutouts: [notch])
        XCTAssertLessThan(try brightness(upright, screenPoint(0.46, 0.005, in: size)), 0.2)
        XCTAssertGreaterThan(try brightness(upright, screenPoint(0.54, 0.995, in: size)), 0.9)

        let (flipped, _) = try render(.android, orientation: .portraitUpsideDown, cutouts: [notch])
        XCTAssertGreaterThan(try brightness(flipped, screenPoint(0.46, 0.005, in: size)), 0.9)
        XCTAssertLessThan(try brightness(flipped, screenPoint(0.54, 0.995, in: size)), 0.2)
    }

    func testBezelCameraMarksTheTopWhenTheScreenHasNoCutout() throws {
        for (orientation, cameraAtTop) in [(DeviceOrientation.portrait, true), (.portraitUpsideDown, false)] {
            let (bitmap, size) = try render(.android, orientation: orientation)
            let shortSide = min(size.width, size.height)
            let style = DeviceFrameStyle.android
            let depth = (shortSide * style.bandFraction + shortSide * style.bezelFraction) / 2
            let top = CGPoint(x: size.width / 2, y: depth)
            let bottom = CGPoint(x: size.width / 2, y: size.height - depth)
            let bezel = try brightness(bitmap, CGPoint(x: size.width / 3, y: depth))
            let lens = try brightness(bitmap, cameraAtTop ? top : bottom)
            XCTAssertGreaterThan(lens, bezel + 0.05, "\(orientation) should show its camera")
            XCTAssertEqual(try brightness(bitmap, cameraAtTop ? bottom : top), bezel, accuracy: 0.02)
        }
        // With a cutout, the camera sits behind it instead.
        let (bitmap, size) = try render(.android, cutouts: [notch])
        let depth = min(size.width, size.height) * (DeviceFrameStyle.android.bandFraction
            + DeviceFrameStyle.android.bezelFraction) / 2
        XCTAssertEqual(try brightness(bitmap, CGPoint(x: size.width / 2, y: depth)),
                       try brightness(bitmap, CGPoint(x: size.width / 3, y: depth)), accuracy: 0.02)
    }

    func testDimmingKeepsToTheScreen() throws {
        for style in [DeviceFrameStyle.android, .iPhone] {
            for orientation in [DeviceOrientation.portrait, .landscapeRight] {
                let (plain, size) = try render(style, orientation: orientation)
                let (dimmed, _) = try render(style, orientation: orientation, dimming: 0.28)
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                XCTAssertLessThan(try brightness(dimmed, center), try brightness(plain, center) - 0.15)
                // Nothing shows outside the frame's rounded corners, and the bezel keeps its color.
                for x in [1, Int(size.width) - 2] {
                    for y in [1, Int(size.height) - 2] {
                        XCTAssertLessThan(try XCTUnwrap(dimmed.colorAt(x: x, y: y)).alphaComponent, 0.02)
                    }
                }
                let bezel = CGPoint(x: size.width / 3, y: min(size.width, size.height) * style.bezelFraction * 0.7)
                XCTAssertEqual(try brightness(dimmed, bezel), try brightness(plain, bezel), accuracy: 0.005)
            }
        }
    }

    func testAndroidCornersAreTighterThanTheIPhone() throws {
        let (android, _) = try render(.android)
        let (iPhone, _) = try render(.iPhone)
        let corner = 24
        XCTAssertGreaterThan(try XCTUnwrap(android.colorAt(x: corner, y: corner)).alphaComponent, 0.9)
        XCTAssertLessThan(try XCTUnwrap(iPhone.colorAt(x: corner, y: corner)).alphaComponent, 0.1)
    }
}
