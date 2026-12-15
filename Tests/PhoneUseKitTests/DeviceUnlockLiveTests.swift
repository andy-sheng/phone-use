import XCTest
@testable import PhoneUseKit

/// Real-device check of the unlock flow up to the passcode keypad. No PIN is supplied, so nothing is
/// typed. Run with a running PhoneUse and a locked device that has a passcode:
/// `PHONEUSE_LIVE_UNLOCK_DEVICE=<udid> swift test --filter DeviceUnlockLiveTests`
final class DeviceUnlockLiveTests: XCTestCase {
    func testReachesSettledKeypadWithoutTyping() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let udid = environment["PHONEUSE_LIVE_UNLOCK_DEVICE"] else {
            throw XCTSkip("Set PHONEUSE_LIVE_UNLOCK_DEVICE to a locked device with a passcode")
        }
        let rounds = Int(environment["PHONEUSE_LIVE_UNLOCK_ROUNDS"] ?? "") ?? 3
        let session = try await DeviceHub.shared.session(for: udid)
        for round in 1...rounds {
            // The lock button sleeps an awake display and wakes a sleeping one, so rounds start both ways.
            try await session.press(.lock)
            try await Task.sleep(for: .seconds(2.5))
            let start = ContinuousClock.now
            let result = try await session.unlock { _ in nil }
            // Face ID unlocks when the owner happens to look at the device.
            XCTAssertTrue([.needsPasscode, .unlocked].contains(result), "round \(round): \(result.rawValue)")
            print("round \(round): \(result.rawValue) in \(ContinuousClock.now - start)")
        }
        try await session.press(.lock)
    }
}
