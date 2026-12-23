import Foundation

/// A screen size chosen for a device instead of its own.
///
/// On an iOS simulator it is the foreground app's resizable scene in points, as in Xcode
/// DeviceHub's Resize Mode; the app may settle on another size within its own limits. On Android
/// it is the default display's logical size in pixels (`wm size`), in the display's natural
/// orientation. Either lasts until it is reset or the device session closes.
public struct DeviceScreenSize: Hashable, Sendable, CustomStringConvertible {
    public static let sides = 1...10_000

    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) throws {
        guard Self.sides.contains(width), Self.sides.contains(height) else {
            throw DeviceHubError.serviceFailed(L("Screen width and height must be whole numbers from \(String(Self.sides.lowerBound)) to \(String(Self.sides.upperBound))"))
        }
        self.width = width
        self.height = height
    }

    /// "390x844", "390×844" or "390 × 844".
    public init?(_ text: String) {
        let parts = text.lowercased().replacingOccurrences(of: "×", with: "x")
            .split(separator: "x").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
              let size = try? Self(width: width, height: height) else { return nil }
        self = size
    }

    public var description: String { "\(width) × \(height)" }

    /// The unit of `width` and `height` on this device.
    public static func unit(for device: DeviceSummary) -> String {
        device.isAndroid ? "pixels" : "points"
    }
}
