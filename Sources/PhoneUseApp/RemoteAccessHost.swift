import Combine
import Foundation
import IOKit
import PhoneUseKit
import PhoneUseRemote
import SystemConfiguration
import os

/// This Mac's identity and paired iPhones, kept in the support directory. Client keys are
/// readable only by this user; files are used rather than the Keychain so rebuilt, unsigned
/// copies of the app read them without a prompt, as the daemon does for its pair records.
struct RemoteAccessStore {
    struct Host: Codable, Equatable {
        var hostID: String
        /// The port used last, reused while it stays free.
        var port: UInt16?
        /// The port the user chose; nil means automatic.
        var fixedPort: UInt16?
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    private var hostURL: URL { directory.appendingPathComponent("remote-host.json") }
    private var clientsURL: URL { directory.appendingPathComponent("remote-clients.json") }

    func loadHost() -> Host {
        if let host = savedHost() { return host }
        let host = Host(hostID: UUID().uuidString.lowercased())
        try? save(host)
        return host
    }

    /// The saved host, without creating one.
    func savedHost() -> Host? {
        guard let data = try? Data(contentsOf: hostURL) else { return nil }
        return try? JSONDecoder().decode(Host.self, from: data)
    }

    func save(_ host: Host) throws {
        try write(JSONEncoder().encode(host), to: hostURL)
    }

    func loadClients() -> [RemoteClientRecord] {
        guard let data = try? Data(contentsOf: clientsURL) else { return [] }
        return (try? Self.decoder.decode([RemoteClientRecord].self, from: data)) ?? []
    }

    func save(_ clients: [RemoteClientRecord]) throws {
        try write(Self.encoder.encode(clients), to: clientsURL)
    }

