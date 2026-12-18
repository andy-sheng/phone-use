import Foundation
import PhoneUseKit
import XCTest
@testable import PhoneUseUI

@MainActor
final class DevicePerformanceModelTests: XCTestCase {
    private func device(_ id: String) throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": id, "name": id, "platform": "android", "connection": "usb", "state": "ready", "session": "closed",
        ]))
    }

    private func sample(cpu: Double) -> DevicePerformance {
        DevicePerformance(timestamp: cpu, cpu: .init(usage: cpu), memory: .init(total: 200, used: 50),
                          frameRate: .init(value: 60, scope: .display))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for performance state")
    }

    func testPollsSequentiallyAndKeepsABoundedHistory() async throws {
        let counter = Counter()
        let model = DevicePerformanceModel(interval: .milliseconds(1)) { _ in
            let call = await counter.next()
            return DevicePerformance(timestamp: Double(call), cpu: .init(usage: Double(call)),
                                     memory: .init(total: 200, used: 50))
        }
        let task = Task { await model.run(device: try! device("one")) }
        try await waitUntil { model.history.count == DevicePerformanceModel.historyLimit && (model.latest?.timestamp ?? 0) > 70 }
        task.cancel()
        await task.value
        XCTAssertEqual(model.history.count, DevicePerformanceModel.historyLimit)
        XCTAssertEqual(model.history.last?.cpu, model.latest?.cpu?.usage)
        XCTAssertEqual(model.history.last?.memoryPercent, 25)
        let maximum = await counter.maximumInFlight
        XCTAssertEqual(maximum, 1)
        XCTAssertFalse(model.isSampling)
    }

    func testErrorsKeepTheLastSampleAndRetryLater() async throws {
        let counter = Counter()
        let model = DevicePerformanceModel(interval: .milliseconds(1), retryInterval: .seconds(5)) { _ in
            if await counter.next() == 1 { return DevicePerformance(timestamp: 1, cpu: .init(usage: 5)) }
            throw DeviceHubError.serviceFailed("ADB went away")
        }
        let task = Task { await model.run(device: try! device("one")) }
        try await waitUntil { model.error != nil }
        XCTAssertEqual(model.latest?.cpu?.usage, 5)
        XCTAssertTrue(model.error?.contains("ADB went away") == true)
        let calls = await counter.calls
        try await Task.sleep(for: .milliseconds(50))
        let callsSoonAfter = await counter.calls
        XCTAssertEqual(callsSoonAfter, calls, "an error waits for the retry interval")
        task.cancel()
        await task.value
    }

    func testSwitchingDevicesClearsHistoryAndDropsLateReplies() async throws {
        let gate = Gate()
        let model = DevicePerformanceModel(interval: .seconds(10)) { device in
            if device.id == "old" { await gate.wait() }
            return DevicePerformance(timestamp: 1, cpu: .init(usage: device.id == "old" ? 99 : 1))
        }
        model.apply(sample(cpu: 40))
        let old = Task { await model.run(device: try! device("old")) }
        try await waitUntil { model.isSampling }
        XCTAssertNil(model.latest, "a different device starts without the previous history")
        let new = Task { await model.run(device: try! device("new")) }
        try await waitUntil { model.latest?.cpu?.usage == 1 }
        await gate.open()
        await old.value
        XCTAssertEqual(model.latest?.cpu?.usage, 1)
        XCTAssertEqual(model.history.count, 1)
        new.cancel()
        await new.value
        model.stop(clear: true)
        XCTAssertNil(model.latest)
        XCTAssertTrue(model.history.isEmpty)
    }
}

private actor Counter {
    private(set) var calls = 0
    private(set) var maximumInFlight = 0
    private var inFlight = 0

    func next() async -> Int {
        calls += 1
        let call = calls
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        // Suspending lets an overlapping request enter the actor and be counted.
        try? await Task.sleep(for: .microseconds(200))
        inFlight -= 1
        return call
    }
}

private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
