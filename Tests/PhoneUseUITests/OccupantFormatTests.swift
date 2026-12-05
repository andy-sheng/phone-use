import Foundation
import XCTest
@testable import PhoneUseUI
import PhoneUseKit

final class OccupantFormatTests: XCTestCase {
    func testRecentActivityReadsInChineseWhateverTheAppLocale() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(DeviceOccupant.ago(now, now: now), "刚刚")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-8), now: now), "8 秒前")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-185), now: now), "3 分钟前")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(-7300), now: now), "2 小时前")
        XCTAssertEqual(DeviceOccupant.ago(now.addingTimeInterval(5), now: now), "刚刚", "clock skew never shows a negative age")
    }
}
