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
    func press(_ button: HardwareButton, duration: Duration?) async throws {}
    func launchApp(bundleID: String) async throws {}
    func uiTree() async throws -> UITree { throw DeviceHubError.connectionClosed }
    func activate(_ selector: UISelector) async throws {}
    func typeText(_ text: String, target: UISelector?) async throws {}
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

    private func text(_ reply: [String: Any]?) -> String {
        let content = (reply?["result"] as? [String: Any])?["content"] as? [[String: Any]]
        return content?.first?["text"] as? String ?? ""
    }

    func testAnotherAgentIsRefusedUntilTheHolderDisconnects() async throws {
        let claims = makeClaims()
        let session = try TapSession(claimDevice("one"))
        let access = MCPDeviceAccess(devices: { [session.device] }, session: { _ in session })
        let first = MCPCaller(claims: claims, connection: UUID())
        let second = MCPCaller(claims: claims, connection: UUID())
        _ = await MCPServer.handle(hello("claude-code", pid: 100, parent: 101, directory: "/tmp/phone-use"), access: access, caller: first)
        _ = await MCPServer.handle(hello("codex-mcp-client", pid: 200, parent: 201, directory: "/tmp/other"), access: access, caller: second)

        let tap = call("tap", ["device": "one", "x": 1, "y": 1])
        let failed1 = isError(await MCPServer.handle(tap, access: access, caller: first))
        XCTAssertFalse(failed1)
        let refused = await MCPServer.handle(tap, access: access, caller: second)
        XCTAssertTrue(isError(refused))
        XCTAssertTrue(text(refused).contains("Claude Code · phone-use"), text(refused))
        XCTAssertEqual(session.tapCount, 1, "a refused call must not reach the device")
        let again = await MCPServer.handle(tap, access: access, caller: first)
        XCTAssertFalse(isError(again), "the holder keeps using it")

        claims.disconnect(first.connection)
        let failed2 = isError(await MCPServer.handle(tap, access: access, caller: second))
        XCTAssertFalse(failed2)
        XCTAssertEqual(claims.occupants["one"]?.name, "Codex")
        XCTAssertEqual(session.tapCount, 3)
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

        let failed3 = isError(await MCPServer.handle(call("release_device", ["device": "one"]), access: access, caller: other))
        XCTAssertTrue(failed3)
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
        try claims.begin(device, for: holder)
        clock.value += 3600
        XCTAssertThrowsError(try claims.begin(device, for: other), "a long call keeps its claim")
        claims.end(device.id, for: holder)
        clock.value += 299
        XCTAssertThrowsError(try claims.begin(device, for: other))
        clock.value += 1
        XCTAssertNoThrow(try claims.begin(device, for: other), "idle for the full timeout")
    }

    func testExitedOrOrphanedAgentLosesItsClaim() throws {
        let claims = makeClaims()
        let device = try claimDevice("one")
        let holder = UUID(), other = UUID()
        claims.register(MCPClient(name: "claude-code", processID: 100, parentProcessID: 101), for: holder)
        try claims.begin(device, for: holder)
        XCTAssertThrowsError(try claims.begin(device, for: other))
        alive.value.remove(101) // The agent exited but its bridge lingers.
        XCTAssertNil(claims.occupants["one"])
        XCTAssertNoThrow(try claims.begin(device, for: other))

        claims.register(MCPClient(name: "claude-code", processID: 200, parentProcessID: 1), for: holder)
        let second = try claimDevice("two")
        try claims.begin(second, for: holder)
        XCTAssertNil(claims.occupants["two"], "a bridge reparented to launchd has no agent left")
    }

    func testUserReleaseAndObserverUpdates() throws {
        let claims = makeClaims()
        let updates = Box<[[String: DeviceOccupant]]>([])
        claims.observe { occupants in updates.value.append(occupants) }
        let device = try claimDevice("one")
        let holder = UUID()
        claims.register(MCPClient(name: "claude-code", directory: "/Users/someone/Developer/phone-use"), for: holder)
        try claims.begin(device, for: holder)
        claims.end(device.id, for: holder)
        XCTAssertEqual(updates.value.last?["one"]?.name, "Claude Code")
        XCTAssertEqual(updates.value.last?["one"]?.detail, "phone-use")
        XCTAssertEqual(updates.value.last?["one"]?.brand, MCPClient(name: "claude-code").brand)
        XCTAssertEqual(updates.value.last?["one"]?.expires, clock.value.addingTimeInterval(300))

        claims.release(device.id)
        XCTAssertEqual(updates.value.last, [:])
        XCTAssertNoThrow(try claims.begin(device, for: holder), "the holder's next call claims the free device again")
    }

    func testResumedSimulatorKeepsTheClaimUnderItsNewIdentifier() throws {
        let claims = makeClaims()
        let snapshot = try claimDevice("snapshot:abc"), resumed = try claimDevice("simulator:new")
        let holder = UUID()
        try claims.begin(snapshot, for: holder)
        claims.end(snapshot.id, for: holder)
        claims.move(snapshot.id, to: resumed.id, for: holder)
        XCTAssertNil(claims.occupants[snapshot.id])
        XCTAssertNotNil(claims.occupants[resumed.id])
        XCTAssertThrowsError(try claims.begin(resumed, for: UUID()))
    }

    func testClientNames() {
        XCTAssertEqual(MCPClient(name: "claude-code").displayName, "Claude Code")
        XCTAssertEqual(MCPClient(name: "codex-mcp-client").displayName, "Codex")
        XCTAssertEqual(MCPClient(name: "my-agent", title: "My Agent").displayName, "My Agent")
        XCTAssertEqual(MCPClient(name: "my-agent").displayName, "my-agent")
        XCTAssertEqual(MCPClient().displayName, "AI 助手")
        XCTAssertEqual(MCPClient(name: "claude-code").brand.background, 0xC15F3C)
        let codex = MCPClient(name: "codex-mcp-client").brand
        XCTAssertNotEqual(codex.background, codex.darkBackground, "a monochrome brand inverts in dark mode")
        XCTAssertEqual(MCPClient(name: "my-agent").brand, MCPClient().brand, "unknown agents share the neutral label")
        XCTAssertNil(MCPClient(directory: "/").detail)
        XCTAssertNil(MCPClient(directory: NSHomeDirectory()).detail)
    }
}
