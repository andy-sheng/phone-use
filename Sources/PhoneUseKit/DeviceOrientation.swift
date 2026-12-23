import CoreGraphics
import CoreImage
import Foundation
import ImageIO

public enum DeviceRotationDirection: String, Sendable {
    case left, right
}

/// Clockwise rotation from the native portrait framebuffer.
public enum DeviceOrientation: String, CaseIterable, Sendable {
    case portrait, landscapeRight, portraitUpsideDown, landscapeLeft

    var quarterTurns: Int {
        switch self {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        }
    }

    public var isLandscape: Bool { quarterTurns % 2 == 1 }
    public var radians: CGFloat { CGFloat(quarterTurns) * .pi / 2 }

    /// The opposite rotation, returning an oriented image back to native portrait.
    var inverse: Self { Self.allCases[(4 - quarterTurns) % 4] }

    /// Parses CoreDevice display rotations (`rot0`, `rot90`, `rot180`, `rot270`).
    static func displayRotation(_ raw: String?) -> Self? {
        switch raw {
        case "rot0": .portrait
        case "rot90": .landscapeRight
        case "rot180": .portraitUpsideDown
        case "rot270": .landscapeLeft
        default: nil
        }
    }

    /// Shortest signed turn between two reported poses. A half-turn can go either way.
    public func quarterTurns(to next: Self, preferring direction: DeviceRotationDirection) -> Int {
        switch (next.quarterTurns - quarterTurns + 4) % 4 {
        case 3: -1
        case 2: direction == .left ? -2 : 2
        case 1: 1
        default: 0
        }
    }

    func rotated(_ direction: DeviceRotationDirection) -> Self {
        Self.allCases[(quarterTurns + (direction == .right ? 1 : 3)) % 4]
    }

    /// iPhone interfaces never turn upside down, so a quarter-turn into that pose would show nothing.
    func rotated(_ direction: DeviceRotationDirection, allowsUpsideDown: Bool) -> Self {
        let next = rotated(direction)
        return next == .portraitUpsideDown && !allowsUpsideDown ? next.rotated(direction) : next
    }

    static func parse(_ result: [String: Any]) -> Self? {
        // Face-up/down preserve the last usable screen orientation.
        (result["deviceOrientationNonFlat"] as? String).flatMap(Self.init(rawValue:))
            ?? (result["deviceOrientation"] as? String).flatMap(Self.init(rawValue:))
    }

    /// The preview and its inspector use oriented dimensions, while device input keeps its native coordinates.
    public func display(_ native: DisplayInfo) -> DisplayInfo {
        guard isLandscape else { return native }
        return DisplayInfo(pixelWidth: native.pixelHeight, pixelHeight: native.pixelWidth, pointScale: native.pointScale)
    }

    static func read(deviceID: String) async throws -> Self {
        try await query(["get"], deviceID: deviceID).orientation
    }

    static func rotate(_ direction: DeviceRotationDirection, deviceID: String) async throws -> Self {
        try await query(["rotate", direction.rawValue], deviceID: deviceID).orientation
    }

    /// Sets an absolute pose and reports whether the device's orientation lock is on.
    static func set(_ orientation: Self, deviceID: String) async throws -> DevicePose {
        try await query(["set", orientation.rawValue], deviceID: deviceID)
    }

    private static func query(_ command: [String], deviceID: String) async throws -> DevicePose {
        let result = try await DeviceCtl.run(["device", "orientation"] + command + ["--device", deviceID], timeout: 5)
        guard let orientation = parse(result) else {
            throw DeviceHubError.serviceFailed(L("The device did not report its screen orientation"))
        }
        return DevicePose(orientation: orientation, isLocked: result["deviceIsOrientationLocked"] as? Bool == true)
    }
}

/// The simulated physical pose of a device, as devicectl reports it.
struct DevicePose: Equatable, Sendable {
    var orientation: DeviceOrientation
    var isLocked = false
}

extension DeviceOrientation {

    /// Convert a displayed top-left normalized point into the native touchscreen coordinates.
    public func nativePoint(_ point: CGPoint) -> CGPoint {
        switch self {
        case .portrait: point
        case .landscapeRight: CGPoint(x: point.y, y: 1 - point.x)
        case .portraitUpsideDown: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case .landscapeLeft: CGPoint(x: 1 - point.y, y: point.x)
        }
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// The image orientation that turns a native portrait frame upright for this pose.
    var imageOrientation: CGImagePropertyOrientation {
        switch self {
        case .portrait: .up
        case .landscapeRight: .right
        case .portraitUpsideDown: .down
        case .landscapeLeft: .left
        }
    }

    public func image(_ image: CGImage) throws -> CGImage {
        guard self != .portrait else { return image }
        let rotated = CIImage(cgImage: image).oriented(imageOrientation)
        guard let result = Self.context.createCGImage(rotated, from: rotated.extent) else {
            throw DeviceHubError.serviceFailed(L("Could not rotate the screenshot"))
        }
        return result
    }
}
