import Foundation

/// Entry point: device list, onboarding actions, and one cached session per device.
public actor DeviceHub {
    public static let shared = DeviceHub()

    private var client: DaemonClient?
    private var sessions: [String: DeviceSession] = [:]

    /// Tests pass a client connected to a stand-in daemon.
    init(daemon client: DaemonClient? = nil) {
        self.client = client
    }

    public func daemon() async throws -> DaemonClient {
        if let client, await client.isConnected {
            return client
        }
        sessions.removeAll()
        let connected = try await DaemonClient.connect()
        client = connected
        return connected
    }

    /// Discovered devices, followed by hibernated simulators when this app keeps snapshots.
    public func devices() async throws -> [DeviceSummary] {
        SimulatorSnapshots.merging(try await daemon().devices())
    }

    /// Read-only. Listing devices must not boot a simulator or open a device session.
    public func lockStatus(for device: DeviceSummary) async -> DeviceLockStatus {
        guard device.isReady else { return DeviceLockStatus(.unknown) }
        if device.isAndroid || device.isSimulator {
            let locked: Bool?
            if device.isAndroid {
                locked = try? await daemon().androidScreenLocked(device.udid)
            } else {
                locked = try? await device.simulatorScreenLocked()
            }
            return DeviceLockStatus(locked.map { $0 ? .locked : .unlocked } ?? .unknown)
        }
        let status = (try? await device.physicalLockStatus()) ?? DeviceLockStatus(.unknown)
        guard status.state == .unknown, let locked = try? await sessions[device.udid]?.physicalScreenLock() else {
            return status
        }
        return DeviceLockStatus(locked ? .locked : .unlocked, passcodeRequired: status.passcodeRequired,
                                unlockedSinceBoot: status.unlockedSinceBoot)
    }

    public func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        try await daemon().deviceUpdates()
    }

    /// The active preview needs only the screen state. An open iOS session can
    /// read SpringBoard directly without launching devicectl on each refresh.
    public func screenLockState(for device: DeviceSummary) async -> DeviceLockStatus.State {
        guard device.isReady else { return .unknown }
        if device.isAndroid || device.isSimulator { return await lockStatus(for: device).state }
        if let locked = try? await sessions[device.udid]?.physicalScreenLock() {
            return locked ? .locked : .unlocked
        }
        return (try? await device.physicalLockStatus().state) ?? .unknown
    }

    /// The lock screen and whether the display is on, for viewers that cover a stale picture
    /// while the display is off. Android reads both at once; other devices report the lock only.
    public func screenState(for device: DeviceSummary) async -> DeviceScreenState {
        guard device.isReady else { return DeviceScreenState(lock: .unknown) }
        guard device.isAndroid else { return DeviceScreenState(lock: await screenLockState(for: device)) }
        guard let state = try? await daemon().androidScreenState(device.udid) else { return DeviceScreenState(lock: .unknown) }
        return DeviceScreenState(lock: state.locked ? .locked : .unlocked, displayOn: state.displayOn)
    }

    /// The screen state when it is cheap enough to read every second: Android with one quick ADB
    /// call, other devices only while their session is open, which reads the lock without
    /// launching a tool. `nil` otherwise, or when nothing could be read.
    public func frequentScreenState(for device: DeviceSummary) async -> DeviceScreenState? {
        guard device.isReady, device.isAndroid || sessions[device.udid] != nil else { return nil }
        let state = await screenState(for: device)
        return state.lock == .unknown && state.displayOn == nil ? nil : state
    }

    /// Resolves `query` against UDID or name; `nil` picks the first ready device.
    public func session(for query: String? = nil) async throws -> DeviceSession {
        let device = try await resolve(query)
        if let session = sessions[device.udid] {
            guard session.hasOutlivedWorker(listedAs: device) else { return session }
            // Reusing it would fail every screenshot and touch, and reconnecting would hand it back.
            Diagnostics.record("device.session.expired", ["device": Diagnostics.deviceID(device.udid),
                                                          "session": device.session])
            if sessions[device.udid] === session { sessions[device.udid] = nil }
            await session.close()
            if let replacement = sessions[device.udid] { return replacement }
        }
        guard device.isReady else {
            throw DeviceHubError.deviceNotReady(L("\(device.name) is not ready (\(device.state.rawValue))"))
        }
        let session = try await DeviceSession.open(device, daemon: daemon())
        sessions[device.udid] = session
        return session
    }

    /// Resolves `query` like `session(for:)` without opening a session.
    public func device(for query: String? = nil, requireUnique: Bool = false) async throws -> DeviceSummary {
        try await resolve(query, requireUnique: requireUnique)
    }

    /// Waits a moment for discovery to list a device that just started, so that the next request
    /// finds it. One that takes longer appears later.
    public func waitUntilReady(_ udid: String, timeout: Duration = .seconds(15)) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let devices = try? await devices(), devices.contains(where: { $0.isReady && $0.hasIdentifier(udid) }) { return }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    public func androidADBPath() async throws -> String {
        try await daemon().androidADBPath()
    }

    public func closeSession(for udid: String) async {
        await sessions.removeValue(forKey: udid)?.close()
    }

    /// Explicit reconnect also clears the daemon's geometry snapshot. Ordinary preview closure
    /// leaves the worker alive because an automation run may still be using it.
    public func resetSession(for udid: String) async throws {
        await closeSession(for: udid)
        try await daemon().closeDevice(udid)
    }

    public func pair(_ udid: String) async throws {
        try await daemon().pair(udid)
    }

    public func revealDeveloperMode(_ udid: String) async throws {
        try await daemon().revealDeveloperMode(udid)
    }

    /// Lets macOS reach the device over Wi-Fi on its own; the device must be on USB.
    public func setSystemWifi(_ udid: String, enabled: Bool) async throws {
        try await daemon().setSystemWifi(udid, enabled: enabled)
    }

    /// Where to reach an iOS device beyond the local network, such as its Tailscale name or
    /// address (`host`, `host:port` or `[v6]:port`); `nil` or an empty string clears it.
    public func setRemoteAddress(_ udid: String, address: String?) async throws {
        try await daemon().setRemoteAddress(udid, address: address)
    }

    public func mountDeveloperImage(_ udid: String) async throws {
        try await daemon().mountDeveloperImage(udid)
    }

    private func resolve(_ query: String?, requireUnique: Bool = false) async throws -> DeviceSummary {
        let devices = try await self.devices()
        let matches: [DeviceSummary]
        if let query, !query.isEmpty {
            let needle = query.lowercased()
            if let exact = devices.first(where: { $0.udid.lowercased() == needle }) { return exact }
            let identifiers = devices.filter { $0.hasIdentifier(query) }
            if identifiers.isEmpty {
                let names = devices.filter { $0.name.lowercased() == needle }
                matches = names.isEmpty ? devices.filter { $0.name.lowercased().contains(needle) } : names
            } else {
                matches = identifiers
            }
        } else {
            let ready = devices.filter(\.isReady)
            matches = ready.isEmpty ? devices.filter(\.isAttached) : ready
        }
        guard let match = matches.first else { throw DeviceHubError.deviceNotFound(query ?? "<any connected device>") }
        guard !requireUnique || matches.count == 1 else {
            throw DeviceHubError.serviceFailed("Multiple devices match. Specify the exact device identifier.")
        }
        return match
    }
}
