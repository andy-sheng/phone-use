import Foundation
import PhoneUseKit

/// A framework-encoded frame in the browser's Annex-B framing, ready for a WebSocket message.
struct WebH264Frame: Sendable {
    let bytes: Data
    let codec: String
    let width: Int
    let height: Int
    let timestamp: UInt64
    let key: Bool

    init(_ frame: EncodedH264Frame) {
        bytes = frame.annexB
        codec = frame.codec
        width = frame.width
        height = frame.height
        timestamp = frame.timestamp
        key = frame.key
    }

    var packet: Data {
        var payload = Data([key ? 1 : 0])
        WebSocketVideo.append(timestamp, bytes: 8, to: &payload)
        payload.append(bytes)
        return WebSocketVideo.frame(payload)
    }
}
