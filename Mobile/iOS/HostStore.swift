import Combine
import Foundation
import Network
import PhoneUseRemote
import UIKit

/// A Mac with PhoneUse remote access on the local network or at the other end of a USB cable.
struct NearbyMac: Identifiable, Equatable {
    var id: String { hostID ?? name }
    var name: String
    /// Nil for a Mac whose PhoneUse is too old to pair.
    let hostID: String?
    /// The Mac's model (see `RemoteMacKind`); nil from older Macs.
    var model: String?
    /// Whether the Mac currently shows a pairing code.
    var pairingOpen: Bool
    /// The Bonjour service; nil for a Mac reached only by cable.
    var endpoint: NWEndpoint?
    /// Whether the Mac is attached by USB, which connections then prefer.
    var overUSB = false

    var kind: RemoteMacKind? { RemoteMacKind(model: model, name: name) }
}

/// Paired Macs, this iPhone's identity, and Macs found nearby over Bonjour or USB. Host details
/// are kept in a file, each host's key in the Keychain (this device only, never synced).
@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [RemoteHost] = []
    @Published private(set) var nearby: [NearbyMac] = []
    @Published private(set) var browseError: String?
    @Published private(set) var saveError: String?
    let identity: RemoteClientIdentity

    private let keychain = RemoteKeychain()
    private let fileURL: URL
    private var browser: NWBrowser?
    private var bonjour: [NearbyMac] = []
    private let usb = RemoteUSBListener()
    private var usbOffers: [RemoteUSBOffer] = []
    private var usbObservation: AnyCancellable?
    private var thisDeviceObservation: AnyCancellable?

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
        usbObservation = usb.$offers.sink { [weak self] offers in
            self?.usbOffers = offers
            self?.refreshNearby()
        }
        thisDeviceObservation = usb.$thisDeviceID.compactMap { $0 }.sink { ThisDevice.remoteID = $0 }
    }

    // MARK: Discovery

    func startBrowsing() {
        // A Mac attached by cable connects to this listener; it needs no local network access.
        usb.start()
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: RemoteTransport.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor in
                guard let self, let browser, browser === self.browser else { return }
                self.update(results)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, browser === self.browser else { return }
                switch state {
                case .failed(let error):
                    self.browseError = L("Cannot look for Macs on the local network. \(error.localizedDescription)")
                    self.stopBrowsing()
                case .waiting:
                    self.browseError = L("Check the network connection, and allow PhoneUse to access the local network in Settings. You can also connect with a USB cable.")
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
        browseError = nil
        startBrowsing()
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
        bonjour = []
        refreshNearby()
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        bonjour = results.compactMap { result -> NearbyMac? in
            guard case .service(let name, _, _, _) = result.endpoint else { return nil }
            var hostID: String?
            var model: String?
            var pairingOpen = false
            if case .bonjour(let txt) = result.metadata {
                hostID = txt[RemoteTransport.hostTXTKey]
                model = RemoteMacKind.cleanModel(txt[RemoteTransport.modelTXTKey])
                pairingOpen = txt[RemotePairing.txtKey] == "1"
            }
            return NearbyMac(name: name, hostID: hostID, model: model, pairingOpen: pairingOpen, endpoint: result.endpoint)
        }
        refreshNearby()
    }

    /// Bonjour results and USB offers, one entry per Mac. The USB offer is the fresher one.
    private func refreshNearby() {
        var merged = bonjour
        for offer in usbOffers {
            if let index = merged.firstIndex(where: { $0.hostID == offer.hostID }) {
                merged[index].overUSB = true
                merged[index].pairingOpen = offer.pairing
                merged[index].model = offer.hostModel ?? merged[index].model
            } else {
                merged.append(NearbyMac(name: offer.hostName, hostID: offer.hostID, model: offer.hostModel,
                                        pairingOpen: offer.pairing, endpoint: nil, overUSB: true))
            }
        }
        merged.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if merged != nearby { nearby = merged }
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
        guard let hostID = mac.hostID else { throw RemoteError.rejected(L("PhoneUse on this Mac is too old. Update it first")) }
        let identity = identity
        var (host, key) = try await preferringUSB(hostID: hostID, network: { [self] in nearby(for: hostID)?.endpoint.map { [$0] } ?? [] }) {
            try await RemoteClient.pair(code: code, hostID: hostID, identity: identity, endpoints: $0)
        }.value
        host.enteredAddress = self.host(id: host.hostID)?.enteredAddress
        return try add(host, key: key)
    }

    /// Pairs with whichever Mac answers at an address the user typed, for a Mac that Bonjour does
    /// not reach (another subnet, a VPN, a forwarded port). The address is remembered.
    func pair(address: RemoteAddress, code: String) async throws -> RemoteHost {
        guard let endpoint = RemoteClient.endpoint(address) else {
            throw RemoteError.rejected(L("Add the port after the address, for example 192.168.1.5:52345. The port is shown on the Mac in PhoneUse Settings › iPhone and iPad."))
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

    /// Connects by cable when the Mac is attached over USB. Otherwise, or when the cable path fails
    /// without the Mac refusing this iPhone, connects over Bonjour when the Mac is nearby and to the
    /// entered and saved addresses (LAN or VPN) at the same time.
    /// The Mac's current name, port and addresses replace the saved ones, so a changed port still
    /// works over VPN once the iPhone has connected over the local network.
    func connect(to requested: RemoteHost) async throws -> (session: RemoteSession, overUSB: Bool) {
        let host = hosts.first { $0.hostID == requested.hostID } ?? requested
        guard let key = try keychain.key(for: host.hostID) else {
            throw RemoteError.rejected(L("The pairing with this Mac was not found. Pair again"))
        }
        let identity = identity
        let (session, overUSB) = try await preferringUSB(hostID: host.hostID, network: { [self] in try await networkEndpoints(for: host) }) {
            try await RemoteClient.connect(to: host, key: key, identity: identity, endpoints: $0)
        }
        if session.host != host, let index = hosts.firstIndex(where: { $0.hostID == host.hostID }) {
            hosts[index] = session.host
            save()
        }
        return (session, overUSB)
    }

    private func networkEndpoints(for host: RemoteHost) async throws -> [NWEndpoint] {
        if nearby(for: host)?.endpoint == nil {
            // Look again briefly: the Mac may have come back since the browser last saw it.
            restartBrowsing()
            for _ in 0..<15 where nearby(for: host)?.endpoint == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        return RemoteClient.endpoints(port: host.port, addresses: host.addresses, entered: host.enteredAddress,
                                      service: nearby(for: host)?.endpoint)
    }

    private func nearby(for hostID: String) -> NearbyMac? {
        nearby.first { $0.hostID == hostID }
    }

    /// Runs `attempt` through the USB cable when the Mac is attached by one, and over the network
    /// otherwise. A cable path that fails without the Mac refusing (the app on the Mac quit, the
    /// cable was pulled) falls back to the network.
    private func preferringUSB<Value>(hostID: String, network: () async throws -> [NWEndpoint],
                                      _ attempt: ([NWEndpoint]) async throws -> Value) async throws -> (value: Value, overUSB: Bool) {
        guard usb.offer(for: hostID) != nil else { return (try await attempt(network()), false) }
        do {
            return (try await attempt([usb.tunnel(to: hostID)]), true)
        } catch let error as RemoteError where error.allowsNetworkFallback {
            let endpoints = try await network()
            guard !endpoints.isEmpty else { throw error }
            return (try await attempt(endpoints), false)
        }
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(hosts).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            saveError = nil
        } catch {
            saveError = L("Cannot save the pairing: \(error.localizedDescription)")
        }
    }
}

private extension RemoteError {
    /// The path failed before the Mac could answer; another path may still reach it. A refusal or
    /// a failed TLS handshake (the Mac no longer knows this iPhone) would be the same everywhere.
    var allowsNetworkFallback: Bool {
        switch self {
        case .closed, .timedOut: true
        case .connectionFailed: !isHandshakeFailure
        case .protocolViolation, .rejected: false
        }
    }
}
