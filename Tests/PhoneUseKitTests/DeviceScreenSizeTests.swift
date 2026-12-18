import CoreVideo
import Foundation
import IOSurface
import XCTest
@testable import PhoneUseKit

final class DeviceScreenSizeTests: XCTestCase {
    func testParsesAndValidatesSizes() throws {
        XCTAssertEqual(DeviceScreenSize("390x844"), try DeviceScreenSize(width: 390, height: 844))
        XCTAssertEqual(DeviceScreenSize(" 1080 × 2400 "), try DeviceScreenSize(width: 1080, height: 2400))
        for text in ["", "390", "390x", "0x844", "390x844x2", "-1x5", "390.5x844", "20000x10"] {
            XCTAssertNil(DeviceScreenSize(text), text)
        }
        XCTAssertThrowsError(try DeviceScreenSize(width: 10_001, height: 10))
        XCTAssertEqual(try DeviceScreenSize(width: 390, height: 844).description, "390 × 844")
    }

    func testAndroidOverrideKeepsThePanelUprightAndReportsTheSize() throws {
        func display(_ values: [String: Any]) throws -> DisplayInfo {
            try JSONDecoder().decode(DisplayInfo.self, from: JSONSerialization.data(withJSONObject: values))
        }
        // A landscape-shaped logical display on a portrait phone at rotation 0.
        let overridden = try display(["pixelWidth": 1600, "pixelHeight": 900, "pointScale": 1, "androidRotation": 0,
                                      "geometryID": "g", "screenSizeOverride": [1600, 900], "androidNaturalLandscape": false])
        XCTAssertEqual(overridden.androidFrameOrientation, .portrait)
        XCTAssertEqual(overridden.androidScreenSize, try DeviceScreenSize(width: 1600, height: 900))
        // Without the hint, the shape decides as before.
        let plain = try display(["pixelWidth": 1600, "pixelHeight": 900, "pointScale": 1, "androidRotation": 0])
        XCTAssertNotEqual(plain.androidFrameOrientation, .portrait)
        XCTAssertNil(plain.androidScreenSize)
    }

