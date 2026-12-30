import CoreGraphics
import Foundation
import PhoneUseKit

/// Two fingers on a diagonal through a centre, moving apart or together. Names and arguments follow
/// sim-use: `radius` is a finger's distance from the centre at the start, `scale` its ratio at the end.
struct MCPPinch: Equatable {
    enum Direction: String, CaseIterable {
        case together = "pinch-in", apart = "pinch-out"

        var defaultScale: Double { self == .apart ? 2 : 0.5 }
    }

    let direction: Direction
    let scale: Double
    var center: CGPoint?
    var radius: Double?

    init(_ direction: Direction, scale: Double? = nil, center: CGPoint? = nil, radius: Double? = nil) throws {
        let scale = scale ?? direction.defaultScale
        guard direction == .apart ? scale > 1 && scale <= 10 : scale >= 0.1 && scale < 1 else {
            throw ToolFailure(message: direction == .apart ? "pinch-out moves the fingers apart: 'scale' must be above 1 and at most 10."
                              : "pinch-in moves the fingers together: 'scale' must be from 0.1 to below 1.")
        }
        guard radius.map({ $0 > 0 }) ?? true else { throw ToolFailure(message: "'radius' must be greater than 0.") }
        self.direction = direction
        self.scale = scale
        self.center = center
        self.radius = radius
    }

    /// Each finger's start and end in the coordinates of a screen this size.
    func paths(width: Double, height: Double) throws -> [[CGPoint]] {
        let center = center ?? CGPoint(x: width / 2, y: height / 2)
        let short = min(width, height), widest = max(1, scale)
        /// How far a finger may be from the centre with both on the screen and `margin` from its sides.
        func room(_ margin: Double) -> Double {
            (min(center.x, width - center.x, center.y, height - center.y) - margin) * 2.0.squareRoot()
        }
        let start: Double
        if let radius {
            guard radius * widest <= room(0) else {
                throw ToolFailure(message: "The fingers would leave the \(width)x\(height) screen. Use a 'radius' of at most \(Int(max(0, room(0) / widest))) here, a smaller 'scale' or another centre.")
            }
            start = radius
        } else {
            // Wide enough for Android, which ignores fingers closer than about 27 mm, and clear of
            // the sides, where a finger may start a system gesture.
            start = min(short * 0.4, room(short * 0.05)) / widest
            guard start * min(1, scale) >= short * 0.02 else {
                throw ToolFailure(message: "There is too little room around (\(center.x), \(center.y)) to pinch. Move the centre away from the screen edge.")
            }
        }
        return [1.0, -1.0].map { side in
            [start, start * scale].map { radius in
                let offset = side * radius / 2.0.squareRoot()
                return CGPoint(x: center.x + offset, y: center.y - offset)
            }
        }
    }
}
