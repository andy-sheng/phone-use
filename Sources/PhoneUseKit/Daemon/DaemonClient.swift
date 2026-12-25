import CoreGraphics
import Foundation

/// JSON-RPC client for the daemon's Unix socket (newline-delimited JSON).
public actor DaemonClient {
    public struct OpenedDevice: Decodable, Sendable {
        public let udid: String
        public let productVersion: String?
        public let services: [String]
        public let display: DisplayInfo?
    }

    struct Port: Decodable {
        let port: UInt16
    }

    struct Devices: Decodable {
        let devices: [DeviceSummary]
    }

    struct Mirror: Decodable {
        let port: UInt16
        let path: String
    }

    private let diagnosticID = UUID().uuidString
    private let stream: ByteStream
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var subscribers: [UUID: AsyncStream<[DeviceSummary]>.Continuation] = [:]
    private var failure: Error?

    public static func connect(socket: String = PhoneUseConfiguration.current.socketPath) async throws -> DaemonClient {
        let client = DaemonClient(socket: socket)
        do {
            try await client.stream.open(timeout: .seconds(2))
        } catch {
            throw DeviceHubError.daemonUnavailable("\(error)")
        }
        await client.startReading()
        return client
    }

    /// Whether a daemon answers on `socket` right now.
    public static func isReachable(socket: String = PhoneUseConfiguration.current.socketPath) async -> Bool {
        let stream = ByteStream(unixSocket: socket)
        defer { stream.close() }
        do {
            try await stream.open(timeout: .seconds(1))
            return true
        } catch {
            return false
        }
    }

    private init(socket: String) {
        stream = ByteStream(unixSocket: socket)
    }

    public var isConnected: Bool { failure == nil }

    public func close() {
        fail(DeviceHubError.connectionClosed)
    }

    // MARK: Methods

    public func devices() async throws -> [DeviceSummary] {
        try await call("listDevices", as: Devices.self).devices
    }

    /// Current devices first, then every change.
    public func deviceUpdates() async throws -> AsyncStream<[DeviceSummary]> {
        let (updates, continuation) = AsyncStream<[DeviceSummary]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        subscribers[token] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(token) }
        }
        let current = try await call("subscribe", as: Devices.self).devices
        continuation.yield(current)
        return updates
    }

    /// Reads the current Android user's identity without opening a preview or input session.
    func androidUnlockIdentity(_ udid: String) async throws -> String {
        struct Reply: Decodable { let identity: String }
        return try await call("androidUnlockIdentity", ["udid": udid], as: Reply.self).identity
    }

    func androidScreenLocked(_ udid: String) async throws -> Bool {
        try await androidScreenState(udid).locked
    }

    /// The keyguard and, when Android reports it, whether the display is on, from one read.
    func androidScreenState(_ udid: String) async throws -> (locked: Bool, displayOn: Bool?) {
        struct Status: Decodable { let locked: Bool; let displayOn: Bool? }
        let status = try await call("androidLockState", ["udid": udid], as: Status.self)
        return (status.locked, status.displayOn)
    }

    /// The adb executable the daemon uses. Anything else that drives Android devices must use it
    /// too, or the adb servers of two versions keep restarting each other.
    public func androidADBPath() async throws -> String {
        struct Tools: Decodable { let adb: String }
        return try await call("androidTools", as: Tools.self).adb
    }

    public func pair(_ udid: String) async throws {
        try await callIgnoringResult("pair", ["udid": udid])
    }

    func deviceRenamed(_ udid: String, name: String) async throws {
        try await callIgnoringResult("deviceRenamed", ["udid": udid, "name": name])
    }

    public func startWirelessPairing() async throws -> WirelessPairingStatus {
        try await call("startWirelessPairing", as: WirelessPairingStatus.self)
    }

    public func wirelessPairingStatus(_ sessionID: String) async throws -> WirelessPairingStatus {
        try await call("wirelessPairingStatus", ["sessionID": sessionID], as: WirelessPairingStatus.self)
    }

    public func pairNearbyDevice(_ deviceID: String, sessionID: String) async throws {
        try await callIgnoringResult("pairNearbyDevice", ["sessionID": sessionID, "deviceID": deviceID])
    }

    public func stopWirelessPairing(_ sessionID: String) async throws {
        try await callIgnoringResult("stopWirelessPairing", ["sessionID": sessionID])
    }

    public func setSystemWifi(_ udid: String, enabled: Bool) async throws {
        try await callIgnoringResult("setSystemWifi", ["udid": udid, "enabled": enabled])
    }

    public func setRemoteAddress(_ udid: String, address: String?) async throws {
        try await callIgnoringResult("setRemoteAddress", ["udid": udid, "address": address ?? NSNull()])
    }

    public func revealDeveloperMode(_ udid: String) async throws {
        try await callIgnoringResult("revealDeveloperMode", ["udid": udid])
    }

    public func mountDeveloperImage(_ udid: String) async throws {
        try await callIgnoringResult("mountDeveloperImage", ["udid": udid])
    }

    func installApp(_ udid: String, from file: URL) async throws {
        try await callIgnoringResult("installApp", ["udid": udid, "path": file.path])
    }

    public func openDevice(_ udid: String) async throws -> OpenedDevice {
        try await call("openDevice", ["udid": udid], as: OpenedDevice.self)
    }

    public func closeDevice(_ udid: String) async throws {
        try await callIgnoringResult("closeDevice", ["udid": udid])
    }

    public enum AccessibilityCheck: String, CaseIterable, Sendable {
        case contrast, hitRegion = "hit_region", description, elementDetection = "element_detection"
        case traits, textClipped = "text_clipped", dynamicText = "dynamic_text"
    }

    public enum AccessibilityRequest: Sendable {
        case inspect(backward: Bool, limit: Int, includeValue: Bool = false, includeSpoken: Bool = false)
        case audit(checks: [AccessibilityCheck]?)
        case navigate(action: String, normalizedPoint: CGPoint? = nil, elementAction: String? = nil,
                      highlight: Bool? = nil, includeValue: Bool? = nil, includeSpoken: Bool? = nil,
                      settleSeconds: Double? = nil)
        case observeEvents(action: String, waitSeconds: Double? = nil, includeValue: Bool = true, includeSpoken: Bool = true)
    }

    /// Explicit tests only. Focus traversal can scroll and native audits can resize text.
    public func accessibilityTest(_ udid: String, _ request: AccessibilityRequest) async throws -> Data {
        switch request {
        case .inspect(let backward, let limit, let includeValue, let includeSpoken):
            var params: [String: Any] = ["udid": udid, "limit": limit,
                                         "direction": backward ? "backward" : "forward"]
            if includeValue { params["include_value"] = true }
            if includeSpoken { params["include_spoken"] = true }
            return try await rawCall("inspectAccessibility", params)
        case .audit(let checks):
            var params: [String: Any] = ["udid": udid]
            if let checks { params["checks"] = checks.map(\.rawValue) }
            return try await rawCall("auditAccessibility", params)
        case .navigate(let action, let point, let elementAction, let highlight, let includeValue, let includeSpoken, let settleSeconds):
            var params: [String: Any] = ["udid": udid, "action": action]
            if let point {
                params["x"] = Double(point.x)
                params["y"] = Double(point.y)
            }
            if let elementAction { params["element_action"] = elementAction }
            if let highlight { params["highlight"] = highlight }
            if let includeValue { params["include_value"] = includeValue }
            if let includeSpoken { params["include_spoken"] = includeSpoken }
            if let settleSeconds { params["settle_seconds"] = settleSeconds }
            return try await rawCall("navigateAccessibility", params)
        case .observeEvents(let action, let waitSeconds, let includeValue, let includeSpoken):
            var params: [String: Any] = ["udid": udid, "action": action,
                                         "include_value": includeValue, "include_spoken": includeSpoken]
            if let waitSeconds { params["wait_seconds"] = waitSeconds }
            return try await rawCall("observeAccessibilityEvents", params)
        }
    }

    public enum WebInspectorRequest: Sendable {
        case list
        case frontend(page: String, chrome: Bool = false)
        case attach(page: String, client: String = "mcp")
        case catalog(domain: String?)
        case command(session: String, method: String, parameters: Data, target: String? = nil)
        case events(session: String, after: Int, domain: String?)
        case data(session: String, id: String, offset: Int)
        case logs(session: String, after: Int)
        case evaluate(session: String, expression: String)
        case detach(session: String)
    }

    public func webInspector(_ udid: String, _ request: WebInspectorRequest) async throws -> Data {
        var params: [String: Any]
        switch request {
        case .list: params = ["action": "list"]
        case .frontend(let page, let chrome):
            params = ["action": "frontend", "page_id": page, "engine": chrome ? "chrome" : "webkit"]
        case .attach(let page, let client): params = ["action": "attach", "page_id": page, "client": client]
        case .catalog(let domain):
            params = ["action": "catalog"]
            params["domain"] = domain
        case .command(let session, let method, let parameters, let target):
            params = ["action": "send", "method": method, "session_id": session,
                      "params": try JSONSerialization.jsonObject(with: parameters)]
            params["target"] = target
        case .events(let session, let after, let domain):
            params = ["action": "events", "session_id": session, "after": after]
            params["domain"] = domain
        case .data(let session, let id, let offset):
            params = ["action": "data", "session_id": session, "data_id": id, "offset": offset]
        case .logs(let session, let after): params = ["action": "logs", "session_id": session, "after": after]
        case .evaluate(let session, let expression):
            params = ["action": "evaluate", "session_id": session, "expression": expression]
        case .detach(let session): params = ["action": "detach", "session_id": session]
        }
        params["udid"] = udid
        return try await rawCall("webInspector", params)
    }

    /// Android actions are sent once. A failed reply must never replay a gesture or launch.
    public func androidCommand(_ udid: String, action: String, params: [String: String] = [:]) async throws -> Data {
        var payload = params
        payload["udid"] = udid
        payload["action"] = action
        return try await rawCall("androidCommand", payload)
    }

    func openService(_ udid: String, service: String) async throws -> UInt16 {
        try await call("openService", ["udid": udid, "service": service], as: Port.self).port
    }

    /// Starts (or joins) the device's mirror stream and returns its HTTP URL.
    public func startMirror(_ udid: String, displayID: Int? = nil) async throws -> URL {
        var params: [String: Any] = ["udid": udid]
        if let displayID { params["displayID"] = displayID }
        let mirror = try await call("startMirror", params, as: Mirror.self)
        return URL(string: "http://127.0.0.1:\(mirror.port)\(mirror.path)")!
    }

    public func stopMirror(_ udid: String) async throws {
        try await callIgnoringResult("stopMirror", ["udid": udid])
    }

    static func withClient<T>(_ body: (DaemonClient) async throws -> T) async throws -> T {
        let client = try await connect()
        do {
            let result = try await body(client)
            await client.close()
            return result
        } catch {
            await client.close()
            throw error
        }
    }

    func androidSandboxApps(_ udid: String) async throws -> [SandboxApp] {
        try await call("androidSandboxApps", ["udid": udid], as: [SandboxApp].self)
    }

    func androidSandboxFiles(_ udid: String, package: String, directory: String) async throws -> [SandboxFile] {
        try await call("androidSandboxList", ["udid": udid, "bundleID": package, "path": directory], as: [SandboxFile].self)
    }

    struct AndroidFileChunk: Decodable {
        let data: Data
        let user: String
    }

    func androidSandboxRead(_ udid: String, package: String, path: String, offset: Int64,
                            size: Int, user: String?) async throws -> AndroidFileChunk {
        var params: [String: Any] = ["udid": udid, "bundleID": package, "path": path, "offset": offset, "size": size]
        if let user { params["user"] = user }
        return try await call("androidSandboxRead", params, as: AndroidFileChunk.self)
    }

    public func mountSandbox(_ udid: String, bundleID: String, label: String) async throws -> SandboxMount {
        try await call("mountSandbox", ["udid": udid, "bundleID": bundleID, "label": label], as: SandboxMount.self)
    }

    public func appIcon(_ udid: String, bundleID: String, version: String = "") async throws -> Data? {
        struct Reply: Decodable { let png: String? }
        let reply = try await call("appIcon", ["udid": udid, "bundleID": bundleID, "version": version], as: Reply.self)
        return reply.png.flatMap { Data(base64Encoded: $0) }
    }

    public func sandboxMounts(_ udid: String) async throws -> [SandboxMount] {
        struct Reply: Decodable { let mounts: [SandboxMount] }
        return try await call("sandboxMounts", ["udid": udid], as: Reply.self).mounts
    }

    public func unmountSandbox(_ udid: String, token: String) async throws {
        try await callIgnoringResult("unmountSandbox", ["udid": udid, "token": token])
    }

    /// The foreground interface orientation reported by SpringBoard, not the physical pose.
    func iosInterfaceOrientation(_ udid: String) async throws -> DeviceOrientation {
        struct Reply: Decodable { let orientation: String }
        let reply = try await call("interfaceOrientation", ["udid": udid], as: Reply.self)
        guard let orientation = DeviceOrientation(rawValue: reply.orientation) else {
            throw DeviceHubError.serviceFailed("Unknown interface orientation \(reply.orientation)")
        }
        return orientation
    }

    func iosUITree(_ udid: String) async throws -> UITree {
        try await call("describeUI", ["udid": udid], as: UITree.self)
    }

    /// The general pasteboard, read over the device tunnel.
    func iosPasteboard(_ udid: String) async throws -> DeviceClipboard {
        try await call("readPasteboard", ["udid": udid], as: DeviceClipboard.self)
    }

    /// Replaces the general pasteboard over the device tunnel and checks what arrived.
    func setIOSPasteboard(_ udid: String, items: [DeviceClipboard.Item]) async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try await Self.withPrivateFile(encoder.encode(items)) {
            try await callIgnoringResult("writePasteboard", ["udid": udid, "file": $0])
        }
    }

    /// Hands the daemon content that is too long for a request, whose line holds at most 64 KB.
    static func withPrivateFile(_ data: Data, _ body: (_ path: String) async throws -> Void) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("phoneusekit-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        defer { try? FileManager.default.removeItem(at: file) }
        try await body(file.path)
    }

    func iosKeystrokes(_ udid: String, keys: [DeviceKeystroke]) async throws {
        let payload = String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
        try await callIgnoringResult("keyboardInput", ["udid": udid, "keys": payload])
    }

    /// One RPC holds the tree and its live element handle on the same DTX connection. With `paste`,
    /// the worker presses Command-V before typing `text`.
    /// `clipboard` is staged on the device pasteboard and pasted; `text` then holds only the keys
    /// pressed after it.
    func iosUIAction(_ udid: String, selector: UISelector?, text: String? = nil, clipboard: String? = nil) async throws {
        var params = ["udid": udid]
        if let selector {
            let fields = ["id": selector.id, "label": selector.label, "label_contains": selector.labelContains,
                          "element_type": selector.elementType].compactMapValues { $0 }
            params["selector"] = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
        }
        if let text { params["text"] = text }
        if let clipboard { params["clipboard"] = clipboard }
        try await callIgnoringResult(text == nil && clipboard == nil ? "activateUI" : "typeText", params)
    }

    func networkCondition(_ method: String, udid: String, profile: String?) async throws -> DeviceNetworkCondition {
        var params = ["udid": udid]
        params["profile"] = profile
        return try await call(method, params, as: DeviceNetworkCondition.self)
    }

    func trafficCapture(udid: String, action: String, after cursor: Int) async throws -> DeviceTrafficSnapshot {
        try await call("trafficCapture", ["udid": udid, "action": action, "after": cursor], as: DeviceTrafficSnapshot.self)
    }

    /// One performance sample of an Android device or a physical iPhone or iPad.
    func devicePerformance(_ udid: String) async throws -> DevicePerformance {
        try await call("devicePerformance", ["udid": udid], as: DevicePerformance.self)
    }

    func crashReports(_ udid: String, process: String?, kind: DeviceCrashReport.Kind?, limit: Int) async throws -> DeviceCrashReportList {
        var params: [String: Any] = ["udid": udid, "action": "list", "limit": limit]
        params["process"] = process
        params["kind"] = kind?.rawValue
        return try await call("crashReports", params, as: DeviceCrashReportList.self)
    }

    func crashReport(_ udid: String, id: String) async throws -> DeviceCrashReportText {
        try await call("crashReports", ["udid": udid, "action": "read", "id": id], as: DeviceCrashReportText.self)
    }

    func saveCrashReport(_ udid: String, id: String, to destination: URL) async throws {
        try await callIgnoringResult("crashReports", ["udid": udid, "action": "save", "id": id, "path": destination.path])
    }

    func startLogs(_ udid: String, process: String?, level: DeviceLogLevel?) async throws -> DeviceLogSession {
        var params: [String: Any] = ["udid": udid, "action": "start"]
        params["process"] = process
        params["level"] = level?.rawValue
        return try await call("deviceLogs", params, as: DeviceLogSession.self)
    }

    func readLogs(_ udid: String, sessionID: String, _ query: DeviceLogQuery) async throws -> DeviceLogPage {
        var params: [String: Any] = ["udid": udid, "action": "read", "sessionID": sessionID,
                                     "after": query.after, "limit": query.limit]
        params["contains"] = query.contains
        params["level"] = query.level?.rawValue
        return try await call("deviceLogs", params, as: DeviceLogPage.self)
    }

    func stopLogs(_ udid: String, sessionID: String) async throws {
        try await callIgnoringResult("deviceLogs", ["udid": udid, "action": "stop", "sessionID": sessionID])
    }

    /// The device's accessibility audit settings, such as `REDUCE_MOTION` or `DYNAMIC_TYPE`.
    func accessibilitySettings(_ udid: String) async throws -> [String: Any] {
        try Self.settings(in: await rawCall("accessibilitySettings", ["udid": udid]))
    }

    /// Updates one accessibility audit setting and returns all of them as the device now reports.
    func setAccessibilitySetting(_ udid: String, name: String, value: Any) async throws -> [String: Any] {
        let encoded = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
        return try Self.settings(in: await rawCall("setAccessibilitySetting", [
            "udid": udid, "name": name, "value": String(decoding: encoded, as: UTF8.self),
        ]))
    }

    /// Simulates the device's location until cleared or the device closes.
    func simulateLocation(_ udid: String, latitude: Double, longitude: Double) async throws {
        try await callIgnoringResult("simulateLocation", ["udid": udid, "latitude": String(latitude),
                                                          "longitude": String(longitude)])
    }

    func clearLocation(_ udid: String) async throws {
        try await callIgnoringResult("clearLocation", ["udid": udid])
    }

    private static func settings(in data: Data) throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let settings = result["settings"] as? [String: Any] else {
            throw DeviceHubError.serviceFailed(L("The daemon returned no accessibility settings"))
        }
        return settings
    }

    /// The daemon issues `secrets.token_urlsafe` tokens; the consumer writes one back as a line.
    private static let videoTokenBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    public func startAndroidVideo(_ udid: String) async throws -> AndroidVideoEndpoint {
        try await startAndroidRelay("startAndroidVideo", udid: udid)
    }

    public func stopAndroidVideo(_ udid: String, token: String) async throws {
        try await callIgnoringResult("stopAndroidVideo", ["udid": udid, "token": token])
    }

    /// An AAC relay of the device's sound (Android 11+), on the same terms as video.
    public func startAndroidAudio(_ udid: String) async throws -> AndroidVideoEndpoint {
        try await startAndroidRelay("startAndroidAudio", udid: udid)
    }

    public func stopAndroidAudio(_ udid: String, token: String) async throws {
        try await callIgnoringResult("stopAndroidAudio", ["udid": udid, "token": token])
    }

    private func startAndroidRelay(_ method: String, udid: String) async throws -> AndroidVideoEndpoint {
        let endpoint = try await call(method, ["udid": udid], as: AndroidVideoEndpoint.self)
        let token = endpoint.token.utf8
        guard endpoint.port != 0, (16...128).contains(token.count),
              token.allSatisfy(Self.videoTokenBytes.contains) else {
            throw DeviceHubError.serviceFailed(L("Android video returned an invalid endpoint"))
        }
        return endpoint
    }

    // MARK: Transport

    /// Methods called on a timer; diagnostics keep only their failures.
    static let polledMethods: Set<String> = ["interfaceOrientation", "devicePerformance"]

    private func callIgnoringResult(_ method: String, _ params: [String: Any]) async throws {
        _ = try await rawCall(method, params)
    }

    private func call<T: Decodable>(_ method: String, _ params: [String: Any] = [:], as type: T.Type) async throws -> T {
        let data = try await rawCall(method, params)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func rawCall(_ method: String, _ params: [String: Any]) async throws -> Data {
        if let failure { throw DeviceHubError.daemonUnavailable("\(failure)") }
        let id = nextID
        nextID += 1
        var line = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        line.append(0x0A)
        // The preview polls the interface orientation every second; logging each success filled
        // the diagnostics log within hours and rotated out the device and channel history.
        return try await Diagnostics.operation("daemon.rpc", ["client": diagnosticID, "request": String(id), "method": method],
                                               recordsSuccess: !Self.polledMethods.contains(method)) {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
                Task {
                    do {
                        try await stream.write(line)
                    } catch {
                        self.fail(error)
                    }
                }
            }
        }
    }

    private func startReading() {
        Task { await readLoop() }
    }

    private func readLoop() async {
        do {
            while true {
                let line = try await stream.readLine()
                guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                if let id = message["id"] as? Int, let continuation = pending.removeValue(forKey: id) {
                    if let error = message["error"] as? [String: Any] {
                        continuation.resume(throwing: DeviceHubError.daemon(
                            code: error["code"] as? String ?? "internal",
                            message: error["message"] as? String ?? "Daemon request failed"))
                    } else {
                        let result = message["result"] ?? [String: Any]()
                        continuation.resume(returning: (try? JSONSerialization.data(withJSONObject: result)) ?? Data("{}".utf8))
                    }
                } else if message["method"] as? String == "devicesChanged",
                          let params = message["params"],
                          let data = try? JSONSerialization.data(withJSONObject: params),
                          let devices = try? JSONDecoder().decode(Devices.self, from: data) {
                    for subscriber in subscribers.values { subscriber.yield(devices.devices) }
                }
            }
        } catch {
            fail(error)
        }
    }

    private func removeSubscriber(_ token: UUID) {
        subscribers[token] = nil
    }

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        stream.close()
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(throwing: DeviceHubError.daemonUnavailable("\(error)"))
        }
        for subscriber in subscribers.values { subscriber.finish() }
        subscribers.removeAll()
    }
}