    func testDisplayFollowsTheResizableSceneWhileItIsShown() throws {
        let main = try ScenePanel(width: 1206, height: 2622)
        // The scene's surface keeps its largest size; the scene fills its top-left corner.
        let scene = try ScenePanel(width: 3000, height: 2400, regionOfInterest: CGRect(x: 0, y: 0, width: 1500, height: 2100))
        let display = SimulatorDisplay(panels: [.init(descriptor: main, identifier: "main")],
                                       scenePanel: .init(descriptor: scene, identifier: "scene"))
        defer { display.close() }
        XCTAssertTrue(display.hasResizableScene)
        XCTAssertFalse(display.showsResizableScene)
        display.setOrientation(.landscapeRight)
        XCTAssertEqual(try display.pixelSize().width, 2622)

        let notified = NotificationCount()
        let observer = display.addObserver { notified.add() }
        defer { display.removeObserver(observer) }
        display.showResizableScene(true)
        XCTAssertEqual(notified.value, 1)
        XCTAssertEqual(display.identifier, "scene")
        // The scene is a window of its own size, whichever way the device is held.
        XCTAssertEqual(display.framebufferOrientation, .portrait)
        XCTAssertEqual(try display.pixelSize().width, 1500)
        XCTAssertEqual(try display.pixelSize().height, 2100)
        XCTAssertEqual(display.digitizerTarget, 4)
        // Touches address the whole surface, not just the scene.
        XCTAssertEqual(display.digitizerPoint(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 0.25, y: 0.4375))
        XCTAssertEqual(display.digitizerPoint(CGPoint(x: 1, y: 1)), CGPoint(x: 0.5, y: 0.875))

        // Before the scene reports its region, the whole surface is the picture.
        scene.screenProperties.regionOfInterest = .zero
        XCTAssertEqual(try display.pixelSize().width, 3000)
        XCTAssertEqual(display.digitizerPoint(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 0.5, y: 0.5))

        display.showResizableScene(false)
        XCTAssertEqual(display.identifier, "main")
        XCTAssertEqual(display.framebufferOrientation, .landscapeRight)
        XCTAssertEqual(display.digitizerTarget, 0)
        // The main display ignores the scene's last region.
        scene.screenProperties.regionOfInterest = CGRect(x: 0, y: 0, width: 1500, height: 2100)
        XCTAssertEqual(display.digitizerPoint(CGPoint(x: 0.5, y: 0.5)), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(try display.pixelSize().width, 2622)
    }

    func testDisplayWithoutASceneIgnoresRequestsToShowIt() throws {
        let display = SimulatorDisplay(panels: [.init(descriptor: try ScenePanel(width: 100, height: 200), identifier: "main")])
        defer { display.close() }
        display.showResizableScene(true)
        XCTAssertFalse(display.hasResizableScene)
        XCTAssertFalse(display.showsResizableScene)
        XCTAssertEqual(display.identifier, "main")
    }

    func testResizeCommandsAndDeviceCtlFailureReason() throws {
        let size = try DeviceScreenSize(width: 390, height: 844)
        XCTAssertEqual(SimulatorAppResize.arguments("start", device: "UDID", size: size),
                       ["device", "appResize", "start", "--device", "UDID", "--preferred-size", "390x844"])
        let document: [String: Any] = ["error": ["userInfo": [
            "NSLocalizedDescription": ["string": "Failed to initialize resizable app session."],
            "NSLocalizedFailureReason": ["string": "There is no foreground application to move to the resizable display."],
        ]]]
        XCTAssertEqual(DeviceCtl.failure(in: document),
                       "Failed to initialize resizable app session. There is no foreground application to move to the resizable display.")
    }

    /// Opt-in integration check on a booted iOS 27 simulator. Launches Settings, moves it into a
    /// resizable scene, resizes it, then returns it to the device screen.
    func testBootedSimulatorResizesItsForegroundApp() async throws {
        guard let id = ProcessInfo.processInfo.environment["DEVICEHUB_RESIZABLE_SIMULATOR_UDID"] else {
            throw XCTSkip("Set DEVICEHUB_RESIZABLE_SIMULATOR_UDID to exercise app resizing")
        }
        let values = ["udid": "simulator:\(id)", "platform": "ios", "connection": "simulator",
                      "name": "Simulator", "state": "ready", "session": "closed"]
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: values))
        let (connection, original) = try await SimulatorDeviceConnection.open(device)
        XCTAssertTrue(connection.canResizeScreen)
        do {
            try await connection.launchApp(bundleID: "com.apple.Preferences")
            try await connection.setScreenSize(DeviceScreenSize(width: 500, height: 700))
            XCTAssertTrue(connection.display.showsResizableScene)
            XCTAssertEqual(connection.screenSize, try DeviceScreenSize(width: 500, height: 700))
            let scale = Int(original.pointScale)
            var size = try connection.display.pixelSize()
            XCTAssertEqual(size.width, 500 * scale)
            XCTAssertEqual(size.height, 700 * scale)
            // The scene fills only part of its display's surface; screenshots show just the scene.
            let screenshot = try await connection.screenshot()
            XCTAssertEqual(screenshot.width, size.width)
            XCTAssertEqual(screenshot.height, size.height)
            try await assertPreviewShowsTheScene(connection.display, size: size)

            try await connection.setScreenSize(DeviceScreenSize(width: 800, height: 600))
            size = try connection.display.pixelSize()
            XCTAssertEqual(size.width, 800 * scale)
            XCTAssertEqual(size.height, 600 * scale)
            do {
                try await connection.rotate(.left)
                XCTFail("A resizable scene has no device orientation")
            } catch DeviceHubError.deviceNotReady {}

            try await connection.setScreenSize(nil)
            XCTAssertFalse(connection.display.showsResizableScene)
            XCTAssertNil(connection.screenSize)
            size = try connection.display.pixelSize()
            XCTAssertEqual(Double(size.width), original.pixelWidth)
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }

