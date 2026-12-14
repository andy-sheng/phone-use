import AppKit
import PhoneUseKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

@MainActor
final class DuoRenderingTests: XCTestCase {
    func testEveryTransitionStartsAndEndsAtTheCommandedAngle() {
        for from in SimulatorPosture.allCases {
            for to in SimulatorPosture.allCases where from != to {
                let start = DuoPose.pose(from: from, to: to, progress: 0)
                let end = DuoPose.pose(from: from, to: to, progress: 1)
                XCTAssertEqual(start.left - start.right, from.angle * .pi / 180, accuracy: 0.0001)
                XCTAssertEqual(end.left - end.right, to.angle * .pi / 180, accuracy: 0.0001)
                XCTAssertEqual(start.brightness, 1, accuracy: 0.0001)
                for step in 0...100 {
                    let pose = DuoPose.pose(from: from, to: to, progress: Double(step) / 100)
                    XCTAssertTrue((-0.0001 ... Double.pi + 0.0001).contains(pose.left - pose.right))
                    XCTAssertGreaterThan(pose.projectedAspect, 0)
                }
            }
        }
        let opening = DuoPose.pose(from: .closed, to: .openFlat, progress: 0.5)
        XCTAssertGreaterThan(cos(opening.left), 0, "Cover should still be facing out")
        XCTAssertLessThan(cos(opening.right), 0, "Camera back should be visible")
    }

    func testOpenLeavesMeetWithoutAHairlineOrRimsHangingOffTheEdges() throws {
        let height: CGFloat = 697
        let size = CGSize(width: height * DuoPose.flatAspect, height: height)
        for pose in [DuoPose.halfOpen, DuoPose.pose(from: .partiallyOpen, to: .openFlat, progress: 0.5)] {
            let renderer = ImageRenderer(content: DuoChassis(pose: pose, size: size, rotation: 0) { _, _ in
                Color(white: 0.8)
            })
            renderer.scale = 2
            let bitmap = Bitmap(try XCTUnwrap(renderer.cgImage))
            let row = bitmap.height / 2
            let a = height * pose.extent(pose.left), b = height * pose.extent(pose.right)
            let center = (max(0, a, b) + min(0, a, b)) / 2
            func column(_ x: CGFloat) -> Int {
                Int(((size.width / 2 + (x - center) * pose.scale) * renderer.scale).rounded(.down))
            }

            // The shading runs straight through the hinge, with nothing showing between the leaves.
            let hinge = column(0)
            let left = bitmap.pixel(hinge - 6, row).red, right = bitmap.pixel(hinge + 6, row).red
            for x in hinge - 3 ... hinge + 3 {
                let pixel = bitmap.pixel(x, row)
                XCTAssertEqual(pixel.alpha, 1, accuracy: 0.01, "\(pose) at \(x)")
                XCTAssertLessThanOrEqual(pixel.red, max(left, right) + 0.02, "\(pose) at \(x)")
                XCTAssertGreaterThanOrEqual(pixel.red, min(left, right) - 0.02, "\(pose) at \(x)")
            }
            XCTAssertEqual(bitmap.pixel(column(min(a, b)) - 4, row).alpha, 0, accuracy: 0.01, "\(pose)")
            XCTAssertEqual(bitmap.pixel(column(max(a, b)) + 4, row).alpha, 0, accuracy: 0.01, "\(pose)")
        }
        // A leaf passing edge-on during a fold still shows its rim.
        XCTAssertGreaterThan(DuoChassis<EmptyView>.rimWidth(angle: .pi / 2, height: height), 10)
    }

    func testHalfOpenTouchMappingMatchesBothLiveLayersAfterEveryTurn() throws {
        _ = NSApplication.shared
        let size = CGSize(width: 979, height: 697)
        let half = DuoPose.halfOpenSize(size)
        for orientation in DeviceOrientation.allCases {
            let left = CALayer(), right = CALayer()
            let angle = DuoPose.physicalRotation(orientation, inner: true)
            let landscape = orientation.isLandscape
            let width = landscape ? half.width : half.height
            let height = landscape ? half.height : half.width
            let view = DuoChassis(pose: .halfOpen, size: size, rotation: angle) { _, isLeft in
                ScreenSurface(screenLayer: isLeft ? left : right, acceptsInput: false, onTouch: { _, _ in })
            }.frame(width: width, height: height)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            host.frame.size = CGSize(width: width, height: height)
            host.displayIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            host.layoutSubtreeIfNeeded()
            let root = try XCTUnwrap(host.layer)
            for layer in [left, right] {
                XCTAssertNotNil(layer.superlayer)
                XCTAssertEqual(layer.bounds.width, landscape ? 951 : 669, accuracy: 1)
                for x in [0.15, 0.4, 0.6, 0.8] {
                    for y in [0.15, 0.4, 0.6, 0.8] {
                        let point = CGPoint(x: x, y: y)
                        let native = orientation.nativePoint(point)
                        guard (native.y >= 0.5) == (layer === left) else { continue }
                        let location = layer.convert(CGPoint(x: x * layer.bounds.width, y: y * layer.bounds.height), to: root)
                        let hit = DuoPose.screenPoint(CGPoint(x: location.x / width, y: location.y / height), landscape: landscape)
                        XCTAssertEqual(hit.x, x, accuracy: 0.004, "\(orientation), \(location)")
                        XCTAssertEqual(hit.y, y, accuracy: 0.004, "\(orientation), \(location)")
                    }
                }
            }
        }
    }
}

/// An RGBA copy of a rendered image, addressed from its top-left pixel.
private struct Bitmap {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) {
        width = image.width
        height = image.height
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                    bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        self.bytes = bytes
    }

    /// The premultiplied red channel and the coverage of one pixel.
    func pixel(_ x: Int, _ y: Int) -> (red: Double, alpha: Double) {
        let index = (y * width + x) * 4
        return (Double(bytes[index]) / 255, Double(bytes[index + 3]) / 255)
    }
}
