import Foundation
import PhoneUseKit
import XCTest
@testable import PhoneUseMCP

/// Creates an Android emulator, takes it through every management tool and deletes it again. Needs a
/// running PhoneUse, the Android SDK with its Command-line Tools and a system image:
/// `PHONEUSE_LIVE_EMULATOR=1 swift test --filter AndroidEmulatorLiveTests`
final class AndroidEmulatorLiveTests: XCTestCase {
    func testAnEmulatorsWholeLife() async throws {
        guard ProcessInfo.processInfo.environment["PHONEUSE_LIVE_EMULATOR"] == "1" else {
            throw XCTSkip("Set PHONEUSE_LIVE_EMULATOR=1 to create, boot and delete an Android emulator")
        }
        let options = try await call("list_simulator_options")
        let runtime = try XCTUnwrap((options["runtimes"] as? [[String: Any]])?.first {
            ($0["identifier"] as? String).map(AndroidEmulatorLifecycle.isRuntime) == true
        }, "\(options["unavailable"] ?? "no Android system image")")
        let model = try XCTUnwrap((runtime["supportedDeviceTypes"] as? [[String: Any]])?.first)

        let name = "PhoneUse 测试 \(UUID().uuidString.prefix(4))"
        let created = try await call("create_simulator", ["name": name, "device_type": model["identifier"]!, "runtime": runtime["identifier"]!])
        let off = try XCTUnwrap(created["device"] as? String)
        XCTAssertTrue(off.hasPrefix(AndroidEmulators.idPrefix), off)
        do {
            // Discovery may see the new files before they carry the name.
            var row = try await listed(off) { $0["name"] as? String == name }
            XCTAssertEqual(row["simulatorState"] as? String, "Shutdown")

            var booted = try await identifier(call("start_simulator", ["device": off]))
            XCTAssertTrue(booted.hasPrefix("android:emulator-"), booted)
            row = try await listed(off) { $0["udid"] as? String == booted }
            XCTAssertEqual(row["state"] as? String, "ready", "It is ready as soon as the call returns")
            XCTAssertEqual(row["name"] as? String, name)

            _ = try await call("rename_device", ["device": booted, "name": name + " 2"])
            _ = try await listed(off) { $0["name"] as? String == name + " 2" }

            let erased = try await identifier(call("erase_simulator", ["device": booted]))
            XCTAssertEqual(erased, off)
            _ = try await listed(off) { $0["simulatorState"] as? String == "Shutdown" }

            // It boots again after erasing, and answers to its AVD while it runs.
            booted = try await identifier(call("start_simulator", ["device": off]))
            let closed = try await identifier(call("shutdown_simulator", ["device": off]))
            XCTAssertEqual(closed, off)
            _ = try await listed(off) { $0["simulatorState"] as? String == "Shutdown" }
        } catch {
            _ = try? await call("delete_simulator", ["device": off])
            throw error
        }
        _ = try await call("delete_simulator", ["device": off])
        let deadline = ContinuousClock.now + .seconds(10)
        while try await DeviceHub.shared.devices().contains(where: { $0.hasIdentifier(off) }) {
            guard ContinuousClock.now < deadline else { return XCTFail("\(off) is still listed") }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func call(_ tool: String, _ arguments: [String: Any] = [:]) async throws -> [String: Any] {
        let start = ContinuousClock.now
        let reply = await MCPServer.handle(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                            "params": ["name": tool, "arguments": arguments]], access: .live)
        let result = try XCTUnwrap(reply?["result"] as? [String: Any])
        guard result["isError"] as? Bool != true, let content = result["structuredContent"] as? [String: Any] else {
            throw DeviceHubError.serviceFailed("\(tool): \(result["content"] ?? "")")
        }
        print("\(tool): \(ContinuousClock.now - start)")
        return content
    }

    private func identifier(_ content: [String: Any]) throws -> String { try XCTUnwrap(content["device"] as? String) }

    private func listed(_ avd: String, _ condition: ([String: Any]) -> Bool) async throws -> [String: Any] {
        let deadline = ContinuousClock.now + .seconds(10)
        let name = avd.dropFirst(AndroidEmulators.idPrefix.count)
        while true {
            let devices = try await call("list_devices")["devices"] as? [[String: Any]] ?? []
            if let row = devices.first(where: { $0["avd"] as? String == String(name) }), condition(row) { return row }
            guard ContinuousClock.now < deadline else {
                throw DeviceHubError.timeout("listing \(avd): \(devices.filter { $0["avd"] != nil })")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}
