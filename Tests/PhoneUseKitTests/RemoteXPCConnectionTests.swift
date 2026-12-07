import Foundation
import Network
import XCTest
@testable import PhoneUseKit

final class RemoteXPCConnectionTests: XCTestCase {
    /// A peer that completes the HTTP/2 handshake, reads everything, and never grants more
    /// flow-control window, like a device HID service that stopped consuming input.
    private final class StalledPeer: @unchecked Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "remotexpc.test.peer")
        private var accepted: [NWConnection] = []

        init() throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.accepted.append(connection)
                connection.start(queue: self.queue)
                connection.send(content: HTTP2Frame.settings([]).serialized(), completion: .idempotent)
                self.drain(connection)
            }
        }

        private func drain(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] _, _, done, error in
                if !done, error == nil { self?.drain(connection) }
            }
        }

        func start() async throws -> UInt16 {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
                let resumed = Resumed()
                listener.stateUpdateHandler = { [listener] state in
                    switch state {
                    case .ready:
                        if resumed.claim() { continuation.resume(returning: listener.port!.rawValue) }
                    case .failed(let error):
                        if resumed.claim() { continuation.resume(throwing: error) }
                    default:
                        break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() {
            queue.sync { accepted.forEach { $0.cancel() } }
            listener.cancel()
        }
    }

    func testSendFailsInsteadOfWaitingForeverWhenThePeerStopsGrantingWindow() async throws {
        let peer = try StalledPeer()
        let port = try await peer.start()
        addTeardownBlock { peer.stop() }
        let connection = RemoteXPCConnection(port: port)
        try await connection.connect()

        // The handshake used part of the default 65,535-byte connection window. Messages larger
        // than what is left exhaust it, so a later send can only wait for a WINDOW_UPDATE.
        let message: PhoneUseKit.XPCDictionary = ["payload": .string(String(repeating: "x", count: 20_000))]
        let started = ContinuousClock.now
        var failure: Error?
        do {
            for _ in 0..<8 { try await connection.send(message, timeout: .milliseconds(300)) }
        } catch {
            failure = error
        }

        guard case DeviceHubError.timeout = try XCTUnwrap(failure) else {
            return XCTFail("Expected a send timeout, got \(String(describing: failure))")
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        let isOpen = await connection.isOpen
        XCTAssertFalse(isOpen, "A stalled channel must be reported closed so the caller reopens it")
    }
}
