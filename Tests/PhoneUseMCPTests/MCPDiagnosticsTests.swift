import XCTest
@testable import PhoneUseKit
@testable import PhoneUseMCP

final class MCPDiagnosticsTests: XCTestCase {
    private let logID = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

    private func call(_ name: String, _ arguments: [String: Any], _ diagnostics: MCPDiagnosticsAccess) async throws -> [String: Any] {
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "phone", "name": "Phone", "platform": "ios", "connection": "usb", "state": "ready", "session": "closed",
        ]))
        var access = MCPDeviceAccess(devices: { [device] }, session: { _ in
            XCTFail("Diagnostics must not open a screen or input session")
            throw DeviceHubError.connectionClosed
        })
        access.diagnostics = diagnostics
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        let reply = await MCPServer.handle(request, access: access)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertNil(result["isError"], "\(result)")
        XCTAssertNotNil(MCPServer.encode(try XCTUnwrap(reply)))
        return try XCTUnwrap(result["structuredContent"] as? [String: Any])
    }

    /// The daemon's reply, as `Daemon/devicehubd/crash_reports.py` builds it.
    func testListsReportsWithTheirIdentity() async throws {
        let daemon = #"""
        {"reports":[{"id":"JetsamEvent-2026-12-22-100000.ips","kind":"memory","timestamp":1797904800.0,"killed":["Shop"]},
        {"id":"Shop-2026-12-20-100000.ips","kind":"crash","timestamp":1797904800.0,"process":"Shop","bundleID":"com.shop","version":"2.0 (7)"}],"hasMore":true}
        """#
        var access = MCPDiagnosticsAccess()
        access.list = { device, process, kind, limit in
            XCTAssertEqual(device.udid, "phone")
            XCTAssertEqual(process, "com.shop")
            XCTAssertNil(kind)
            XCTAssertEqual(limit, 2)
            return try JSONDecoder().decode(DeviceCrashReportList.self, from: Data(daemon.utf8))
        }
        let output = try await call("list_crash_reports", ["process": "com.shop", "limit": 2], access)
        let reports = try XCTUnwrap(output["reports"] as? [[String: Any]])
        XCTAssertEqual(reports[0]["killed"] as? [String], ["Shop"])
        XCTAssertNil(reports[0]["process"])
        XCTAssertEqual(reports[1]["report_id"] as? String, "Shop-2026-12-20-100000.ips")
        XCTAssertEqual(reports[1]["bundle_id"] as? String, "com.shop")
        let time = try XCTUnwrap(reports[1]["time"] as? String)
        XCTAssertEqual(ISO8601DateFormatter().date(from: time), Date(timeIntervalSince1970: 1_797_904_800), time)
        XCTAssertEqual(output["has_more"] as? Bool, true)
    }

    func testReadsAndSavesAReport() async throws {
        var access = MCPDiagnosticsAccess()
        access.read = { _, id in
            DeviceCrashReportText(report: .init(id: id, kind: .crash, process: "Shop"), text: "Exception: EXC_CRASH", truncated: false)
        }
        access.save = { _, id, destination in
            XCTAssertEqual(id, "a.ips")
            XCTAssertEqual(destination.path, "/tmp/a.ips")
        }
        let report = try await call("read_crash_report", ["report_id": "a.ips"], access)
        XCTAssertEqual(report["text"] as? String, "Exception: EXC_CRASH")
        XCTAssertEqual(report["kind"] as? String, "crash")
        let saved = try await call("download_crash_report", ["report_id": "a.ips", "destination": "/tmp/a.ips"], access)
        XCTAssertEqual(saved["local_path"] as? String, "/tmp/a.ips")
    }

    func testStartsReadsAndStopsALog() async throws {
        let page = #"""
        {"entries":[{"timestamp":1797904800.25,"level":"error","process":"Shop","pid":42,"message":"no route","subsystem":"com.shop","category":"net","cursor":3},
        {"timestamp":1797904801.5,"level":"warning","pid":7,"category":"Tag","message":"slow","cursor":4}],"nextCursor":9,"hasMore":false,"dropped":2,"running":false,"error":"device unplugged"}
        """#
        var access = MCPDiagnosticsAccess()
        access.start = { [logID] _, process, level in
            XCTAssertEqual(process, "nope.nope")
            XCTAssertEqual(level, .debug)
            return DeviceLogSession(sessionID: logID, level: .debug, process: "nope.nope", isApp: false)
        }
        access.page = { [logID] _, id, query in
            XCTAssertEqual(id, logID)
            XCTAssertEqual(query, DeviceLogQuery(after: 2, contains: "SHOP", level: .warning, limit: 50))
            return try JSONDecoder().decode(DeviceLogPage.self, from: Data(page.utf8))
        }
        access.stop = { [logID] _, id in XCTAssertEqual(id, logID) }
        let started = try await call("start_device_logs", ["process": "nope.nope", "level": "debug"], access)
        XCTAssertEqual(started["log_id"] as? String, logID)
        XCTAssertNotNil(started["note"], "an unknown app would otherwise look like a silent one")
        let read = try await call("read_device_logs", ["log_id": logID, "after": 2, "contains": "SHOP", "level": "warning", "limit": 50], access)
        let lines = try XCTUnwrap(read["lines"] as? [String])
        XCTAssertTrue(lines[0].hasSuffix(":00.250 error Shop[42] com.shop:net no route"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix(":01.500 warning [7] Tag slow"), lines[1])
        XCTAssertEqual(read["next_cursor"] as? Int, 9)
        XCTAssertEqual(read["dropped"] as? Int, 2)
        XCTAssertEqual(read["running"] as? Bool, false)
        XCTAssertEqual(read["error"] as? String, "device unplugged")
        let stopped = try await call("stop_device_logs", ["log_id": logID], access)
        XCTAssertEqual(stopped["stopped"] as? Bool, true)
    }

    func testRejectsInvalidArgumentsBeforeReachingADevice() throws {
        for (name, arguments) in [
            ("list_crash_reports", ["kind": "boom"]), ("list_crash_reports", ["limit": 0]), ("list_crash_reports", ["limit": 101]),
            ("list_crash_reports", ["process": ""]), ("read_crash_report", [:]),
            ("download_crash_report", ["report_id": "a.ips", "destination": "a.ips"]),
            ("download_crash_report", ["report_id": "a.ips", "destination": "/tmp/"]),
            ("start_device_logs", ["level": "verbose"]), ("read_device_logs", ["log_id": "1"]),
            ("read_device_logs", ["log_id": logID, "after": -1]), ("read_device_logs", ["log_id": logID, "after": 1.5]),
            ("read_device_logs", ["log_id": logID, "limit": 501]), ("stop_device_logs", [:]),
        ] as [(String, [String: Any])] {
            XCTAssertThrowsError(try MCPCommand(name: name, arguments: arguments), "\(name) \(arguments)")
        }
    }

    func testEveryToolIsListedAndOnlyReadingIsReadOnly() {
        let tools = MCPToolCatalog.definitions.filter { MCPDiagnosticsCommand.names.contains($0["name"] as? String ?? "") }
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), MCPDiagnosticsCommand.names)
        let readOnly = tools.filter { ($0["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool == true }
        XCTAssertEqual(Set(readOnly.compactMap { $0["name"] as? String }), ["list_crash_reports", "read_crash_report", "read_device_logs"])
    }
}
