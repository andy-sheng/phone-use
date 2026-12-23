import Combine
import Foundation
import Network

/// The iPhone side of USB connections. It listens on loopback for the offers a Mac sends through
/// usbmuxd, and turns a claimed offer into a loopback endpoint that `RemoteClient` reaches with
/// TLS as usual.
@MainActor
public final class RemoteUSBListener: ObservableObject {
    /// The Macs this iPhone reaches over USB now, one offer per Mac.
    @Published public private(set) var offers: [RemoteUSBOffer] = []
    /// The port being listened on, once ready.
    @Published public private(set) var port: UInt16?
    /// This iPhone as attached Macs list it among their devices, once one has said so. It stays
    /// after the cable goes: the device is the same.
    @Published public private(set) var thisDeviceID: String?

    /// An idle connection from a Mac and its latest offer.
    private final class Link {
        let connection: RemoteMessageConnection
        var offer: RemoteUSBOffer?
        var claim: CheckedContinuation<Void, Error>?
        var closed = false

        init(_ connection: RemoteMessageConnection) {
            self.connection = connection
        }
    }

    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "cn.andysheng.phoneuse.remote.usb", qos: .userInteractive)
    private var listener: NWListener?
    private var running = false
    private var restart: Task<Void, Never>?
    /// Oldest first. A Mac normally holds one; a second can appear briefly when it reconnects.
    private var links: [Link] = []

    static let refusedMessage = L("the Mac did not accept the USB connection. Check that remote access is on in PhoneUse on the Mac")

    /// `port` 0 lets the system choose, for tests.
    public init(port: UInt16 = RemoteUSB.devicePort) {
        requestedPort = port
    }

    /// Starts listening, or listens again after the system took the socket while the app was in
    /// the background.
    public func start() {
        running = true
        guard listener == nil else { return }
        let parameters = RemoteSocket.tcpParameters()
        // Loopback only: usbmuxd delivers the Mac's connections there, and the network must not.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: requestedPort) ?? .any)
        parameters.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: parameters) else { return scheduleRestart() }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            Task { @MainActor in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready:
                    self.port = listener.port?.rawValue
                case .failed, .waiting:
                    listener.cancel()
                    self.listener = nil
                    self.port = nil
                    self.scheduleRestart()
                default:
                    break
                }
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        running = false
        restart?.cancel()
        restart = nil
        listener?.cancel()
        listener = nil
        port = nil
        for link in links { link.connection.cancel() }
        links = []
        publish()
    }

    private func scheduleRestart() {
        guard running, restart == nil else { return }
        restart = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.restart = nil
            if self.running { self.start() }
        }
    }

    public func offer(for hostID: String) -> RemoteUSBOffer? {
        offers.first { $0.hostID == hostID }
    }

    /// Claims the Mac's idle USB connection and returns a loopback endpoint that leads to the
    /// Mac's TLS listener. Each endpoint takes one connection; ask again for the next session.
    public func tunnel(to hostID: String, timeout: Duration = .seconds(3)) async throws -> NWEndpoint {
        guard let link = links.last(where: { $0.offer?.hostID == hostID }) else {
            throw RemoteError.connectionFailed(L("this Mac is not connected over USB"))
        }
        // Claimed: the Mac offers a fresh connection for the next session.
        remove(link)
        do {
            try await claim(link, timeout: timeout)
            return try await loopbackEndpoint(splicingTo: link.connection.connection)
        } catch RemoteError.closed {
            link.connection.cancel()
            // The Mac hung up instead of answering: its remote access could not take the session.
            throw RemoteError.connectionFailed(Self.refusedMessage)
        } catch {
            link.connection.cancel()
            throw error
        }
    }

    // MARK: Links

    private func accept(_ nwConnection: NWConnection) {
        guard listener != nil else { nwConnection.cancel(); return }
        let link = Link(RemoteMessageConnection(nwConnection, queue: queue, buffered: false))
        links.append(link)
        Task { [weak self] in
            do {
                try await link.connection.start(timeout: .seconds(5))
                while true {
                    guard case .json(let data) = try await link.connection.receive() else {
                        throw RemoteError.protocolViolation(L("binary data on the USB connection"))
                    }
                    switch try RemoteCoding.decode(RemoteUSBMessage.self, from: data) {
                    case .offer(let offer):
                        guard RemotePairing.isIdentifier(offer.hostID) else { throw RemoteError.protocolViolation(L("invalid Mac identifier")) }
                        link.offer = RemoteUSBOffer(hostID: offer.hostID, hostName: String(offer.hostName.prefix(100)),
                                                    hostModel: RemoteMacKind.cleanModel(offer.hostModel),
                                                    pairing: offer.pairing, protocolVersion: offer.protocolVersion)
                        if let id = RemoteUSB.cleanDeviceID(offer.deviceID), id != self?.thisDeviceID {
                            self?.thisDeviceID = id
                        }
                        self?.publish()
                    case .ready:
                        // The Mac's TLS listener follows; the splice reads from here on.
                        link.claim?.resume()
                        link.claim = nil
                        return
                    case .use:
                        throw RemoteError.protocolViolation(L("USB message in the wrong direction"))
                    }
                }
            } catch {
                link.closed = true
                link.claim?.resume(throwing: error)
                link.claim = nil
                link.connection.cancel()
                self?.remove(link)
            }
        }
    }

    private func remove(_ link: Link) {
        links.removeAll { $0 === link }
        publish()
    }

    private func publish() {
        var latest: [String: RemoteUSBOffer] = [:]
        var order: [String] = []
        for offer in links.compactMap(\.offer) {
            if latest[offer.hostID] == nil { order.append(offer.hostID) }
            latest[offer.hostID] = offer
        }
        let next = order.compactMap { latest[$0] }
        if next != offers { offers = next }
    }

    /// Sends `use` and waits for the Mac's `ready`, which the link's reader receives.
    private func claim(_ link: Link, timeout: Duration) async throws {
        let settled = Once(), expired = Once()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            settled.run {
                expired.run {}
                link.connection.cancel()
            }
        }
        defer { timer.cancel() }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !link.closed else { return continuation.resume(throwing: RemoteError.closed) }
                link.claim = continuation
                Task {
                    do { try await link.connection.send(json: RemoteUSBMessage.use) }
                    catch { link.connection.cancel() }
                }
            }
        } catch {
            settled.run {}
            throw expired.hasRun ? RemoteError.timedOut : error
        }
        var won = false
        settled.run { won = true }
        guard won else { throw RemoteError.timedOut }
    }

    /// A one-connection loopback listener whose connection is spliced to `usb`. Nobody
    /// connecting in time closes the USB connection.
    private func loopbackEndpoint(splicingTo usb: NWConnection) async throws -> NWEndpoint {
        let parameters = RemoteSocket.tcpParameters()
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = RemoteSocket.makeQueue()
        let taken = Once()
        listener.newConnectionHandler = { [weak listener] connection in
            var first = false
            taken.run { first = true }
            guard first else { return connection.cancel() }
            listener?.newConnectionHandler = nil
            listener?.cancel()
            connection.start(queue: queue)
            RemoteSplice.start(connection, usb)
        }
        do {
            try await RemoteSocket.start(listener, queue: queue)
        } catch {
            listener.cancel()
            throw RemoteError.connectionFailed(L("the USB channel could not be opened: \(String(describing: error))"))
        }
        guard let port = listener.port else {
            listener.cancel()
            throw RemoteError.connectionFailed(L("the USB channel could not be opened"))
        }
        queue.asyncAfter(deadline: .now() + 15) {
            taken.run {
                listener.newConnectionHandler = nil
                listener.cancel()
                usb.cancel()
            }
        }
        return .hostPort(host: .ipv4(.loopback), port: port)
    }
}
