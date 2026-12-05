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
        ("claude-code", "Claude Code", .init(background: 0xC15F3C)),
        ("claude-ai", "Claude", .init(background: 0xC15F3C)),
        ("codex", "Codex", .init(background: 0x0D0D0D, darkBackground: 0xF2F2F2, darkForeground: 0x0D0D0D)),
        ("cursor", "Cursor", .init(background: 0x26251E, darkBackground: 0xEDECE6, darkForeground: 0x26251E)),
        ("gemini", "Gemini CLI", .init(background: 0x3D72D9)),
        ("windsurf", "Windsurf", .init(background: 0x34D3A6, foreground: 0x04221B)),
        ("visual studio code", "VS Code", .init(background: 0x0065A9)),
        ("vscode", "VS Code", .init(background: 0x0065A9)),
        ("zed", "Zed", .init(background: 0x084CCF)),
        ("t3", "T3 Code", .init(background: 0x5E5E66)),
        ("opencode", "OpenCode", .init(background: 0x5E5E66)),
    ]

    private var knownAgent: (match: String, name: String, brand: DeviceOccupant.Brand)? {
        let raw = (name ?? "").lowercased()
        return Self.known.first { raw.contains($0.match) }
    }

    /// A readable agent name. Clients identify themselves by package-style names.
    public var displayName: String {
        knownAgent?.name ?? title ?? name ?? "AI 助手"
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

/// Which agent connection uses each device, so concurrent agents do not drive the same one.
///
/// A device is claimed by the first tool call that targets it and stays with that connection.
/// Because a claim that is never released would lock a device for good, it also ends when:
/// - the agent's connection to the app closes (the agent or its bridge exited);
/// - the bridge or the agent process is gone, or the bridge was orphaned to launchd;
/// - the agent made no call on the device for `idleTimeout` and none is still running;
/// - the agent calls `release_device`, or the user releases it in PhoneUse.
public final class MCPDeviceClaims: @unchecked Sendable {
    public static let defaultIdleTimeout: TimeInterval = 300

    public enum Release: Equatable {
        case released, notClaimed
        case claimedByOther(DeviceOccupant)
    }

    private struct Claim {
        let connection: UUID
        let since: Date
        var lastActive: Date
        var inFlight = 0
    }

    public let idleTimeout: TimeInterval
    private let now: @Sendable () -> Date
    private let isAlive: @Sendable (Int32) -> Bool
    private let lock = NSLock()
    private var clients: [UUID: MCPClient] = [:]
    private var claims: [String: Claim] = [:]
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
            claims = claims.filter { $0.value.connection != connection }
        }
    }

    /// Releases a device whoever holds it, for the user.
    public func release(_ deviceID: String) {
        mutate { claims[deviceID] = nil }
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
            guard let claim = claims[deviceID], let occupant = published[deviceID] else { return nil }
            return (occupant, claim.connection == connection)
        }
    }

    /// Claims a device for a call, or throws when another agent holds it. Pair with `end`.
    func begin(_ device: DeviceSummary, for connection: UUID) throws {
        var conflict: DeviceOccupant?
        mutate {
            let time = now()
            if var claim = claims[device.id], claim.connection == connection {
                claim.inFlight += 1
                claim.lastActive = time
                claims[device.id] = claim
            } else if claims[device.id] != nil {
                conflict = occupant(device.id)
            } else {
                claims[device.id] = Claim(connection: connection, since: time, lastActive: time, inFlight: 1)
            }
        }
        if let conflict { throw ToolFailure(message: Self.conflictMessage(device, conflict, idleTimeout: idleTimeout, now: now())) }
    }

    /// Ends a call that `begin` admitted; the idle period starts again from now.
    func end(_ deviceID: String, for connection: UUID) {
        mutate {
            guard var claim = claims[deviceID], claim.connection == connection else { return }
            claim.inFlight = max(0, claim.inFlight - 1)
            claim.lastActive = now()
            claims[deviceID] = claim
        }
    }

    /// Follows a device whose identifier changed, such as a simulator resumed from a snapshot.
    func move(_ deviceID: String, to newID: String, for connection: UUID) {
        mutate {
            guard deviceID != newID, let claim = claims[deviceID], claim.connection == connection,
                  claims[newID] == nil || claims[newID]?.connection == connection else { return }
            claims[deviceID] = nil
            claims[newID] = claim
        }
    }

    func release(_ deviceID: String, for connection: UUID) -> Release {
        var result = Release.notClaimed
        mutate {
            guard let claim = claims[deviceID] else { return }
            if claim.connection == connection {
                claims[deviceID] = nil
                result = .released
            } else if let occupant = occupant(deviceID) {
                result = .claimedByOther(occupant)
            }
        }
        return result
    }

    static func conflictMessage(_ device: DeviceSummary, _ occupant: DeviceOccupant, idleTimeout: TimeInterval, now: Date) -> String {
        let holder = [occupant.name, occupant.detail].compactMap { $0 }.joined(separator: " · ")
        let idle = max(0, Int(now.timeIntervalSince(occupant.lastActive)))
        return "\(device.name) is in use by another agent (\(holder), last action \(idle)s ago). Do not use it: choose a device whose occupied_by is empty in list_devices, or ask the user to release it in PhoneUse. An unused claim lapses after \(Int(idleTimeout / 60)) minutes."
    }

    /// `kill(pid, 0)` succeeds, or fails only for lack of permission, while the process exists.
    public static func processExists(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    // MARK: Private, called with the lock held

    private func occupant(_ deviceID: String) -> DeviceOccupant? {
        guard let claim = claims[deviceID] else { return nil }
        let client = clients[claim.connection] ?? MCPClient()
        return DeviceOccupant(holderID: claim.connection.uuidString, name: client.displayName, detail: client.detail,
                              since: claim.since, lastActive: claim.lastActive,
                              expires: claim.inFlight > 0 ? nil : claim.lastActive.addingTimeInterval(idleTimeout),
                              brand: client.brand)
    }

    private func isStale(_ claim: Claim, at time: Date) -> Bool {
        if let client = clients[claim.connection] {
            if let pid = client.processID, !isAlive(pid) { return true }
            if let parent = client.parentProcessID, parent == 1 || !isAlive(parent) { return true }
        }
        return claim.inFlight == 0 && time.timeIntervalSince(claim.lastActive) >= idleTimeout
    }

    /// Applies a change, drops lapsed claims and tells the observer when the occupants changed.
    private func mutate(_ change: () -> Void = {}) {
        let notify: (([String: DeviceOccupant]) -> Void, [String: DeviceOccupant])? = lock.withLock {
            // Lapsed claims go first, so a change never sees one, and again for what it changed.
            let time = now()
            claims = claims.filter { !isStale($0.value, at: time) }
            change()
            claims = claims.filter { !isStale($0.value, at: time) }
            var current: [String: DeviceOccupant] = [:]
            for id in claims.keys { current[id] = occupant(id) }
            guard current != published else { return nil }
            published = current
            return observer.map { ($0, current) }
        }
        if let (observer, occupants) = notify { observer(occupants) }
    }
}

extension MCPCaller {
    func begin(_ device: DeviceSummary) throws { try claims.begin(device, for: connection) }
    func end(_ device: DeviceSummary) { claims.end(device.id, for: connection) }
}
