import CoreGraphics
import Foundation
import XCTest
@testable import PhoneUseMCP
import PhoneUseKit

private func claimDevice(_ id: String, name: String = "iPhone") throws -> DeviceSummary {
    try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
        "productVersion": "", "udid": id, "name": name, "platform": "ios", "connection": "simulator", "state": "ready", "session": "open",
    ]))
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class TapSession: MCPDeviceSession, @unchecked Sendable {
    let device: DeviceSummary
    let display: DisplayInfo
    private let taps = Box(0)
    var tapCount: Int { taps.value }

    init(_ device: DeviceSummary) throws {
        self.device = device
        display = try JSONDecoder().decode(DisplayInfo.self, from: JSONSerialization.data(withJSONObject: [
            "pixelWidth": 400, "pixelHeight": 800, "pointScale": 1,
        ]))
    }
    func startScreenRecording(to destination: URL) async throws -> any ScreenRecordingSession { throw DeviceHubError.connectionClosed }
    let canRotate = false
    let canFold = false
    func rotate(_ direction: DeviceRotationDirection) async throws {}
    func setPosture(_ posture: SimulatorPosture) async throws {}
    func sendTouch(_ phase: TouchPhase, x: Double, y: Double) async throws {}
    func screenshot() async throws -> CGImage { throw DeviceHubError.connectionClosed }
    func tap(x: Double, y: Double) async throws { taps.value += 1 }
    func longPress(x: Double, y: Double, duration: Duration) async throws {}
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Duration) async throws {}
    func press(_ buttons: [HardwareButton], duration: Duration?) async throws {}
    func launchApp(bundleID: String) async throws {}
    func uiTree() async throws -> UITree { throw DeviceHubError.connectionClosed }
    func activate(_ selector: UISelector) async throws {}
    func typeText(_ text: String, target: UISelector?) async throws -> TextDelivery { .paste }
    func clipboard() async throws -> DeviceClipboard { DeviceClipboard(items: []) }
    func setClipboard(_ clipboard: DeviceClipboard) async throws -> DeviceClipboard { clipboard }
}

final class MCPDeviceClaimsTests: XCTestCase {
    private let clock = Box(Date(timeIntervalSince1970: 1_000_000))
    private let alive = Box<Set<Int32>>([100, 101, 200, 201])

    private func makeClaims() -> MCPDeviceClaims {
        MCPDeviceClaims(idleTimeout: 300, now: { [clock] in clock.value }, isAlive: { [alive] in alive.value.contains($0) })
    }

    private func call(_ tool: String, _ arguments: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": arguments]]
    }

    private func hello(_ name: String, pid: Int32, parent: Int32, directory: String) -> [String: Any] {
        ["jsonrpc": "2.0", "method": MCPClient.notification,
         "params": MCPClient(name: name, processID: pid, parentProcessID: parent, directory: directory).params]
    }

    private func isError(_ reply: [String: Any]?) -> Bool {
        (reply?["result"] as? [String: Any])?["isError"] as? Bool == true
    }

