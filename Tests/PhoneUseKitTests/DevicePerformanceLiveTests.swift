import Foundation
import XCTest
@testable import PhoneUseKit

/// Samples every ready device through the daemon (or libproc for simulators).
/// Run with `PHONEUSE_LIVE_PERFORMANCE=1`, and `DEVICEHUB_SOCKET` for a daemon other than the app's.
final class DevicePerformanceLiveTests: XCTestCase {
    func testSamplesEveryReadyDevice() async throws {
        guard ProcessInfo.processInfo.environment["PHONEUSE_LIVE_PERFORMANCE"] == "1" else {
            throw XCTSkip("Set PHONEUSE_LIVE_PERFORMANCE=1 with ready devices attached")
        }
        let client = try await DaemonClient.connect()
        let devices = try await client.devices().filter(\.canSamplePerformance)
        await client.close()
        XCTAssertFalse(devices.isEmpty, "No ready device to sample")
        for device in devices {
            let started = ContinuousClock.now
            let sample = try await device.performance()
            let encoded = String(decoding: try JSONEncoder().encode(sample), as: UTF8.self)
            print("performance \(device.udid) in \(started.duration(to: .now)): \(encoded.prefix(600))")
            let cpu = try XCTUnwrap(sample.cpu, device.udid)
            XCTAssert((0...100).contains(cpu.usage), "\(device.udid) CPU \(cpu.usage)")
            XCTAssertGreaterThan(sample.memory?.used ?? 0, 0, device.udid)
            XCTAssertFalse(sample.processes.isEmpty, device.udid)
            if device.isSimulator {
                XCTAssertEqual(sample.scope, .simulator)
                XCTAssertNil(sample.memory?.total)
                // A booted simulator runs a few hundred processes below its launchd_sim.
                XCTAssertGreaterThan(sample.memory?.used ?? 0, 100 << 20)
            } else {
                XCTAssertNotNil(sample.memory?.total, device.udid)
                XCTAssertNotNil(sample.battery, device.udid)
            }
        }
    }
}
