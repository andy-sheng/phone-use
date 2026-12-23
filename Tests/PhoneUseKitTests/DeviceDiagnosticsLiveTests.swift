import Foundation
import XCTest
@testable import PhoneUseKit

/// Reads crash reports and logs of every ready device through the daemon; changes nothing on them.
/// Run with `PHONEUSE_LIVE_DIAGNOSTICS=1`, and `PHONEUSE_SOCKET` for a daemon other than the app's.
final class DeviceDiagnosticsLiveTests: XCTestCase {
    private func devices() async throws -> [DeviceSummary] {
        guard ProcessInfo.processInfo.environment["PHONEUSE_LIVE_DIAGNOSTICS"] == "1" else {
            throw XCTSkip("Set PHONEUSE_LIVE_DIAGNOSTICS=1 with ready devices attached")
        }
        let devices = try await DaemonClient.withClient { try await $0.devices() }.filter { $0.isReady && !$0.isHibernated }
        XCTAssertFalse(devices.isEmpty, "No ready device to read")
        return devices
    }

    func testReadsReportsOfEveryReadyDevice() async throws {
        for device in try await devices() {
            let list = try await device.crashReports(limit: 5)
            print("reports \(device.udid): \(list.reports.map(\.id)) more: \(list.hasMore)")
            guard let newest = list.reports.first else { continue }
            let report = try await device.crashReport(newest.id)
            XCTAssertEqual(report.report.id, newest.id)
            XCTAssertFalse(report.text.isEmpty, device.udid)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try await device.saveCrashReport(newest.id, to: file)
            XCTAssertGreaterThan(try Data(contentsOf: file).count, 0, device.udid)
            do {
                try await device.saveCrashReport(newest.id, to: file)
                XCTFail("An existing file must not be replaced")
            } catch {}
        }
    }

    func testBuffersTheLogOfEveryReadyDevice() async throws {
        for device in try await devices() {
            let session = try await device.startLogs()
            try await Task.sleep(for: .seconds(3))
            let page = try await device.readLogs(session.sessionID, DeviceLogQuery(limit: 3))
            print("log \(device.udid) \(session.level): \(page.entries)")
            XCTAssertTrue(page.running, page.error ?? device.udid)
            XCTAssertFalse(page.entries.isEmpty, device.udid)
            XCTAssertLessThan(abs(page.entries.first?.date.timeIntervalSinceNow ?? .infinity), 60, "old lines are not replayed")
            try await device.stopLogs(session.sessionID)
            do {
                _ = try await device.readLogs(session.sessionID)
                XCTFail("A stopped log cannot be read")
            } catch {}
        }
    }
}