    func testTwoAgentsCanOperateTheSameDeviceWithoutReleasing() async throws {
        let claims = makeClaims()
        let session = try TapSession(claimDevice("one"))
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session })
        let first = MCPCaller(claims: claims, connection: UUID())
        let second = MCPCaller(claims: claims, connection: UUID())
        _ = await MCPServer.handle(hello("claude-code", pid: 100, parent: 101, directory: "/tmp/phone-use"), access: access, caller: first)
        _ = await MCPServer.handle(hello("codex-mcp-client", pid: 200, parent: 201, directory: "/tmp/other"), access: access, caller: second)

        let tap = call("tap", ["device": "one", "x": 1, "y": 1])
        for caller in [first, second, first, second] {
            let reply = await MCPServer.handle(tap, access: access, caller: caller)
            XCTAssertFalse(isError(reply))
            XCTAssertEqual(claims.occupants["one"]?.holderID, caller.connection.uuidString)
        }
        claims.disconnect(first.connection)
        XCTAssertEqual(claims.occupants["one"]?.name, "Codex")
        XCTAssertEqual(session.tapCount, 4)
    }

    func testListDevicesNamesTheOccupantForEveryCaller() async throws {
        let claims = makeClaims()
        let one = try TapSession(claimDevice("one")), two = try TapSession(claimDevice("two", name: "iPad"))
        let access = MCPDeviceAccess(devices: { [one.device, two.device] }, session: { $0 == "one" ? one : two })
        let holder = MCPCaller(claims: claims, connection: UUID()), other = MCPCaller(claims: claims, connection: UUID())
        _ = await MCPServer.handle(hello("claude-code", pid: 100, parent: 101, directory: "/tmp/phone-use"), access: access, caller: holder)
        _ = await MCPServer.handle(call("tap", ["device": "one", "x": 1, "y": 1]), access: access, caller: holder)

        func rows(_ caller: MCPCaller) async -> [[String: Any]] {
            let reply = await MCPServer.handle(call("list_devices", [:]), access: access, caller: caller)
            return ((reply?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["devices"] as? [[String: Any]] ?? []
        }
        let seenByOther = await rows(other)
        XCTAssertEqual(seenByOther.first { $0["udid"] as? String == "one" }?["occupied_by"] as? String, "Claude Code · phone-use")
        XCTAssertEqual(seenByOther.first { $0["udid"] as? String == "one" }?["occupied_by_you"] as? Bool, false)
        XCTAssertNil(seenByOther.first { $0["udid"] as? String == "two" }?["occupied_by"])
        let seenByHolder = await rows(holder)
        XCTAssertEqual(seenByHolder.first { $0["udid"] as? String == "one" }?["occupied_by_you"] as? Bool, true)
    }

    func testReleaseDeviceFreesOnlyTheCallersOwnClaim() async throws {
        let claims = makeClaims()
        let session = try TapSession(claimDevice("one"))
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session })
        let holder = MCPCaller(claims: claims, connection: UUID()), other = MCPCaller(claims: claims, connection: UUID())
        _ = await MCPServer.handle(call("tap", ["device": "one", "x": 1, "y": 1]), access: access, caller: holder)

        let otherRelease = await MCPServer.handle(call("release_device", ["device": "one"]), access: access, caller: other)
        XCTAssertFalse(isError(otherRelease))
        XCTAssertEqual(((otherRelease?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["released"] as? Bool, false)
        XCTAssertNotNil(claims.occupants["one"])
        let released = await MCPServer.handle(call("release_device", ["device": "one"]), access: access, caller: holder)
        XCTAssertEqual(((released?["result"] as? [String: Any])?["structuredContent"] as? [String: Any])?["released"] as? Bool, true)
        XCTAssertTrue(claims.occupants.isEmpty)
        let failed4 = isError(await MCPServer.handle(call("tap", ["device": "one", "x": 1, "y": 1]), access: access, caller: other))
        XCTAssertFalse(failed4)
    }

    func testIdleClaimLapsesButNotWhileACallRuns() throws {
        let claims = makeClaims()
        let device = try claimDevice("one")
        let holder = UUID(), other = UUID()
        let longCall = claims.begin(device, for: holder)
        clock.value += 3600
        let shortCall = claims.begin(device, for: other)
        XCTAssertEqual(claims.occupants[device.id]?.holderID, other.uuidString)
        shortCall.end()
        XCTAssertEqual(claims.occupants[device.id]?.holderID, holder.uuidString)
        XCTAssertNil(claims.occupants[device.id]?.expires)
        longCall.end()
        clock.value += 299
        XCTAssertNotNil(claims.occupants[device.id])
        clock.value += 1
        XCTAssertNil(claims.occupants[device.id])
    }

    func testLateCompletionCannotReviveClearedActivity() throws {
        let claims = makeClaims()
        let device = try claimDevice("one")
        let first = UUID(), second = UUID()
        let old = claims.begin(device, for: first)
        let other = claims.begin(device, for: second)
        XCTAssertTrue(claims.release(device.id, for: first))
        let new = claims.begin(device, for: first)
        old.end()
        XCTAssertEqual(claims.occupants[device.id]?.holderID, first.uuidString)
        XCTAssertNil(claims.occupants[device.id]?.expires)
        claims.disconnect(first)
        XCTAssertEqual(claims.occupants[device.id]?.holderID, second.uuidString)
        claims.release(device.id)
        new.end()
        other.end()
        XCTAssertNil(claims.occupants[device.id])
    }

    func testExitedOrOrphanedAgentLosesItsClaim() throws {
        let claims = makeClaims()
        let device = try claimDevice("one")
        let holder = UUID(), other = UUID()
        claims.register(MCPClient(name: "claude-code", processID: 100, parentProcessID: 101), for: holder)
        _ = claims.begin(device, for: holder)
        XCTAssertEqual(claims.occupants[device.id]?.holderID, holder.uuidString)
        alive.value.remove(101) // The agent exited but its bridge lingers.
        XCTAssertNil(claims.occupants["one"])
        claims.begin(device, for: other).end()

        claims.register(MCPClient(name: "claude-code", processID: 200, parentProcessID: 1), for: holder)
        let second = try claimDevice("two")
        _ = claims.begin(second, for: holder)
        XCTAssertNil(claims.occupants["two"], "a bridge reparented to launchd has no agent left")
    }

    func testUserReleaseAndObserverUpdates() throws {
        let claims = makeClaims()
        let updates = Box<[[String: DeviceOccupant]]>([])
        claims.observe { occupants in updates.value.append(occupants) }
        let device = try claimDevice("one")
        let holder = UUID()
        claims.register(MCPClient(name: "claude-code", directory: "/Users/someone/Developer/phone-use"), for: holder)
        claims.begin(device, for: holder).end()
        XCTAssertEqual(updates.value.last?["one"]?.name, "Claude Code")
        XCTAssertEqual(updates.value.last?["one"]?.detail, "phone-use")
        XCTAssertEqual(updates.value.last?["one"]?.brand, MCPClient(name: "claude-code").brand)
        XCTAssertEqual(updates.value.last?["one"]?.expires, clock.value.addingTimeInterval(300))

        claims.release(device.id)
        XCTAssertEqual(updates.value.last, [:])
        claims.begin(device, for: holder).end()
        XCTAssertEqual(claims.occupants[device.id]?.holderID, holder.uuidString)
    }

    func testResumedSimulatorKeepsTheClaimUnderItsNewIdentifier() throws {
        let claims = makeClaims()
        let snapshot = try claimDevice("snapshot:abc"), resumed = try claimDevice("simulator:new")
        let holder = UUID()
        claims.begin(snapshot, for: holder).end(movingTo: resumed.id)
        XCTAssertNil(claims.occupants[snapshot.id])
        XCTAssertNotNil(claims.occupants[resumed.id])
        let other = UUID()
        claims.begin(resumed, for: other).end()
        XCTAssertEqual(claims.occupants[resumed.id]?.holderID, other.uuidString)
    }

    func testAgentMarksFollowClientIdentity() {
        let cases: [(String, DeviceOccupant.Brand.Mark)] = [
            ("claude-code", .claude), ("claude-ai", .claude), ("Codex-MCP-Client", .codex),
            ("cursor", .cursor), ("antigravity-client", .antigravity), ("codebuddy", .codebuddy), ("gemini-cli", .gemini), ("windsurf", .windsurf),
            ("Visual Studio Code", .vscode), ("vscode", .vscode), ("zed", .zed),
            ("T3 Code", .t3), ("opencode", .opencode)
        ]
        for (client, mark) in cases {
            XCTAssertEqual(MCPClient(name: client).brand.mark, mark)
        }
        XCTAssertNil(MCPClient(name: "unknown-client").brand.mark)
    }

    func testClientNames() {
        XCTAssertEqual(MCPClient(name: "claude-code").displayName, "Claude Code")
        XCTAssertEqual(MCPClient(name: "codex-mcp-client").displayName, "Codex")
        XCTAssertEqual(MCPClient(name: "my-agent", title: "My Agent").displayName, "My Agent")
        XCTAssertEqual(MCPClient(name: "my-agent").displayName, "my-agent")
        XCTAssertEqual(MCPClient().displayName, "AI Assistant")
        XCTAssertEqual(MCPClient(name: "claude-code").brand.background, 0xC15F3C)
        let codex = MCPClient(name: "codex-mcp-client").brand
        XCTAssertNotEqual(codex.background, codex.darkBackground, "a monochrome brand inverts in dark mode")
        XCTAssertEqual(MCPClient(name: "my-agent").brand, MCPClient().brand, "unknown agents share the neutral label")
        XCTAssertNil(MCPClient(directory: "/").detail)
        XCTAssertNil(MCPClient(directory: NSHomeDirectory()).detail)
    }
}
