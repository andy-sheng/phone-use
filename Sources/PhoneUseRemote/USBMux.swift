import Foundation
import Network

/// usbmuxd's plist protocol: a 16-byte little-endian header (length including the header,
/// version 1, message type 8 for plist, tag), then an XML property list.
enum USBMuxPacket {
    static let headerLength = 16
    static let maximumLength = 1 << 20
    /// Result codes in usbmuxd's `Result` replies.
    static let resultOK = 0
    static let resultConnectionRefused = 3

    /// A request with the fields usbmuxd expects from every client.
    static func request(_ type: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        fields.merging([
            "MessageType": type,
            "ClientVersionString": "phone-use",
            "ProgName": "PhoneUse",
            "kLibUSBMuxVersion": 3,
        ]) { current, _ in current }
    }

    static func encode(_ plist: [String: Any], tag: UInt32) throws -> Data {
        let body = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        var data = Data(capacity: headerLength + body.count)
        for value in [UInt32(headerLength + body.count), 1, 8, tag] {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(body)
        return data
    }

    /// The payload length a header announces.
    static func payloadLength(header: Data) throws -> Int {
        guard header.count == headerLength else { throw RemoteError.protocolViolation(L("invalid usbmuxd message header")) }
        let bytes = [UInt8](header.prefix(4))
        let length = Int(bytes[0]) | Int(bytes[1]) << 8 | Int(bytes[2]) << 16 | Int(bytes[3]) << 24
        guard length >= headerLength, length <= maximumLength else { throw RemoteError.protocolViolation(L("invalid usbmuxd message length")) }
        return length - headerLength
    }

    static func decode(payload: Data) throws -> [String: Any] {
        guard let plist = try? PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any] else {
            throw RemoteError.protocolViolation(L("invalid usbmuxd message"))
        }
        return plist
    }

    static func read(from connection: NWConnection) async throws -> [String: Any] {
        let header = try await RemoteSocket.receive(connection, exactly: headerLength)
        let length = try payloadLength(header: header)
        return try decode(payload: length == 0 ? Data() : try await RemoteSocket.receive(connection, exactly: length))
    }

    /// usbmuxd takes the port in network byte order.
    static func portNumber(_ port: UInt16) -> Int { Int(port.bigEndian) }

    static func result(_ plist: [String: Any]) -> Int? {
        guard plist["MessageType"] as? String == "Result" else { return nil }
        return (plist["Number"] as? NSNumber)?.intValue
    }

    /// Attachments over USB and every detachment. Devices usbmuxd reaches over Wi-Fi are left out:
    /// the network transport covers them.
    static func event(_ plist: [String: Any]) -> RemoteUSBDeviceEvent? {
        switch plist["MessageType"] as? String {
        case "Attached":
            guard let id = (plist["DeviceID"] as? NSNumber)?.intValue,
                  let properties = plist["Properties"] as? [String: Any],
                  properties["ConnectionType"] as? String == "USB" else { return nil }
            return .attached(id: id, serial: properties["SerialNumber"] as? String ?? "")
        case "Detached":
            return ((plist["DeviceID"] as? NSNumber)?.intValue).map { .detached(id: $0) }
        default:
            return nil
        }
    }
}

#if os(macOS)
/// The system's usbmuxd: which iPhones are attached over USB, and plain TCP connections to ports
/// on them.
public struct USBMuxDeviceSource: RemoteUSBDeviceSource {
    public static let socketPath = "/var/run/usbmuxd"

    public init() {}

    public func events() -> AsyncThrowingStream<RemoteUSBDeviceEvent, Error> {
        AsyncThrowingStream { continuation in
            let connection = NWConnection(to: .unix(path: Self.socketPath), using: .tcp)
            let task = Task {
                do {
                    try await RemoteSocket.start(connection)
                    try await RemoteSocket.send(connection, USBMuxPacket.encode(USBMuxPacket.request("Listen"), tag: 1))
                    while !Task.isCancelled {
                        let message = try await USBMuxPacket.read(from: connection)
                        if let result = USBMuxPacket.result(message) {
                            guard result == USBMuxPacket.resultOK else { throw RemoteError.connectionFailed(L("usbmuxd refused to listen (\(result))")) }
                        } else if let event = USBMuxPacket.event(message) {
                            continuation.yield(event)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
                connection.cancel()
            }
            continuation.onTermination = { _ in
                task.cancel()
                connection.cancel()
            }
        }
    }

    public func connect(deviceID: Int, port: UInt16) async throws -> NWConnection {
        let connection = NWConnection(to: .unix(path: Self.socketPath), using: .tcp)
        let queue = RemoteSocket.makeQueue()
        let settled = Once(), expired = Once()
        // A device that stops answering must not hold up the caller.
        queue.asyncAfter(deadline: .now() + 5) {
            settled.run {
                expired.run {}
                connection.cancel()
            }
        }
        do {
            try await RemoteSocket.start(connection, queue: queue)
            let request = USBMuxPacket.request("Connect", ["DeviceID": deviceID, "PortNumber": USBMuxPacket.portNumber(port)])
            try await RemoteSocket.send(connection, USBMuxPacket.encode(request, tag: 2))
            let result = USBMuxPacket.result(try await USBMuxPacket.read(from: connection))
            guard result == USBMuxPacket.resultOK else {
                throw RemoteError.connectionFailed(result == USBMuxPacket.resultConnectionRefused
                                                   ? L("PhoneUse is not open on the iPhone or iPad") : L("usbmuxd could not reach the device (\(result.map(String.init) ?? "?"))"))
            }
            var won = false
            settled.run { won = true }
            guard won else { throw RemoteError.timedOut }
            // From here on the socket is a plain stream to the device's port.
            return connection
        } catch {
            settled.run {}
            connection.cancel()
            throw expired.hasRun ? RemoteError.timedOut : error
        }
    }
}
#endif
