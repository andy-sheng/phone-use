import Foundation
import XCTest
@testable import PhoneUseKit

final class DevicePerformanceTests: XCTestCase {
    func testDecodesTheDaemonSample() throws {
        let json = #"""
        {"timestamp": 1797562989.5, "cpu": {"usage": 6.4, "cores": [3.5, 13.6]},
         "memory": {"total": 8000, "used": 6000}, "gpuUsage": 12,
         "frameRate": {"value": 48.0, "scope": "app", "jank": 5.0},
         "battery": {"level": 80, "charging": false, "full": false, "externalPower": false,
                     "temperature": 30.12, "voltage": 3.9, "current": -0.5},
         "thermal": {"state": "moderate", "temperatures": [{"name": "CPU", "value": 41.5}]},
         "foreground": {"name": "com.example.app", "pid": 4242, "cpu": 60.0, "memory": 209715200},
         "processes": [{"pid": 1561, "name": "system_server", "cpu": 7.1, "memory": null}]}
        """#
        let sample = try JSONDecoder().decode(DevicePerformance.self, from: Data(json.utf8))
        XCTAssertEqual(sample.date, Date(timeIntervalSince1970: 1797562989.5))
        XCTAssertNil(sample.scope)
        XCTAssertEqual(sample.cpu, .init(usage: 6.4, cores: [3.5, 13.6]))
        XCTAssertEqual(sample.memory?.fraction, 0.75)
        XCTAssertEqual(sample.gpuUsage, 12)
        XCTAssertEqual(sample.frameRate, .init(value: 48, scope: .app, jank: 5))
        XCTAssertEqual(try XCTUnwrap(sample.battery?.power), -1.95, accuracy: 0.0001)
        XCTAssertEqual(sample.thermal?.state, "moderate")
        XCTAssertEqual(sample.foreground?.pid, 4242)
        XCTAssertEqual(sample.processes, [.init(pid: 1561, name: "system_server", cpu: 7.1, memory: nil)])

        let minimal = try JSONDecoder().decode(DevicePerformance.self, from: Data(#"{"timestamp": 1, "processes": []}"#.utf8))
        XCTAssertNil(minimal.cpu)
        XCTAssertNil(minimal.memory)
        XCTAssertNil(minimal.battery)
        XCTAssertEqual(minimal.processes, [])

        let roundTrip = try JSONDecoder().decode(DevicePerformance.self, from: JSONEncoder().encode(sample))
        XCTAssertEqual(roundTrip, sample)
    }

    func testMemoryWithoutTotalHasNoFraction() {
        XCTAssertNil(DevicePerformance.Memory(total: nil, used: 5).fraction)
        XCTAssertNil(DevicePerformance.Memory(total: 0, used: 5).fraction)
        XCTAssertEqual(DevicePerformance.Memory(total: 4, used: 9).fraction, 1)
    }

    func testSimulatorCPUIsTheChangeInCPUTimeAsAShareOfTheMac() {
        typealias Sample = SimulatorPerformance.ProcessSample
        let before = [
            Sample(pid: 10, name: "launchd_sim", cpuTime: 1_000_000_000, footprint: 10),
            Sample(pid: 11, name: "SpringBoard", cpuTime: 5_000_000_000, footprint: 300),
            Sample(pid: 12, name: "Ended", cpuTime: 0, footprint: 999),
            Sample(pid: 13, name: "OldName", cpuTime: 0, footprint: 1),
        ]
        let after = [
            Sample(pid: 10, name: "launchd_sim", cpuTime: 1_050_000_000, footprint: 10),
            // 1.5 s of CPU in half a second: three busy cores.
            Sample(pid: 11, name: "SpringBoard", cpuTime: 6_500_000_000, footprint: 300),
            Sample(pid: 13, name: "Reused", cpuTime: 9_000_000_000, footprint: 2),
            Sample(pid: 14, name: "Started", cpuTime: 1_000, footprint: 50),
        ]
        let sample = SimulatorPerformance.summarize(before: before, after: after, elapsed: 0.5, cores: 10,
                                                    timestamp: Date(timeIntervalSince1970: 7))
        XCTAssertEqual(sample.scope, .simulator)
        XCTAssertEqual(sample.timestamp, 7)
        XCTAssertEqual(sample.cpu, .init(usage: 31, cores: []))
        XCTAssertEqual(sample.memory, .init(total: nil, used: 362))
        XCTAssertNil(sample.battery)
        XCTAssertEqual(sample.processes.map(\.name), ["SpringBoard", "launchd_sim", "Started", "Reused"])
        XCTAssertEqual(sample.processes.map(\.cpu), [300, 10, nil, nil])
    }

    func testSimulatorProcessesAreEverythingBelowItsLaunchdSim() {
        let pairs: [(pid: Int32, parent: Int32)] = [(1, 0), (100, 1), (101, 100), (102, 101), (103, 100), (200, 1), (201, 200), (0, 0)]
        XCTAssertEqual(SimulatorPerformance.descendants(of: 100, in: pairs), [100, 101, 102, 103])
        XCTAssertEqual(SimulatorPerformance.descendants(of: 999, in: pairs), [999])
    }

    func testAMissingSimulatorIsNotReady() {
        XCTAssertThrowsError(try SimulatorPerformance.processes(of: UUID().uuidString)) { error in
            guard case DeviceHubError.deviceNotReady = error else { return XCTFail("\(error)") }
        }
    }

    func testOnlyReadyDevicesCanBeSampled() async throws {
        let offline = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "android:x", "name": "Phone", "platform": "android", "connection": "usb", "state": "unauthorized", "session": "closed",
        ]))
        XCTAssertFalse(offline.canSamplePerformance)
        do {
            _ = try await offline.performance()
            XCTFail("An unauthorized device must not be sampled")
        } catch DeviceHubError.deviceNotReady {}
    }
}
