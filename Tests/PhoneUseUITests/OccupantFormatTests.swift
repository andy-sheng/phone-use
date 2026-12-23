import Foundation
import XCTest
@testable import PhoneUseUI
import PhoneUseKit

final class OccupantFormatTests: XCTestCase {
    func testRecentActivityReadsAsATimeAgo() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(DeviceOccupant.ago(now, now: now), "just now")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-8), now: now), "8 sec ago")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-185), now: now), "3 min ago")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-7300), now: now), "2 hr ago")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(5), now: now), "just now", "clock skew never shows a negative age")
    }
}