    /// Opt-in integration check on an Android device or emulator through the daemon that
    /// `DEVICEHUB_SOCKET` names. Overrides the display size, streams it, then restores it.
    @MainActor
    func testAndroidDisplaySizeWhenExplicitlyEnabled() async throws {
        guard let device = ProcessInfo.processInfo.environment["DEVICEHUB_TEST_ANDROID_RESIZE_UDID"], !device.isEmpty else {
            throw XCTSkip("Set DEVICEHUB_TEST_ANDROID_RESIZE_UDID to change an Android display size")
        }
        let session = try await DeviceHub.shared.session(for: device)
        XCTAssertTrue(session.canResizeScreen)
        let original = session.display
        XCTAssertNil(session.screenSize)
        do {
            for size in [try DeviceScreenSize(width: 720, height: 1280), try DeviceScreenSize(width: 1280, height: 720)] {
                try await session.setScreenSize(size)
                XCTAssertEqual(session.screenSize, size)
                XCTAssertEqual(Int(session.display.pixelWidth), size.width)
                XCTAssertEqual(Int(session.display.pixelHeight), size.height)
                // A landscape-shaped size on an upright phone is not a rotation.
                XCTAssertEqual(session.display.androidFrameOrientation, .portrait)
                let screenshot = try await session.screenshot()
                XCTAssertEqual(screenshot.width, size.width)
                XCTAssertEqual(screenshot.height, size.height)

                let stream = AndroidScrcpyScreenStream(session: session)
                _ = stream.copyPixelBuffer() // Keep decoded frames from the first one on.
                try await stream.start()
                XCTAssertTrue(stream.hasDecodedFrame)
                let deadline = ContinuousClock.now + .seconds(3)
                while stream.copyPixelBuffer() == nil, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let frame = try XCTUnwrap(stream.copyPixelBuffer())
                XCTAssertEqual(CVPixelBufferGetWidth(frame), size.width)
                XCTAssertEqual(CVPixelBufferGetHeight(frame), size.height)
                stream.stop()
            }
            try await session.restorePreviewRotation()
        } catch {
            try? await session.restorePreviewRotation()
            throw error
        }
        XCTAssertNil(session.screenSize)
        XCTAssertEqual(session.display.pixelWidth, original.pixelWidth)
        XCTAssertEqual(session.display.pixelHeight, original.pixelHeight)
    }

    /// The CPU copy, the encoders' GPU crop and the preview layer must all hold the same scene.
    @MainActor
    private func assertPreviewShowsTheScene(_ display: SimulatorDisplay, size: (width: Int, height: Int)) async throws {
        let stream = SimulatorScreenStream(display: display) { throw CancellationError() }
        try await stream.start()
        defer { stream.stop() }
        let image = try XCTUnwrap(display.liveImage())
        XCTAssertEqual(image.width, size.width)
        XCTAssertEqual(image.height, size.height)
        let expected = try XCTUnwrap(image.dataProvider?.data as Data?)
        let pixels = try XCTUnwrap(display.livePixelBuffer())
        XCTAssertEqual(CVPixelBufferGetWidth(pixels), size.width)
        XCTAssertEqual(CVPixelBufferGetHeight(pixels), size.height)
        let cropped = try XCTUnwrap(CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue())
        XCTAssertLessThan(Self.difference(cropped, expected, bytesPerRow: image.bytesPerRow), 2)

        let surfaceLayer = try XCTUnwrap((stream.layer as? SimulatorPreviewLayer)?.surfaceLayer)
        let deadline = ContinuousClock.now + .seconds(3)
        while (surfaceLayer.contents as? IOSurface)?.width != size.width, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let shown = try XCTUnwrap(surfaceLayer.contents as? IOSurface)
        XCTAssertEqual(shown.width, size.width)
        XCTAssertEqual(shown.height, size.height)
    }

    /// Mean absolute difference per byte between a BGRA surface and BGRA rows, sampling every 8th row.
    private static func difference(_ surface: IOSurface, _ rows: Data, bytesPerRow: Int) -> Double {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        var total = 0, count = 0
        rows.withUnsafeBytes { expected in
            for row in stride(from: 0, to: surface.height, by: 8) {
                let actual = (surface.baseAddress + row * surface.bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for column in 0..<(surface.width * 4) where column % 4 != 3 {
                    total += abs(Int(actual[column]) - Int(expected[row * bytesPerRow + column]))
                    count += 1
                }
            }
        }
        return Double(total) / Double(max(count, 1))
    }
}

private final class NotificationCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

private final class SceneScreenProperties: NSObject {
    @objc let screenID: UInt32 = 4
    @objc var regionOfInterest = CGRect.zero
}

private final class ScenePanel: NSObject {
    @objc let screenProperties = SceneScreenProperties()
    @objc let framebufferSurface: IOSurface

    init(width: Int, height: Int, regionOfInterest: CGRect = .zero) throws {
        screenProperties.regionOfInterest = regionOfInterest
        framebufferSurface = try XCTUnwrap(IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: width * 4,
            .allocSize: width * height * 4, .pixelFormat: 0x4247_5241,
        ]))
    }
}
