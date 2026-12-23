import Foundation
import Network
import PhoneUseKit
import PhoneUseRemote
import XCTest
@testable import PhoneUseApp

@MainActor
final class RemoteAccessTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func permissions(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    func testTheMacReportsAModelForItsIcon() throws {
        // Real Macs report their marketing name or model identifier; virtual ones an identifier only.
        let model = try XCTUnwrap(RemoteAccessHost.hardwareModel())
        XCTAssertFalse(model.isEmpty)
        XCTAssertLessThanOrEqual(model.count, 100)
    }

    func testHostIdentityAndClientKeysPersistPrivately() throws {
        let store = RemoteAccessStore(directory: directory)
        let host = store.loadHost()
        XCTAssertEqual(store.loadHost(), host, "the Mac keeps one identity")
        try store.save(RemoteAccessStore.Host(hostID: host.hostID, port: 50123))
        XCTAssertEqual(store.loadHost().port, 50123)

        let client = RemoteClientRecord(id: "client-1", name: "Andy's iPhone", key: RemoteTransport.randomKey(),
                                        pairedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try store.save([client])
        XCTAssertEqual(store.loadClients(), [client])
        XCTAssertEqual(try permissions(directory), 0o700)
        XCTAssertEqual(try permissions(directory.appendingPathComponent("remote-clients.json")), 0o600)
    }

    func testRemoteAccessStaysOffUntilTurnedOnAndKeepsTheAppRunningWhileOn() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "remote-\(UUID().uuidString)"))
        let host = RemoteAccessHost(defaults: defaults, store: { [directory] in RemoteAccessStore(directory: directory!) },
                                    prepare: {})
        host.startIfEnabled()
        XCTAssertNil(host.server)
        XCTAssertFalse(host.keepsAppRunning)

        host.setEnabled(true)
        XCTAssertNotNil(host.server)
        XCTAssertTrue(host.keepsAppRunning)
        XCTAssertTrue(defaults.bool(forKey: RemoteAccessHost.enabledKey))

        host.setEnabled(false)
        XCTAssertNil(host.server)
        XCTAssertFalse(host.keepsAppRunning)
    }

    func testAChosenPortIsSavedAndUsedAndAutomaticKeepsTheCurrentPort() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "remote-\(UUID().uuidString)"))
        let store = RemoteAccessStore(directory: directory)
        let makeHost = { [directory] in
            RemoteAccessHost(defaults: defaults, store: { RemoteAccessStore(directory: directory!) }, prepare: {})
        }
        let host = makeHost()
        XCTAssertNil(host.fixedPort)
        let port = try await freePort()

        // While off, the choice is only saved.
        try await host.setFixedPort(port)
        XCTAssertEqual(host.fixedPort, port)
        XCTAssertEqual(store.loadHost().fixedPort, port)
        do {
            try await host.setFixedPort(80)
            XCTFail("A privileged port must be refused")
        } catch {}
        XCTAssertEqual(store.loadHost().fixedPort, port)

        host.setEnabled(true)
        defer { host.setEnabled(false) }
        let server = try XCTUnwrap(host.server)
        for _ in 0..<50 where server.port == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(server.port, port)
        XCTAssertEqual(server.fixedPort, port)
        // Remembering the listening port keeps the choice.
        XCTAssertEqual(store.loadHost().port, port)
        XCTAssertEqual(store.loadHost().fixedPort, port)
        XCTAssertEqual(makeHost().fixedPort, port)

        try await host.setFixedPort(nil)
        XCTAssertNil(host.fixedPort)
        XCTAssertEqual(server.port, port)
        XCTAssertEqual(store.loadHost(), RemoteAccessStore.Host(hostID: store.loadHost().hostID, port: port, fixedPort: nil))
    }

    func testChoosingAFreePortStartsRemoteAccessThatCouldNotStartOnABusyOne() async throws {
        let (occupant, busy) = try await occupiedPort()
        defer { occupant.cancel() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "remote-\(UUID().uuidString)"))
        let host = RemoteAccessHost(defaults: defaults, store: { [directory] in RemoteAccessStore(directory: directory!) },
                                    prepare: {})
        try await host.setFixedPort(busy)
        host.setEnabled(true)
        defer { host.setEnabled(false) }
        for _ in 0..<50 where host.startError == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(host.startError, "Port \(busy) is used by another program. Choose a different port")
        let server = try XCTUnwrap(host.server)
        XCTAssertFalse(server.isRunning)

        let port = try await freePort()
        try await host.setFixedPort(port)
        XCTAssertNil(host.startError)
        XCTAssertTrue(server.isRunning)
        XCTAssertEqual(server.port, port)
        XCTAssertEqual(host.fixedPort, port)
    }

    private func occupiedPort() async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp)
        listener.newConnectionHandler = { $0.cancel() }
        let ready = AsyncStream<Bool> { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.yield(true); continuation.finish()
                case .failed, .cancelled: continuation.yield(false); continuation.finish()
                default: break
                }
            }
        }
        listener.start(queue: .main)
        var iterator = ready.makeAsyncIterator()
        let started = await iterator.next()
        XCTAssertEqual(started, true)
        return (listener, try XCTUnwrap(listener.port?.rawValue))
    }

    func testTheSidebarListsOnlyConnectedIPhonesWithWhatTheyShowAndHowTheyConnect() {
        let clients = [
            RemoteClientRecord(id: "offline", name: "Old iPhone", key: RemoteTransport.randomKey()),
            RemoteClientRecord(id: "usb", name: "Andy's iPhone", key: RemoteTransport.randomKey()),
            RemoteClientRecord(id: "wifi", name: "", key: RemoteTransport.randomKey()),
        ]
        let activity = [RemoteClientActivity(clientID: "usb", clientName: "Andy's iPhone", deviceIDs: ["pixel", "gone"])]
        let connections = RemoteConnection.current(clients: clients, connected: ["usb": 2, "wifi": 1], overUSB: ["usb": 1],
                                                   activity: activity) { $0 == "pixel" ? "Pixel 8" : nil }

        XCTAssertEqual(connections, [
            RemoteConnection(id: "usb", name: "Andy's iPhone", overUSB: true, deviceNames: ["Pixel 8", "gone"]),
            RemoteConnection(id: "wifi", name: "iPhone", overUSB: false, deviceNames: []),
        ])
        XCTAssertEqual(connections.map(\.detail), ["Viewing Pixel 8, gone · USB", "Connected · Network"])
        let many = RemoteConnection(id: "usb", name: "iPhone", overUSB: false, deviceNames: (1...12).map { "Pixel \($0)" })
        XCTAssertEqual(many.detail, "Viewing Pixel 1, Pixel 2 and more, 12 devices in all · Network", "Any number of shown devices keeps one short line")
    }

    private func freePort() async throws -> UInt16 {
        let (listener, port) = try await occupiedPort()
        listener.cancel()
        try await Task.sleep(for: .milliseconds(100))
        return port
    }
}
