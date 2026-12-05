import PhoneUseKit
import XCTest
@testable import PhoneUseUI

@MainActor
final class PreviewLockActionTests: XCTestCase {
    func testOnlyMissingPasscodeOpensConfiguration() {
        for result: DeviceUnlockResult in [.alreadyUnlocked, .unlocked, .noPasscodeRequired, .needsUserUnlock, .unconfirmed, .needsPasscode] {
            var configurations = 0
            var messages: [String] = []
            result.present(configure: { configurations += 1 }, showMessage: { messages.append($0) })
            XCTAssertEqual(configurations, result == .needsPasscode ? 1 : 0)
            XCTAssertEqual(messages, result == .needsPasscode ? [] : [result.displayMessage])
        }
    }

    func testOnlyALockedScreenOffersUnlocking() {
        XCTAssertEqual(PreviewLockButton(.locked), .unlock)
        XCTAssertEqual(PreviewLockButton(.unlocked), .lock)
        // An iPhone before iOS 27.2 reports an unlocked screen as unknown.
        XCTAssertEqual(PreviewLockButton(.unknown), .lock)
    }
}
