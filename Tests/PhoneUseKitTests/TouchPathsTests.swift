import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseKit

final class TouchPathsTests: XCTestCase {
    private actor Recorder {
        private(set) var events: [(phase: TouchPhase, points: [CGPoint])] = []
        private let failure: TouchPhase?
        init(failAt failure: TouchPhase? = nil) { self.failure = failure }
        func send(_ phase: TouchPhase, _ points: [CGPoint]) throws {
            events.append((phase, points))
            if phase == failure { throw DeviceHubError.connectionClosed }
        }
    }

    private let pinch = [[CGPoint(x: 0.4, y: 0.5), CGPoint(x: 0.2, y: 0.5)],
                         [CGPoint(x: 0.6, y: 0.5), CGPoint(x: 0.8, y: 0.5)]]

    func testEveryFingerTakesTheWholeDurationInEqualTimePerSegment() throws {
        let paths = try TouchPaths([[CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0)],
                                    [CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1)],
                                    [CGPoint(x: 0.5, y: 0.5)]])
        XCTAssertEqual(paths.positions(at: 0), [.zero, .zero, CGPoint(x: 0.5, y: 0.5)])
        XCTAssertEqual(paths.positions(at: 0.25), [CGPoint(x: 0.25, y: 0), CGPoint(x: 0, y: 0.5), CGPoint(x: 0.5, y: 0.5)])
        XCTAssertEqual(paths.positions(at: 0.5), [CGPoint(x: 0.5, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 0.5, y: 0.5)])
        XCTAssertEqual(paths.positions(at: 1), [CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0.5, y: 0.5)])
    }

    func testPathsOutsideTheScreenAreRefused() {
        for x in [-0.01, 1.01, Double.nan, Double.infinity] {
            XCTAssertThrowsError(try TouchPaths([[CGPoint(x: 0.5, y: 0.5)], [CGPoint(x: x, y: 0.5)]]))
        }
        XCTAssertThrowsError(try TouchPaths([]))
        XCTAssertThrowsError(try TouchPaths([[CGPoint(x: 0.5, y: 0.5)], []]))
    }

    func testFingersGoDownMoveAndLiftTogether() async throws {
        let recorder = Recorder()
        try await TouchPaths(pinch).play(over: .milliseconds(50)) { try await recorder.send($0, $1) }
        let events = await recorder.events
        XCTAssertEqual(events.map(\.phase), [.began, .moved, .moved, .moved, .ended])
        XCTAssertTrue(events.allSatisfy { $0.points.count == 2 })
        XCTAssertEqual(events.first?.points, pinch.map { $0[0] })
        XCTAssertEqual(events.last?.points, pinch.map { $0[1] })
    }

    func testAFailedOrCancelledGestureLiftsEveryFinger() async throws {
        let failing = Recorder(failAt: .moved)
        do {
            try await TouchPaths(pinch).play(over: .milliseconds(50)) { try await failing.send($0, $1) }
            XCTFail("the failure must reach the caller")
        } catch DeviceHubError.connectionClosed {}
        let failed = await failing.events
        XCTAssertEqual(failed.map(\.phase), [.began, .moved, .ended])
        XCTAssertEqual(failed.last?.points, pinch.map { $0[0] })

        let recorder = Recorder(), paths = try TouchPaths(pinch)
        let gesture = Task { try await paths.play(over: .seconds(10)) { try await recorder.send($0, $1) } }
        while await recorder.events.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        gesture.cancel()
        do { try await gesture.value; XCTFail("a cancelled gesture must not report success") } catch is CancellationError {}
        let cancelled = await recorder.events
        XCTAssertEqual(cancelled.last?.phase, .ended)
        XCTAssertEqual(cancelled.last?.points.count, 2)
    }

    func testTouchscreenReportsGiveEachFingerASlotAndItsOwnIdentity() {
        let points = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0)]
        let down = [UInt8](HIDReports.touchscreen(.moved, at: points))
        XCTAssertEqual(down.count, 58)
        XCTAssertEqual(Array(down[0..<13]), [0x09, 2, 5, 0xC0, 0, 0, 0xFF, 0xFF, 0xC1, 0xFF, 0xFF, 0, 0])
        XCTAssertEqual(Array(down[13..<44]), Array(repeating: 0, count: 27) + [0x02, 0, 0, 0])
        // The report that lifts them still names both.
        let up = [UInt8](HIDReports.touchscreen(.ended, at: points))
        XCTAssertEqual(Array(up[0..<13]), [0x09, 2, 5, 0x00, 0, 0, 0xFF, 0xFF, 0x01, 0xFF, 0xFF, 0, 0])
        // One finger keeps the report it always had.
        let single = [UInt8](HIDReports.touchscreen(state: HIDReports.contact, x: 0, y: 1))
        XCTAssertEqual(Array(single[0..<13]), [0x09, 1, 5, 0xC2, 0, 0, 0xFF, 0xFF, 0, 0, 0, 0, 0])
    }
}
