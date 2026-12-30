import CoreGraphics
import Foundation

/// Several fingers that go down together, each follow a path of their own and lift together.
/// Points are normalized to the screen, as for a single touch. Every finger takes the whole
/// duration, in equal time per segment; a repeated point holds it still.
public struct TouchPaths: Equatable, Sendable {
    public let fingers: [[CGPoint]]

    public init(_ fingers: [[CGPoint]]) throws {
        guard !fingers.isEmpty, fingers.allSatisfy({ !$0.isEmpty }) else {
            throw DeviceHubError.serviceFailed("Every finger needs at least one point")
        }
        guard fingers.joined().allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else {
            throw DeviceHubError.serviceFailed(L("Touch is outside the device screen"))
        }
        self.fingers = fingers
    }

    /// Where every finger is after a fraction of the duration.
    func positions(at progress: Double) -> [CGPoint] {
        fingers.map { path in
            let position = min(max(progress, 0), 1) * Double(path.count - 1)
            let index = min(Int(position), path.count - 1)
            guard index + 1 < path.count else { return path[index] }
            let from = path[index], to = path[index + 1], fraction = position - Double(index)
            return CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
        }
    }

    /// Sends the gesture as events that carry every finger. A failure lifts the fingers where they are.
    func play(over duration: Duration,
              send: @escaping @Sendable (TouchPhase, [CGPoint]) async throws -> Void) async throws {
        let segments = fingers.map { $0.count - 1 }.max() ?? 0
        let steps = max(Int(duration.timeInterval * 60), segments, 2)
        var held = positions(at: 0)
        try Task.checkCancellation()
        do {
            try await send(.began, held)
            let start = ContinuousClock.now
            for step in 1...steps {
                try await Task.sleep(until: start + duration * step / steps, clock: .continuous)
                let next = positions(at: Double(step) / Double(steps))
                try await send(.moved, next)
                held = next
            }
            try await send(.ended, held)
        } catch {
            // The fingers may be down even when an event reported a failure. Lift them from a task
            // that the caller's cancellation does not reach.
            let last = held
            try? await Task { try await send(.ended, last) }.value
            throw error
        }
    }
}
