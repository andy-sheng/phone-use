import XCTest
import PhoneUseKit
@testable import PhoneUseApp

final class UnlockCredentialTests: XCTestCase {
    func testManualUnlockWithoutSavedPasscodeUsesTheDeviceResult() async throws {
        for platform in ["android", "ios"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "udid": UUID().uuidString, "name": "Fixture", "platform": platform,
                "connection": "usb", "state": "ready", "session": "closed",
            ])
            let device = try JSONDecoder().decode(DeviceSummary.self, from: data)
            for expected: DeviceUnlockResult in [.alreadyUnlocked, .unlocked, .noPasscodeRequired, .needsPasscode] {
                let controller = DeviceUnlockController { id, takePIN in
                    XCTAssertEqual(id, device.id)
                    if expected == .needsPasscode {
                        let pin = try await takePIN(id)
                        XCTAssertNil(pin)
                    }
                    return expected
                }
                let result = try await controller.unlock(device, manualRetry: true)
                XCTAssertEqual(result, expected)
            }
        }
    }

    func testNoPasscodeSettingReplacesPINAndCanBeCleared() throws {
        let item = UnlockCredential(deviceID: "test-" + UUID().uuidString)
        defer { try? item.remove() }
        try item.save("0123")
        _ = try item.reserve()
        try item.apply(.noPasscode)
        try item.releaseReservation()
        XCTAssertEqual(try UnlockCredential.savedStatuses()[item.deviceID], .noPasscode)
        XCTAssertNil(try item.reserve())
        XCTAssertNil(try item.savedPIN())
        try item.apply(.pin("0321"))
        XCTAssertEqual(try item.reserve(), "0321")
        try item.apply(.remove)
        XCTAssertNil(try UnlockCredential.savedStatuses()[item.deviceID])
    }

    func testLocalCredentialIsPerDeviceAndFailedAttemptsStayReserved() throws {
        let item = UnlockCredential(deviceID: "test-" + UUID().uuidString)
        let other = UnlockCredential(deviceID: "test-" + UUID().uuidString)
        defer { try? item.remove() }
        XCTAssertNil(try UnlockCredential.savedStatuses()[item.deviceID])
        XCTAssertNil(try item.savedPIN())
        XCTAssertNil(try item.reserve())
        XCTAssertThrowsError(try item.save("code"))
        try item.save("012345")
        XCTAssertEqual(try UnlockCredential.savedStatuses()[item.deviceID], .saved)
        XCTAssertEqual(try item.savedPIN(), "012345")
        XCTAssertNil(try other.savedPIN())
        XCTAssertNil(try other.reserve())
        XCTAssertEqual(try item.reserve(), "012345")
        XCTAssertEqual(try item.savedPIN(), "012345")
        XCTAssertEqual(try UnlockCredential.savedStatuses()[item.deviceID], .pending)
        XCTAssertThrowsError(try UnlockCredential(deviceID: item.deviceID).reserve())
        try item.releaseReservation()
        XCTAssertEqual(try item.reserve(), "012345")
        try item.save("0012")
        XCTAssertEqual(try item.reserve(), "0012")
        try item.remove()
        XCTAssertNil(try UnlockCredential.savedStatuses()[item.deviceID])
        XCTAssertNil(try item.savedPIN())
        XCTAssertNil(try item.reserve())
    }

    func testPreparationErrorReleasesPINButUnconfirmedDeliveryKeepsItReserved() async throws {
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": UUID().uuidString, "name": "Fixture", "platform": "ios",
            "connection": "usb", "state": "ready", "session": "closed",
        ]))
        let item = UnlockCredential(deviceID: device.id)
        defer { try? item.remove() }
        try item.save("0123")
        let preparationFailure = DeviceUnlockController { id, takePIN in
            let pin = try await takePIN(id)
            XCTAssertEqual(pin, "0123")
            throw CancellationError()
        }
        do {
            _ = try await preparationFailure.unlock(device)
            XCTFail("Expected the preparation error")
        } catch is CancellationError {}
        XCTAssertEqual(try UnlockCredential.savedStatuses()[device.id], .saved)

        let interruptedInput = DeviceUnlockController { id, takePIN in
            _ = try await takePIN(id)
            return .unconfirmed
        }
        let result = try await interruptedInput.unlock(device)
        XCTAssertEqual(result, .unconfirmed)
        XCTAssertThrowsError(try item.reserve())
        let retry = DeviceUnlockController { id, takePIN in
            let pin = try await takePIN(id)
            XCTAssertEqual(pin, "0123")
            do {
                _ = try await interruptedInput.unlock(device, manualRetry: true)
                XCTFail("Overlapping retry should be refused")
            } catch {
                XCTAssertTrue(String(describing: error).contains("being unlocked"))
            }
            return .unlocked
        }
        let retried = try await retry.unlock(device, manualRetry: true)
        XCTAssertEqual(retried, .unlocked)
        XCTAssertEqual(try UnlockCredential.savedStatuses()[device.id], .saved)

        _ = try item.reserve()
        let alreadyOpen = DeviceUnlockController { _, _ in .alreadyUnlocked }
        let verified = try await alreadyOpen.unlock(device, manualRetry: true)
        XCTAssertEqual(verified, .alreadyUnlocked)
        XCTAssertEqual(try UnlockCredential.savedStatuses()[device.id], .saved)
    }

    func testOldReservationCannotReleaseNewAttemptAfterReconfiguration() throws {
        let old = UnlockCredential(deviceID: "test-" + UUID().uuidString)
        let current = UnlockCredential(deviceID: old.deviceID)
        defer { try? old.remove() }
        try old.save("0123")
        _ = try old.reserve()
        try current.save("0321")
        _ = try current.reserve()
        try old.releaseReservation()
        XCTAssertEqual(try UnlockCredential.savedStatuses()[old.deviceID], .pending)
        try current.releaseReservation()
        XCTAssertEqual(try UnlockCredential.savedStatuses()[old.deviceID], .saved)
    }
}
