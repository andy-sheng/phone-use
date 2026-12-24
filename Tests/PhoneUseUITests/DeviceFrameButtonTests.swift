import AppKit
import PhoneUseKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

/// The buttons drawn on the preview's frame, pressed by clicking them.
@MainActor
final class DeviceFrameButtonTests: XCTestCase {
    private func buttons(_ productType: String, connection: String = "usb", platform: String = "ios") throws -> [HardwareButton] {
        try JSONDecoder().decode(DeviceSummary.self, from: Data("""
            {"udid":"\(connection):fixture","name":"fixture","productType":"\(productType)","platform":"\(platform)",
             "connection":"\(connection)","state":"ready","session":"closed"}
            """.utf8)).buttons
    }

    func testFrameOffersOnlyTheButtonsOfTheModel() throws {
        func offered(_ style: DeviceFrameStyle, _ buttons: [HardwareButton]) -> [HardwareButton] {
            style.pressableParts(of: buttons).map(\.button)
        }
        XCTAssertEqual(offered(.iPhone, try buttons("iPhone17,3")), [.action, .volumeUp, .volumeDown, .lock, .cameraControl])
        // iPhone 15 has a mute switch in place of the Action button.
        XCTAssertEqual(offered(.iPhone, try buttons("iPhone15,4")), [.volumeUp, .volumeDown, .lock])
        XCTAssertEqual(offered(.iPhone, try buttons("iPhone 17", connection: "simulator")), [.action, .volumeUp, .volumeDown, .lock])
        XCTAssertEqual(offered(.iPad, try buttons("iPad16,3")), [.lock, .volumeUp, .volumeDown])
        XCTAssertEqual(offered(.android, try buttons("Pixel 9", platform: "android")), [.volumeUp, .volumeDown, .lock])
        XCTAssertEqual(offered(.foldableCover, try buttons("iPhone19,4")), [.volumeDown, .volumeUp, .lock])
    }

    func testClicksPressTheButtonUnderThePointerInEveryPose() throws {
        // Points in the upright 400 × 800 frame's outer edge, just inside and just outside it.
        let points: [(HardwareButton, CGPoint)] = [
            (.action, CGPoint(x: 3, y: 154)), (.volumeUp, CGPoint(x: -4, y: 232)), (.volumeDown, CGPoint(x: 3, y: 312)),
            (.lock, CGPoint(x: 404, y: 272)), (.cameraControl, CGPoint(x: 397, y: 496)),
        ]
        for pose in [DeviceOrientation.portrait, .landscapeRight, .portraitUpsideDown, .landscapeLeft] {
            let stage = try FrameStage(orientation: pose)
            for (button, point) in points {
                stage.click(upright: point)
                stage.wait { !stage.log.pressed.isEmpty }
                XCTAssertEqual(stage.log.pressed, [button], "\(pose)")
                stage.log.pressed = []
            }
            // The rest of the bezel presses nothing, and neither does the screen.
            stage.click(upright: CGPoint(x: 3, y: 600))
            stage.click(upright: CGPoint(x: 200, y: 232))
            XCTAssertEqual(stage.log.pressed, [], "\(pose)")
            XCTAssertEqual(stage.log.touches.count, 0, "\(pose)")
        }
    }

    func testDragFromAButtonIsStillAnEdgeGesture() throws {
        let stage = try FrameStage(orientation: .portrait)
        stage.drag(upright: [CGPoint(x: 5, y: 312), CGPoint(x: 60, y: 312), CGPoint(x: 200, y: 312)])
        stage.wait { stage.log.touches.last?.phase == .ended }
        XCTAssertEqual(stage.log.pressed, [])
        XCTAssertEqual(stage.log.touches.first?.phase, .began)
        XCTAssertEqual(stage.log.touches.last?.phase, .ended)
        let start = try XCTUnwrap(stage.log.touches.first?.point), end = try XCTUnwrap(stage.log.touches.last?.point)
        // Locations are measured in the frame, not in the button's own area.
        XCTAssertEqual(start.x, 0, accuracy: 0.001)
        XCTAssertEqual(start.y, (312 - 14) / 772, accuracy: 0.01)
        XCTAssertEqual(end.x, (200 - 14) / 372, accuracy: 0.01)
    }

