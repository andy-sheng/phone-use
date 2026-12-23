import Darwin
import Foundation
import PhoneUseKit

/// The agent behind one `phone-use-mcp` connection, as its bridge reports it right after connecting.
public struct MCPClient: Sendable, Equatable {
    /// JSON-RPC notification the bridge sends first on every connection to the app.
    public static let notification = "notifications/phone-use/client"

    /// `clientInfo` from the agent's `initialize` request.
    public var name: String?
    public var title: String?
    public var version: String?
    /// The bridge process and the process that started it, normally the agent.
    public var processID: Int32?
    public var parentProcessID: Int32?
    /// The bridge's working directory, inherited from the agent: usually the project it works on.
    public var directory: String?

    public init(name: String? = nil, title: String? = nil, version: String? = nil, processID: Int32? = nil,
                parentProcessID: Int32? = nil, directory: String? = nil) {
        self.name = name
        self.title = title
        self.version = version
        self.processID = processID
        self.parentProcessID = parentProcessID
        self.directory = directory
    }

    init(params: [String: Any]) {
        func text(_ key: String) -> String? {
            guard let value = params[key] as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(200))
        }
        func pid(_ key: String) -> Int32? {
            guard let value = params[key] as? NSNumber, let pid = Int32(exactly: value.doubleValue), pid > 0 else { return nil }
            return pid
        }
        self.init(name: text("name"), title: text("title"), version: text("version"),
                  processID: pid("pid"), parentProcessID: pid("parent_pid"), directory: text("directory"))
    }

    var params: [String: Any] {
        var params: [String: Any] = [:]
        params["name"] = name
        params["title"] = title
        params["version"] = version
        params["pid"] = processID.map { Int($0) }
        params["parent_pid"] = parentProcessID.map { Int($0) }
        params["directory"] = directory
        return params
    }

    /// Known agents by a fragment of their `clientInfo.name`, with their brand colors.
    /// Monochrome brands invert in dark appearance so the label stays visible.
    private static let known: [(match: String, name: String, brand: DeviceOccupant.Brand)] = [
        ("claude-code", "Claude Code", .init(background: 0xC15F3C, mark: .claude)),
        ("claude", "Claude", .init(background: 0xC15F3C, mark: .claude)),
        ("codex", "Codex", .init(background: 0x0D0D0D, darkBackground: 0xF2F2F2, darkForeground: 0x0D0D0D, mark: .codex)),
        ("cursor", "Cursor", .init(background: 0x26251E, darkBackground: 0xEDECE6, darkForeground: 0x26251E, mark: .cursor)),
        ("antigravity", "Antigravity", .init(background: 0x121317, darkBackground: 0xF8F9FC, darkForeground: 0x121317, mark: .antigravity)),
        ("codebuddy", "CodeBuddy", .init(background: 0x6C4DFF, mark: .codebuddy)),
        ("gemini", "Gemini CLI", .init(background: 0x3D72D9, mark: .gemini)),
        ("windsurf", "Windsurf", .init(background: 0x34D3A6, foreground: 0x04221B, mark: .windsurf)),
        ("visual studio code", "VS Code", .init(background: 0x0065A9, mark: .vscode)),
        ("vscode", "VS Code", .init(background: 0x0065A9, mark: .vscode)),
        ("zed", "Zed", .init(background: 0x084CCF, mark: .zed)),
        ("t3", "T3 Code", .init(background: 0x5E5E66, mark: .t3)),
        ("opencode", "OpenCode", .init(background: 0x5E5E66, mark: .opencode)),
    ]

    private var knownAgent: (match: String, name: String, brand: DeviceOccupant.Brand)? {
        let raw = (name ?? "").lowercased()
        return Self.known.first { raw.contains($0.match) }
    }

    /// A readable agent name. Clients identify themselves by package-style names.
    public var displayName: String {
        knownAgent?.name ?? title ?? name ?? DeviceOccupant.unknownAgentName
    }

    /// The agent's brand colors; unknown agents get a neutral label.
    public var brand: DeviceOccupant.Brand {
        knownAgent?.brand ?? .init(background: 0x5E5E66)
    }

    /// The project folder, which tells two sessions of the same agent apart.
    public var detail: String? {
        guard let directory else { return nil }
        let url = URL(fileURLWithPath: directory).standardizedFileURL
        guard url.path != "/", url.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path else { return nil }
        return url.lastPathComponent
    }
}

/// Tracks device activity for the UI and list_devices. Calls from different connections can overlap.
public final class MCPDeviceClaims: @unchecked Sendable {
    public static let defaultIdleTimeout: TimeInterval = 300

    struct Call {
        let id: UUID
        let deviceID: String
        let tracker: MCPDeviceClaims

        func end(movingTo newDeviceID: String? = nil) {
            tracker.end(self, movingTo: newDeviceID)
        }
    }

    private struct Activity {
        let id: UUID
        let connection: UUID
        let since: Date
        var lastActive: Date
        var running: Bool
    }

