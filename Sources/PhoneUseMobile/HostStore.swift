import Foundation
import Network
import PhoneUseRemote
import UIKit

/// A Mac advertising PhoneUse remote access on the local network.
struct NearbyMac: Identifiable, Equatable {
    var id: String { hostID ?? name }
    let name: String
    /// Nil for a Mac whose PhoneUse is too old to pair.
    let hostID: String?
    /// Whether the Mac currently shows a pairing code.
    let pairingOpen: Bool
    let endpoint: NWEndpoint
}

/// Paired Macs, this iPhone's identity, and Macs found nearby. Host details are kept in a file,
/// each host's key in the Keychain (this device only, never synced).
@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var nearby: [NearbyMac] = []
    @Published private(set) var browseError: String?
    let identity: RemoteClientIdentity

    private let keychain = RemoteKeychain()
    private let fileURL: URL
    private var browser: NWBrowser?

    init() {
        let defaults = UserDefaults.standard
        let clientID: String
        if let saved = defaults.string(forKey: "clientID") {
            clientID = saved
        } else {
            clientID = UUID().uuidString.lowercased()
            defaults.set(clientID, forKey: "clientID")
        }
        identity = RemoteClientIdentity(clientID: clientID, clientName: UIDevice.current.name)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        fileURL = support.appendingPathComponent("hosts.json")
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([RemoteHost].self, from: data) {
            hosts = saved
        }
    }

    // MARK: Discovery

    func startBrowsing() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: RemoteTransport.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.update(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .failed(let error):
                    self.browseError = "无法查找附近的 Mac：\(error)"
                    self.stopBrowsing()
                case .waiting(let error):
                    // Usually local network access was denied.
                    self.browseError = "无法查找附近的 Mac（\(error)）。请在“设置 › 隐私与安全性 › 本地网络”中允许 PhoneUse。"
                case .ready:
                    self.browseError = nil
                default: break
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// Starts a fresh browse while keeping the current results. A long-running browser can miss
    /// a Mac that registers its service again after PhoneUse restarts.
    func restartBrowsing() {
        browser?.cancel()
        browser = nil
        startBrowsing()
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
        nearby = []
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        nearby = results.compactMap { result -> NearbyMac? in
            guard case .service(let name, _, _, _) = result.endpoint else { return nil }
            var hostID: String?
            var pairingOpen = false
            if case .bonjour(let txt) = result.metadata {
                hostID = txt[RemoteTransport.hostTXTKey]
                pairingOpen = txt[RemotePairing.txtKey] == "1"
            }
            return NearbyMac(name: name, hostID: hostID, pairingOpen: pairingOpen, endpoint: result.endpoint)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func nearby(for host: RemoteHost) -> NearbyMac? {
        nearby.first { $0.hostID == host.hostID }
    }

    var unpairedNearby: [NearbyMac] {
        nearby.filter { mac in !hosts.contains { $0.hostID == mac.hostID } }
    }

    func host(id: String) -> RemoteHost? {
        hosts.first { $0.hostID == id }
    }

    // MARK: Pairing

    func pair(with mac: NearbyMac, code: String) async throws -> RemoteHost {
        guard let hostID = mac.hostID else { throw RemoteError.rejected("这台 Mac 上的 PhoneUse 版本过旧，请先更新") }
        var (host, key) = try await RemoteClient.pair(code: code, hostID: hostID, identity: identity, endpoints: [mac.endpoint])
        host.enteredAddress = self.host(id: host.hostID)?.enteredAddress
        return try add(host, key: key)
    }

    /// Pairs with whichever Mac answers at an address the user typed, for a Mac that Bonjour does
    /// not reach (another subnet, a VPN, a forwarded port). The address is remembered.
    func pair(address: RemoteAddress, code: String) async throws -> RemoteHost {
        guard let endpoint = RemoteClient.endpoint(address) else {
            throw RemoteError.rejected("请在地址后加上端口，例如 192.168.1.5:52345。端口显示在 Mac 上的 PhoneUse 设置 › iPhone 远程中。")
        }
        var (host, key) = try await RemoteClient.pair(code: code, hostID: nil, identity: identity, endpoints: [endpoint])
        // The Mac's own port follows the Mac when it changes; another port is a forwarded one.
        host.enteredAddress = RemoteAddress(host: address.host, port: address.port == host.port ? nil : address.port)
        return try add(host, key: key)
    }

    private func add(_ host: RemoteHost, key: Data) throws -> RemoteHost {
        try keychain.setKey(key, for: host.hostID)
        hosts.removeAll { $0.hostID == host.hostID }
        hosts.append(host)
        save()
        return host
    }

    func remove(_ host: RemoteHost) {
        try? keychain.removeKey(for: host.hostID)
        hosts.removeAll { $0.hostID == host.hostID }
        save()
    }

    /// Connects over Bonjour when the Mac is nearby, and to the entered and saved addresses (LAN
    /// or VPN) at the same time.
    /// The Mac's current name, port and addresses replace the saved ones, so a changed port still
    /// works over VPN once the iPhone has connected over the local network.
    func connect(to requested: RemoteHost) async throws -> RemoteSession {
        let host = hosts.first { $0.hostID == requested.hostID } ?? requested
        guard let key = try keychain.key(for: host.hostID) else {
            throw RemoteError.rejected("找不到与这台 Mac 的配对信息，请重新配对")
        }
        if nearby(for: host) == nil {
            // Look again briefly: the Mac may have come back since the browser last saw it.
            restartBrowsing()
            for _ in 0..<15 where nearby(for: host) == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let endpoints = RemoteClient.endpoints(port: host.port, addresses: host.addresses, entered: host.enteredAddress,
                                               service: nearby(for: host)?.endpoint)
        let session = try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: endpoints)
        if session.host != host, let index = hosts.firstIndex(where: { $0.hostID == host.hostID }) {
            hosts[index] = session.host
            save()
        }
        return session
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(hosts).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            browseError = "无法保存配对信息：\(error.localizedDescription)"
        }
    }
}