    func testCompactWindowsBorderLeavesTheButtonsClickable() throws {
        // The border that resizes the compact window lies right outside the frame.
        let stage = try FrameStage(orientation: .portrait, isCompact: true)
        stage.click(upright: CGPoint(x: 4, y: 312))
        stage.click(upright: CGPoint(x: 396, y: 272))
        stage.wait { stage.log.pressed.count == 2 }
        XCTAssertEqual(stage.log.pressed, [.volumeDown, .lock])
    }

    func testAFrameWithoutInputOnlyDrawsItsButtons() throws {
        let stage = try FrameStage(orientation: .portrait, acceptsPresses: false)
        stage.click(upright: CGPoint(x: 3, y: 312))
        XCTAssertEqual(stage.log.pressed, [])
    }
}

@MainActor
private final class FrameLog {
    var pressed: [HardwareButton] = []
    var touches: [(phase: TouchPhase, point: CGPoint)] = []
    var probed = false
}

/// A 400 × 800 frame of an iPhone with every button, in a window beyond the screen's edge.
@MainActor
private final class FrameStage {
    let log = FrameLog()
    private let window: NSWindow
    private let orientation: DeviceOrientation
    private let margin: CGFloat = 40

    init(orientation: DeviceOrientation, acceptsPresses: Bool = true, isCompact: Bool = false) throws {
        self.orientation = orientation
        let size = orientation.isLandscape ? CGSize(width: 800, height: 400) : CGSize(width: 400, height: 800)
        let log = log
        // The bezel is 3.5% of the short side, 14 points.
        let frame = DeviceFrame(screenAspectRatio: (size.width - 28) / (size.height - 28), orientation: orientation,
                                onEdgeTouch: { log.touches.append(($0, $1)) },
                                buttons: [.home, .lock, .volumeUp, .volumeDown, .action, .cameraControl, .siri],
                                onPress: acceptsPresses ? { log.pressed.append($0) } : nil) {
            Color.white
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            if isCompact {
                CompactFrameResizer(controller: CompactWindowController(), frameAspectRatio: size.width / size.height)
            }
        }
        .padding(margin)
        .overlay(alignment: .topLeading) {
            Color.clear.frame(width: 20, height: 20).contentShape(Rectangle()).onTapGesture { log.probed = true }
        }
        _ = NSApplication.shared
        window = NSWindow(contentRect: CGRect(x: -4000, y: -4000, width: size.width + 2 * margin, height: size.height + 2 * margin),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: frame)
        window.orderFrontRegardless()
        settle()
        // Clicks reach SwiftUI in a background window only where the system delivers them.
        let corner = CGPoint(x: 10, y: size.height + 2 * margin - 10)
        send(.leftMouseDown, inWindow: corner)
        send(.leftMouseUp, inWindow: corner)
        wait { log.probed }
        try XCTSkipUnless(log.probed, "This Mac delivers no clicks to a background window")
    }

    /// Lets a slow Mac catch up, up to two seconds.
    func wait(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(2)
        while !done(), Date() < deadline { settle() }
    }

    deinit { MainActor.assumeIsolated { window.orderOut(nil) } }

    func click(upright point: CGPoint) {
        send(.leftMouseDown, at: point)
        send(.leftMouseUp, at: point)
        settle()
    }

    func drag(upright points: [CGPoint]) {
        send(.leftMouseDown, at: points[0])
        for point in points { send(.leftMouseDragged, at: point) }
        send(.leftMouseUp, at: points[points.count - 1])
        settle()
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Sends the event at a point given on the upright device, wherever the pose moves it.
    private func send(_ type: NSEvent.EventType, at upright: CGPoint) {
        let turned = switch orientation {
        case .portrait: upright
        case .landscapeRight: CGPoint(x: 800 - upright.y, y: upright.x)
        case .portraitUpsideDown: CGPoint(x: 400 - upright.x, y: 800 - upright.y)
        case .landscapeLeft: CGPoint(x: upright.y, y: 400 - upright.x)
        }
        let height = window.contentView?.bounds.height ?? 0
        send(type, inWindow: CGPoint(x: turned.x + margin, y: height - turned.y - margin))
    }

    private func send(_ type: NSEvent.EventType, inWindow location: CGPoint) {
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                             clickCount: 1, pressure: 1) else { return }
        window.sendEvent(event)
    }
}
