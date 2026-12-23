import Foundation
import Network

/// The Mac side of USB connections. It keeps an offer open to every USB-attached iPhone running
/// the app and splices each offer an iPhone claims to the TLS listener on loopback.
@MainActor
final class RemoteUSBRelay {
    /// Sent to every idle offer connection when it changes, like an updated TXT record, each
    /// telling its iPhone which device it is.
    var offer: RemoteUSBOffer {
        didSet {
            guard offer != oldValue else { return }
            for (deviceID, link) in links { link.outbox.post(json: message(to: deviceID)) }
        }
    }
    /// Called with the serial numbers of the devices that hold an offer, which are the
    /// USB-attached devices running the app.
    var onLinksChange: ((Set<String>) -> Void)?

    private final class Link {
        let connection: RemoteMessageConnection
        let outbox: RemoteOutbox

        init(_ connection: RemoteMessageConnection) {
            self.connection = connection
            outbox = RemoteOutbox(connection: connection)
        }
    }

    private let source: any RemoteUSBDeviceSource
    private let listenerPort: @MainActor () -> UInt16?
    private let retryDelay: Duration
    private var watcher: Task<Void, Never>?
    private var devices: [Int: (serial: String, task: Task<Void, Never>)] = [:]
    private var links: [Int: Link] = [:]
    /// Local ports of the relay's connections into the listener, which tell USB sessions apart.
    private(set) var tunnelPorts: Set<UInt16> = []

    /// `retryDelay` is how often a device without the app (or with the app in the background)
    /// is tried again.
    init(source: any RemoteUSBDeviceSource, offer: RemoteUSBOffer, retryDelay: Duration = .seconds(2),
         listenerPort: @escaping @MainActor () -> UInt16?) {
        self.source = source
        self.offer = offer
        self.retryDelay = retryDelay
        self.listenerPort = listenerPort
    }

    func start() {
        guard watcher == nil else { return }
        watcher = Task { [weak self, source] in
            while !Task.isCancelled {
                do {
                    for try await event in source.events() { self?.handle(event) }
                } catch {}
                // usbmuxd went away or restarted. A new Listen lists every device again.
                guard !Task.isCancelled else { return }
                self?.detachAll()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Ends every offer. Sessions already spliced keep running until either side closes them.
    func stop() {
        watcher?.cancel()
        watcher = nil
        detachAll()
    }

    func isTunnel(_ endpoint: NWEndpoint) -> Bool {
        RemoteSocket.loopbackPort(endpoint).map(tunnelPorts.contains) ?? false
    }

    private func handle(_ event: RemoteUSBDeviceEvent) {
        switch event {
        case let .attached(id, serial):
            guard devices[id] == nil else { return }
            devices[id] = (serial, Task { [weak self] in await self?.serve(deviceID: id) })
        case .detached(let id):
            devices.removeValue(forKey: id)?.task.cancel()
            links.removeValue(forKey: id)?.connection.cancel()
            linksChanged()
        }
    }

    private func detachAll() {
        for device in devices.values { device.task.cancel() }
        devices = [:]
        for link in links.values { link.connection.cancel() }
        links = [:]
        linksChanged()
    }

    private func message(to deviceID: Int) -> RemoteUSBMessage {
        .offer(offer.addressed(to: devices[deviceID]?.serial))
    }

    private func linksChanged() {
        onLinksChange?(Set(links.keys.compactMap { devices[$0]?.serial }))
    }

    /// Offers this Mac to the device until the task ends. A claimed offer is replaced at once, so
    /// the iPhone can start another session, for example after pairing.
    private func serve(deviceID: Int) async {
        while !Task.isCancelled {
            do {
                let connection = try await source.connect(deviceID: deviceID, port: RemoteUSB.devicePort)
                try await offer(on: connection, deviceID: deviceID)
                continue
            } catch {}
            try? await Task.sleep(for: retryDelay)
        }
    }

    private func offer(on raw: NWConnection, deviceID: Int) async throws {
        let link = Link(RemoteMessageConnection(raw, buffered: false))
        guard !Task.isCancelled else { raw.cancel(); throw CancellationError() }
        links[deviceID] = link
        linksChanged()
        defer {
            if links[deviceID] === link {
                links[deviceID] = nil
                linksChanged()
            }
        }
        do {
            try await withTaskCancellationHandler {
                link.outbox.post(json: message(to: deviceID))
                while true {
                    guard case .json(let data) = try await link.connection.receive() else {
                        throw RemoteError.protocolViolation(L("binary data on the USB connection"))
                    }
                    if try RemoteCoding.decode(RemoteUSBMessage.self, from: data) == .use { break }
                }
            } onCancel: {
                link.connection.cancel()
            }
            // Claimed: later offers must not reach a connection that carries TLS.
            links[deviceID] = nil
            linksChanged()
            guard let port = listenerPort(), let value = NWEndpoint.Port(rawValue: port) else { throw RemoteError.closed }
            let local = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: value), using: RemoteSocket.tcpParameters())
            try await RemoteSocket.start(local, timeout: .seconds(3))
            guard let localEndpoint = local.currentPath?.localEndpoint, let localPort = RemoteSocket.loopbackPort(localEndpoint) else {
                local.cancel()
                throw RemoteError.connectionFailed(L("the local listener could not be reached"))
            }
            tunnelPorts.insert(localPort)
            do {
                try await link.outbox.send(json: RemoteUSBMessage.ready)
            } catch {
                tunnelPorts.remove(localPort)
                local.cancel()
                throw error
            }
            link.outbox.finish()
            RemoteSplice.start(raw, local) {
                Task { @MainActor [weak self] in self?.tunnelPorts.remove(localPort) }
            }
        } catch {
            link.connection.cancel()
            throw error
        }
    }
}
