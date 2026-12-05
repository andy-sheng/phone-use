import Foundation
import XCTest
@testable import PhoneUseUI

@MainActor
final class ScreenOffTests: XCTestCase {
    func testPausedFramesMeanTheScreenIsOffUntilFramesReturn() {
        let model = ScreenModel()
        let start = ContinuousClock.now
        model.checkFrames(at: start + .seconds(60))
        XCTAssertFalse(model.isScreenOff, "nothing is concluded before the first frame")

        model.frameArrived(at: start)
        model.checkFrames(at: start + .milliseconds(1500))
        XCTAssertFalse(model.isScreenOff, "about one frame-rate report a second is normal")
        model.checkFrames(at: start + ScreenModel.screenOffDelay)
        XCTAssertTrue(model.isScreenOff)
        XCTAssertNil(model.framesPerSecond, "a rate for frames that stopped is not shown")

        model.frameArrived(at: start + .seconds(5))
        XCTAssertFalse(model.isScreenOff, "waking or unlocking resumes frames")
    }
}