    public let idleTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private let isAlive: @Sendable (Int32) -> Bool
    private let lock = NSLock()
    private var clients: [UUID: MCPClient] = [:]
    // In start order: all running calls, or just the last completed activity while idle.
    private var activities: [String: [Activity]] = [:]
    private var published: [String: DeviceOccupant] = [:]
    private var observer: (@Sendable ([String: DeviceOccupant]) -> Void)?

    public init(idleTimeout: TimeInterval = MCPDeviceClaims.defaultIdleTimeout,
                now: @escaping @Sendable () -> Date = Date.init,
                isAlive: @escaping @Sendable (Int32) -> Bool = MCPDeviceClaims.processExists) {
        self.idleTimeout = idleTimeout
        self.now = now
        self.isAlive = isAlive
    }

    /// Receives every change to the occupants, keyed by device ID, off the main thread.
    public func observe(_ observer: @escaping @Sendable ([String: DeviceOccupant]) -> Void) {
        let current = lock.withLock {
            self.observer = observer
            return published
        }
        observer(current)
    }

    public func register(_ client: MCPClient, for connection: UUID) {
        mutate { clients[connection] = client }
    }

    /// Ends every claim of a connection that closed.
    public func disconnect(_ connection: UUID) {
        mutate {
            clients[connection] = nil
            for id in activities.keys { activities[id]?.removeAll { $0.connection == connection } }
        }
    }

    /// Clears the displayed activity without interrupting device calls.
    public func release(_ deviceID: String) {
        mutate { activities[deviceID] = nil }
    }

    /// Drops lapsed claims. The host calls this periodically so the UI does not show them.
    public func prune() {
        mutate()
    }

    public var occupants: [String: DeviceOccupant] {
        prune()
        return lock.withLock { published }
    }

    /// The current holder of a device and whether it is `connection`.
    func occupant(of deviceID: String, for connection: UUID?) -> (occupant: DeviceOccupant, isCaller: Bool)? {
        prune()
        return lock.withLock {
            published[deviceID].map { ($0, $0.holderID == connection?.uuidString) }
        }
    }

    func begin(_ device: DeviceSummary, for connection: UUID) -> Call {
        let call = Call(id: UUID(), deviceID: device.id, tracker: self)
        mutate {
            let time = now()
            let since = activities[device.id]?.last(where: { $0.connection == connection })?.since ?? time
            activities[device.id]?.removeAll { !$0.running }
            activities[device.id, default: []].append(Activity(id: call.id, connection: connection, since: since,
                                                             lastActive: time, running: true))
        }
        return call
    }

    private func end(_ call: Call, movingTo newDeviceID: String?) {
        mutate {
            guard let index = activities[call.deviceID]?.firstIndex(where: { $0.id == call.id }),
                  var finished = activities[call.deviceID]?.remove(at: index) else { return }
            let destination = newDeviceID ?? call.deviceID
            guard activities[destination]?.last?.running != true else { return }
            finished.running = false
            finished.lastActive = now()
            activities[destination] = [finished]
        }
    }

    @discardableResult
    func release(_ deviceID: String, for connection: UUID) -> Bool {
        var cleared = false
        mutate {
            guard activities[deviceID]?.contains(where: { $0.connection == connection }) == true else { return }
            activities[deviceID]?.removeAll { $0.connection == connection }
            cleared = true
        }
        return cleared
    }

    /// `kill(pid, 0)` succeeds, or fails only for lack of permission, while the process exists.
    public static func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    // MARK: Private, called with the lock held

    private func occupant(_ claim: Activity) -> DeviceOccupant {
        let client = clients[claim.connection] ?? MCPClient()
        return DeviceOccupant(holderID: claim.connection.uuidString, name: client.displayName, detail: client.detail,
                              since: claim.since, lastActive: claim.lastActive,
                              expires: claim.running ? nil : claim.lastActive.addingTimeInterval(idleTimeout),
                              brand: client.brand)
    }

    private func isStale(_ claim: Activity, at time: Date) -> Bool {
        if let client = clients[claim.connection] {
            if let pid = client.processID, !isAlive(pid) { return true }
            if let parent = client.parentProcessID, parent == 1 || !isAlive(parent) { return true }
        }
        return !claim.running && time.timeIntervalSince(claim.lastActive) >= idleTimeout
    }

    private func pruneActivities() {
        let time = now()
        for id in activities.keys {
            activities[id]?.removeAll { isStale($0, at: time) }
            if activities[id]?.isEmpty == true { activities[id] = nil }
        }
    }

    /// Applies a change, drops lapsed claims and tells the observer when the occupants changed.
    private func mutate(_ change: () -> Void = {}) {
        let notify: (([String: DeviceOccupant]) -> Void, [String: DeviceOccupant])? = lock.withLock {
            pruneActivities()
            change()
            pruneActivities()
            let current = activities.compactMapValues { $0.last.map(occupant) }
            guard current != published else { return nil }
            published = current
            return observer.map { ($0, current) }
        }
        if let (observer, occupants) = notify { observer(occupants) }
    }
}

extension MCPCaller {
    func begin(_ device: DeviceSummary) -> MCPDeviceClaims.Call { claims.begin(device, for: connection) }
}
