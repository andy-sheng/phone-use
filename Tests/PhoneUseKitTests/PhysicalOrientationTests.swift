import XCTest
@testable import PhoneUseKit

/// Physical iOS rotation simulates the pose with devicectl and follows SpringBoard's interface.
final class PhysicalOrientationTests: XCTestCase {
    /// Repeated Rotate Left on iPhone must change the screen on every click: the interface never
    /// turns upside down, so that pose is skipped.
    func testIPhoneTurnsSkipUpsideDownWhileIPadVisitsEveryOrientation() {
        var orientation = DeviceOrientation.portrait
        for expected in [DeviceOrientation.landscapeLeft, .landscapeRight, .portrait] {
            orientation = orientation.rotated(.left, allowsUpsideDown: false)
            XCTAssertEqual(orientation, expected)
        }
        for expected in [DeviceOrientation.landscapeRight, .landscapeLeft, .portrait] {
            orientation = orientation.rotated(.right, allowsUpsideDown: false)
            XCTAssertEqual(orientation, expected)
        }
        for start in DeviceOrientation.allCases {
            XCTAssertEqual(start.rotated(.left, allowsUpsideDown: true), start.rotated(.left))
            XCTAssertEqual(start.rotated(.right, allowsUpsideDown: true), start.rotated(.right))
        }
    }

    func testTurnReturnsInterfaceOnceTheForegroundAppFollows() async throws {
        let poses = PoseLog()
        var reads = [DeviceOrientation.portrait, .landscapeLeft]
        let result = try await IOSDeviceConnection.turn(
            from: .portrait, to: .landscapeLeft, followsInterface: true,
            setPose: { await poses.set($0) },
            readInterface: { reads.isEmpty ? nil : reads.removeFirst() }, poll: .zero)
        XCTAssertEqual(result, .landscapeLeft)
        let set = await poses.values
        XCTAssertEqual(set, [.landscapeLeft])
    }

    /// The case from the diagnostics: on a portrait-only home screen the pose kept turning while
    /// the preview stayed put, so a later click landed on upside down and showed nothing.
    func testPortraitOnlyScreenRestoresThePoseAndExplains() async throws {
        let poses = PoseLog()
        do {
            _ = try await IOSDeviceConnection.turn(
                from: .portrait, to: .landscapeLeft, followsInterface: true,
                setPose: { await poses.set($0) }, readInterface: { .portrait }, poll: .zero, attempts: 3)
            XCTFail("A rotation that changed nothing must report why")
        } catch DeviceHubError.deviceNotReady(let message) {
            XCTAssertTrue(message.contains("does not support"), message)
        }
        let set = await poses.values
        XCTAssertEqual(set, [.landscapeLeft, .portrait])
    }

    func testOrientationLockIsNamedWhenTheInterfaceStaysPut() async throws {
        do {
            _ = try await IOSDeviceConnection.turn(
                from: .portrait, to: .landscapeRight, followsInterface: true,
                setPose: { DevicePose(orientation: $0, isLocked: true) }, readInterface: { .portrait },
                poll: .zero, attempts: 1)
            XCTFail("A locked device must report its lock")
        } catch DeviceHubError.deviceNotReady(let message) {
            XCTAssertTrue(message.contains("Orientation lock"), message)
        }
    }

    func testAppThatSettlesOnAnotherOrientationIsShownAsIs() async throws {
        let result = try await IOSDeviceConnection.turn(
            from: .portrait, to: .landscapeLeft, followsInterface: true,
            setPose: { DevicePose(orientation: $0) }, readInterface: { .landscapeRight },
            poll: .zero, attempts: 2)
        XCTAssertEqual(result, .landscapeRight)
    }

    func testWithoutSpringBoardThePoseIsShown() async throws {
        let result = try await IOSDeviceConnection.turn(
            from: .portrait, to: .landscapeRight, followsInterface: false,
            setPose: { DevicePose(orientation: $0) }, readInterface: { XCTFail("Not read"); return nil })
        XCTAssertEqual(result, .landscapeRight)
    }

    func testUnreadableInterfaceFallsBackToThePose() async throws {
        let result = try await IOSDeviceConnection.turn(
            from: .portrait, to: .landscapeLeft, followsInterface: true,
            setPose: { DevicePose(orientation: $0) }, readInterface: { nil }, poll: .zero, attempts: 2)
        XCTAssertEqual(result, .landscapeLeft)
    }
}

private actor PoseLog {
    private(set) var values: [DeviceOrientation] = []

    func set(_ orientation: DeviceOrientation) -> DevicePose {
        values.append(orientation)
        return DevicePose(orientation: orientation)
    }
}
