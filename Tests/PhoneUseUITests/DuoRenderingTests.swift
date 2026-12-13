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
