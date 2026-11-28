import Combine
import Foundation

/// Where a route player sends positions.
public protocol LocationSink: Sendable {
    func set(_ coordinate: LocationCoordinate) async throws
    func clear() async throws
}

/// Fast per-update routes: `simctl location set` for simulators and the daemon's long-lived DVT
/// channel for iPhone and iPad. Xcode's `devicectl` starts a process per call, too slow for a moving fix.
struct DeviceLocationSink: LocationSink {
    let device: DeviceSummary

    init(device: DeviceSummary) throws {
        guard !device.isAndroid else { throw DeviceHubError.capabilityUnavailable("Android location simulation") }
        guard device.isReady else { throw DeviceHubError.capabilityUnavailable("Location simulation needs a ready device") }
        self.device = device
    }

    func set(_ coordinate: LocationCoordinate) async throws {
        if device.isSimulator {
            try await SimctlSettings(identifier: device.deviceIdentifier)
                .simulate(.init(name: "Route", kind: .coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)))
        } else {
            try await DeviceHub.shared.daemon().simulateLocation(device.udid, latitude: coordinate.latitude,
                                                                 longitude: coordinate.longitude)
        }
    }

    func clear() async throws {
        if device.isSimulator {
            try await SimctlSettings(identifier: device.deviceIdentifier).simulate(nil)
        } else {
            try await DeviceHub.shared.daemon().clearLocation(device.udid)
        }
    }
}

/// Replays a route as simulated location on one device, one fix per tick.
/// The app's settings panel and MCP tools share the player of each device through `player(for:)`.
@MainActor
public final class LocationRoutePlayer: ObservableObject {
    public enum State: Equatable, Sendable {
        case idle, playing, paused, finished
        case failed(String)
    }

    @Published public private(set) var state = State.idle
    @Published public private(set) var route: LocationRoute?
    @Published public private(set) var pace = LocationRoute.Pace.recorded(multiplier: 1)
    @Published public private(set) var timeline: LocationTimeline?
    @Published public private(set) var elapsed: TimeInterval = 0
    /// The last position sent to the device.
    @Published public private(set) var position: LocationCoordinate?
    @Published public var loops = false

    public var duration: TimeInterval { timeline?.duration ?? 0 }
    public var isActive: Bool { state == .playing || state == .paused }
    /// Whether playback may still hold the device at a route position, including a finished or failed route.
    /// Release it with `stop(clear: true)` before another route changes the location.
    public var holdsLocation: Bool { state != .idle }

    private let sink: any LocationSink
    private let tick: Duration
    private var task: Task<Void, Never>?
    private var generation = 0

    private static var players: [String: LocationRoutePlayer] = [:]

    /// The shared player for a device. Throws for devices without fast location updates.
    public static func player(for device: DeviceSummary) throws -> LocationRoutePlayer {
        if let player = players[device.id] { return player }
        let player = LocationRoutePlayer(sink: try DeviceLocationSink(device: device))
        players[device.id] = player
        return player
    }

    /// The device's player if one was ever created, for stopping playback before another location change.
    public static func existing(for device: DeviceSummary) -> LocationRoutePlayer? {
        players[device.id]
    }

    public init(sink: any LocationSink, tick: Duration = .seconds(1)) {
        self.sink = sink
        self.tick = tick
    }

    /// Starts from the beginning and resolves once the first position is applied.
    public func play(_ route: LocationRoute, pace: LocationRoute.Pace, loops: Bool = false) async throws {
        guard !route.points.isEmpty else { throw LocationRoute.GPXError.empty }
        cancel()
        self.route = route
        self.pace = pace
        self.loops = loops
        timeline = route.timeline(pace)
        elapsed = 0
        try await apply(at: 0)
        state = .playing
        run()
    }

    public func pause() {
        guard state == .playing else { return }
        cancel()
        state = .paused
    }

    public func resume() {
        guard state == .paused || state == .finished, timeline != nil else { return }
        if state == .finished { elapsed = 0 }
        state = .playing
        run()
    }

    /// Moves to a fraction of the route and continues in the current state.
    public func seek(to fraction: Double) async throws {
        guard timeline != nil else { return }
        let wasPlaying = state == .playing
        cancel()
        elapsed = duration * min(max(fraction, 0), 1)
        try await apply(at: elapsed)
        if wasPlaying {
            state = .playing
            run()
        } else if state != .paused {
            state = .paused
        }
    }

    /// Changes speed mid-route, keeping the current progress through the route.
    public func setPace(_ pace: LocationRoute.Pace) {
        guard let route, pace != self.pace else { return }
        let progress = duration > 0 ? elapsed / duration : 0
        self.pace = pace
        timeline = route.timeline(pace)
        elapsed = duration * progress
        if state == .playing {
            cancel()
            run()
        }
    }

    /// Ends playback. With `clear`, the device returns to its real location;
    /// otherwise it stays at the last position.
    public func stop(clear: Bool) async throws {
        cancel()
        state = .idle
        route = nil
        timeline = nil
        elapsed = 0
        position = nil
        if clear { try await sink.clear() }
    }

    private func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func apply(at time: TimeInterval) async throws {
        guard let coordinate = timeline?.position(at: time) else { return }
        try await sink.set(coordinate)
        position = coordinate
    }

    private func run() {
        generation += 1
        let generation = generation
        let start = ContinuousClock.now
        let base = elapsed
        task = Task { [weak self, tick] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                let duration = self.duration
                var time = base + (ContinuousClock.now - start).timeInterval
                let looping = self.loops && duration > 0
                if looping { time = time.truncatingRemainder(dividingBy: duration) }
                let done = !looping && time >= duration
                time = min(time, duration)
                do {
                    try await self.apply(at: time)
                } catch {
                    guard self.generation == generation else { return }
                    self.state = .failed(error.localizedDescription)
                    self.task = nil
                    return
                }
                guard self.generation == generation else { return }
                self.elapsed = time
                if done {
                    self.state = .finished
                    self.task = nil
                    return
                }
            }
        }
    }
}
