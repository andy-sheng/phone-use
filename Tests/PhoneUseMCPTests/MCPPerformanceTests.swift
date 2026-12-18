import Foundation
import XCTest
import PhoneUseKit
@testable import PhoneUseMCP

final class MCPPerformanceTests: XCTestCase {
    private func request(_ arguments: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_performance", "arguments": arguments]]
    }

    func testReturnsTheSampleWithoutOpeningAScreenSession() async throws {
        let device = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "android:x", "name": "Phone", "platform": "android", "connection": "usb", "state": "ready", "session": "closed",
        ]))
        var access = MCPDeviceAccess(devices: { [device] }, session: { _ in
            XCTFail("Reading performance must not open a screen or input session")
            throw DeviceHubError.connectionClosed
        })
        access.performance = { sampled in
            XCTAssertEqual(sampled.udid, "android:x")
            return DevicePerformance(timestamp: 3, cpu: .init(usage: 12.5, cores: [10, 15]),
                                     frameRate: .init(value: 58, scope: .app, jank: 1.5),
                                     processes: [.init(pid: 7, name: "system_server", cpu: 130, memory: 1024)])
        }
        let reply = await MCPServer.handle(request(["device": "android:x"]), access: access)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        XCTAssertNil(result["isError"])
        let output = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(output["device"] as? String, "android:x")
        XCTAssertEqual((output["cpu"] as? [String: Any])?["usage"] as? Double, 12.5)
        XCTAssertEqual((output["frameRate"] as? [String: Any])?["scope"] as? String, "app")
        XCTAssertEqual((output["processes"] as? [[String: Any]])?.first?["cpu"] as? Double, 130)
        XCTAssertNil(output["battery"], "values a platform does not report are omitted")
    }

    func testIsReadOnlyAndRejectsUnknownArguments() throws {
        let definition = try XCTUnwrap(MCPToolCatalog.definitions.first { $0["name"] as? String == "get_performance" })
        XCTAssertEqual((definition["annotations"] as? [String: Any])?["readOnlyHint"] as? Bool, true)
        XCTAssertThrowsError(try MCPCommand(name: "get_performance", arguments: ["interval": 5]))
        guard case .performance = try MCPCommand(name: "get_performance", arguments: [:]).action else {
            return XCTFail("get_performance must decode to the performance action")
        }
    }
}