    private func write(_ data: Data, to url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Lets paired iPhones view and control this Mac's devices. Off until the user turns it on.
/// While on, the app keeps running without a window, so the iPhone can still reach it.
@MainActor
final class RemoteAccessHost: ObservableObject {
    static let enabledKey = "remote.enabled"
    private static let log = Logger(subsystem: "cn.andysheng.phoneuse", category: "remote")

    @Published private(set) var isEnabled: Bool
    /// The running server, for the settings view to observe.
    @Published private(set) var server: RemoteServer?
    @Published private(set) var startError: String?
    /// The port the user chose for listening; nil lets the system pick one.
    @Published private(set) var fixedPort: UInt16?
    @Published private(set) var activity: [RemoteClientActivity] = []
    /// Devices remote clients show, as sidebar occupants.
    var onOccupantsChange: (([String: DeviceOccupant]) -> Void)?

    private let defaults: UserDefaults
    private let prepare: @MainActor () async throws -> Void
    private let makeStore: () -> RemoteAccessStore
    private var gateway: RemoteGateway?
    private var portObservation: AnyCancellable?
    private var since: [String: Date] = [:]
    /// Agents operating devices, which paired iPhones see on their device lists.
    private var agentOccupants: [String: DeviceOccupant] = [:]

    init(defaults: UserDefaults = .standard,
         store: @escaping () -> RemoteAccessStore = {
             RemoteAccessStore(directory: PhoneUseConfiguration.current.supportDirectory.appendingPathComponent("Remote"))
         },
         prepare: @escaping @MainActor () async throws -> Void) {
        self.defaults = defaults
        self.prepare = prepare
        makeStore = store
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        fixedPort = store().savedHost()?.fixedPort
    }

    /// Keeps the app open after its last window closes, and from quitting when idle.
    var keepsAppRunning: Bool { isEnabled }

    func startIfEnabled() {
        if isEnabled { start() }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        defaults.set(enabled, forKey: Self.enabledKey)
        isEnabled = enabled
        if enabled { start() } else { stop() }
    }

    func stop() {
        gateway?.disconnectAll()
        server?.stop()
        portObservation = nil
        gateway = nil
        server = nil
        startError = nil
        activityChanged([])
    }

    /// Listens on `port` from now on, or on a port the system picks with nil. A port that cannot
    /// be used throws and changes nothing.
    func setFixedPort(_ port: UInt16?) async throws {
        if let port, !RemoteServer.portRange.contains(port) {
            throw RemoteError.rejected(L("The port must be between \(String(RemoteServer.portRange.lowerBound)) and \(String(RemoteServer.portRange.upperBound))"))
        }
        guard port != fixedPort else { return }
        if let server {
            let previous = server.fixedPort
            let wasRunning = server.isRunning
            try await server.setFixedPort(port)
            if !wasRunning {
                // Starting failed before, perhaps on a busy port: try again with the new one.
                do {
                    try await server.start()
                    startError = nil
                } catch {
                    try? await server.setFixedPort(previous)
                    throw error
                }
            }
        }
        let store = makeStore()
        var host = store.loadHost()
        host.fixedPort = port
        try store.save(host)
        fixedPort = port
    }

    /// Opens a pairing window on the running server and returns its code.
    func openPairing() async throws -> String {
        guard let server else { throw RemoteError.rejected(L("Remote access is off")) }
        return try await server.openPairingWindow()
    }

    /// Hands a device back to the Mac: remote clients stop showing it.
    func closeDevice(_ deviceID: String) {
        gateway?.closeDevice(deviceID, reason: L("Remote viewing of this device was ended on the Mac"))
    }

    /// Shows paired iPhones which agent operates each device, keyed by device ID.
    func setAgentOccupants(_ occupants: [String: DeviceOccupant]) {
        agentOccupants = occupants
        gateway?.setOccupants(occupants)
    }

    func owns(_ deviceID: String) -> Bool {
        activity.contains { $0.deviceID == deviceID }
    }

    private func start() {
        guard server == nil else { return }
        let store = makeStore()
        let host = store.loadHost()
        fixedPort = host.fixedPort
        // iPhones attached by cable reach the server through usbmuxd as well as the network.
        let server = RemoteServer(hostID: host.hostID, hostName: Self.computerName(), hostModel: Self.hardwareModel(),
                                  clients: store.loadClients(), preferredPort: host.port, fixedPort: host.fixedPort,
                                  usb: USBMuxDeviceSource())
        server.onClientsChange = { clients in
            do { try store.save(clients) }
            catch { Self.log.error("Saving paired iPhones failed: \(String(describing: error), privacy: .public)") }
        }
        let gateway = RemoteGateway(server: server, prepare: prepare)
        gateway.onActivityChange = { [weak self] in self?.activityChanged($0) }
        gateway.setOccupants(agentOccupants)
        // Reusing the port lets a paired iPhone reconnect straight away, without Bonjour.
        portObservation = server.$port.sink { port in
            var host = store.loadHost()
            guard let port, port != host.port else { return }
            host.port = port
            try? store.save(host)
        }
        self.server = server
        self.gateway = gateway
        startError = nil
        Task {
            do {
                try await server.start()
                Self.log.notice("Serving iPhone clients on port \(server.port ?? 0, privacy: .public)")
            } catch {
                guard self.server === server else { return }
                startError = String(describing: error)
                Self.log.error("Remote access unavailable: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func activityChanged(_ activity: [RemoteClientActivity]) {
        self.activity = activity
        let now = Date()
        var occupants: [String: DeviceOccupant] = [:]
        var showing: Set<String> = []
        for client in activity {
            for deviceID in client.deviceIDs where occupants[deviceID] == nil {
                let key = "\(client.clientID)|\(deviceID)"
                showing.insert(key)
                let started = since[key] ?? now
                since[key] = started
                occupants[deviceID] = DeviceOccupant(holderID: "remote:\(client.clientID)", name: client.clientName,
                                                     detail: L("Controlled remotely from iPhone or iPad"), since: started, lastActive: now)
            }
        }
        since = since.filter { showing.contains($0.key) }
        onOccupantsChange?(occupants)
    }

    private static func computerName() -> String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }

    /// The marketing name on Apple silicon ("MacBook Pro (14-inch, 2023)"), whose model
    /// identifiers ("Mac15,3") no longer name the product line; the identifier on Intel Macs
    /// ("MacBookPro16,1"). The iPhone shows the matching icon.
    static func hardwareModel() -> String? {
        let product = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if product != IO_OBJECT_NULL {
            defer { IOObjectRelease(product) }
            if let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data,
               let name = RemoteMacKind.cleanModel(String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)) {
                return name
            }
        }
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return RemoteMacKind.cleanModel(String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self))
    }
}
