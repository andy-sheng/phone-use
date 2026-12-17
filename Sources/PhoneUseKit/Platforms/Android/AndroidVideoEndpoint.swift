import Foundation

/// One authenticated, loopback-only video connection. The token is also the release lease:
/// stopping an older preview cannot tear down a newer preview of the same device.
public struct AndroidVideoEndpoint: Decodable, Sendable {
    public let port: UInt16
    public let token: String
    /// Whether the device's display was on once the stream connected; nil when the daemon could
    /// not tell. scrcpy sends no frame while the display sleeps.
    public let displayOn: Bool?

    public init(port: UInt16, token: String, displayOn: Bool? = nil) {
        self.port = port
        self.token = token
        self.displayOn = displayOn
    }
}
