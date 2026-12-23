import Combine
import Foundation

/// Where a route player sends positions.
public protocol LocationSink: Sendable {
    /// Holds the device at a coordinate. The device reports no speed or course for it.
    func set(_ coordinate: LocationCoordinate) async throws
    func clear() async throws
    /// Whether the device can move along waypoints itself. Apps such as fitness trackers rely on the
    /// speed and course that only such movement reports.
    func canMove() async -> Bool
    /// Moves from the first waypoint through the rest at a steady speed, then stays at the last one.
    func move(along waypoints: [LocationCoordinate], metersPerSecond speed: Double) async throws
}

extension LocationSink {
    public func canMove() async -> Bool { false }
    public func move(along waypoints: [LocationCoordinate], metersPerSecond speed: Double) async throws {
        throw DeviceHubError.capabilityUnavailable(L("Location movement"))
    }
}

/// `simctl location` for simulators. For iPhone and iPad, Xcode's `devicectl` when it can move the
/// device along a route, otherwise the daemon's long-lived DVT channel, which only sets coordinates.
/// One tool serves a whole playback, so that a coordinate or clear also ends a route it started.
actor DeviceLocationSink: LocationSink {
    let device: DeviceSummary
    private var movement: Bool?

    init(device: DeviceSummary) throws {
        guard !device.isAndroid else { throw DeviceHubError.capabilityUnavailable(L("Android location simulation")) }
        guard device.isReady else { throw DeviceHubError.capabilityUnavailable(L("Location simulation needs a ready device")) }
        self.device = device
    }

    private var simulator: SimctlSettings { SimctlSettings(identifier: device.deviceIdentifier) }
    private var xcode: DeviceCtlSettings { DeviceCtlSettings(identifier: device.deviceIdentifier) }

    func canMove() async -> Bool {
        if let movement { return movement }
        // CoreDevice may not know a device that only the daemon has paired.
        var moves = device.isSimulator
        if !moves, await DeviceCtl.offersLocationRoutes {
            moves = (try? await DeviceCtl.run(["device", "info", "details", "--device", device.deviceIdentifier])) != nil
        }
        movement = moves
        return moves
    }

    func set(_ coordinate: LocationCoordinate) async throws {
        let location = DeviceSettings.Location(name: "Route", kind: .coordinate(latitude: coordinate.latitude,
                                                                                 longitude: coordinate.longitude))
        if device.isSimulator {
            try await simulator.simulate(location)
        } else if await canMove() {
            try await xcode.simulate(location)
        } else {
            try await DeviceHub.shared.daemon().simulateLocation(device.udid, latitude: coordinate.latitude,
                                                                 longitude: coordinate.longitude)
        }
    }

    func clear() async throws {
        if device.isSimulator {
            try await simulator.simulate(nil)
        } else if await canMove() {
            try await xcode.simulate(nil)
        } else {
            try await DeviceHub.shared.daemon().clearLocation(device.udid)
        }
    }

    func move(along waypoints: [LocationCoordinate], metersPerSecond speed: Double) async throws {
        guard await canMove() else { throw DeviceHubError.capabilityUnavailable(L("Location movement")) }
        if device.isSimulator {
            try await simulator.move(along: waypoints, metersPerSecond: speed)
        } else {
            try await xcode.move(along: waypoints, metersPerSecond: speed)
        }
    }
}

/// Replays a route as simulated location on one device.
///
/// When the device can move along waypoints itself, the player hands it one steady-speed leg at a time,
/// so apps receive speed and course as from a real GPS fix. Otherwise it sets one coordinate per tick,
/// for which the device reports no speed.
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
    /// The position sent to the device, or where the device is along its current leg.
    @Published public private(set) var position: LocationCoordinate?
    @Published public var loops = false
    /// Whether the device moves along legs itself and so reports speed and course during this playback.
    @Published public private(set) var reportsSpeed = false

    public var duration: TimeInterval { timeline?.duration ?? 0 }
    public var isActive: Bool { state == .playing || state == .paused }
    /// Whether playback may still hold the device at a route position, including a finished or failed route.
    /// Release it with `stop(clear: true)` before another route changes the location.
    public var holdsLocation: Bool { state != .idle }

    private let sink: any LocationSink
    private let tick: Duration
    private var task: Task<Void, Never>?
    private var generation = 0
    /// When the running playback started and from which playback time.
    private var clock: (start: ContinuousClock.Instant, base: TimeInterval)?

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
        reportsSpeed = await sink.canMove()
        try await apply(at: 0)
        state = .playing
        run()
    }

    /// Stops moving. The device stays where playback reached.
    public func pause() async throws {
        guard state == .playing else { return }
        elapsed = playbackTime()
        cancel()
        state = .paused
        // A device moving along a leg would otherwise carry on to its end.
        if reportsSpeed { try await apply(at: elapsed) }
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
        if state == .playing { elapsed = playbackTime() }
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
        let moving = reportsSpeed && state == .playing
        let reached = moving ? timeline?.position(at: playbackTime()) : nil
        cancel()
        state = .idle
        route = nil
        timeline = nil
        elapsed = 0
        position = nil
        if clear {
            try await sink.clear()
        } else if let reached {
            try await sink.set(reached)
        }
    }

    private func cancel() {
        generation += 1
        task?.cancel()
        task = nil
        clock = nil
    }

    /// The playback time now, wrapped around for a looping route.
    private func playbackTime() -> TimeInterval {
        guard let clock else { return elapsed }
        let time = clock.base + (ContinuousClock.now - clock.start).timeInterval
        return loops && duration > 0 ? time.truncatingRemainder(dividingBy: duration) : min(time, duration)
    }

    /// Holds the device at the route position for `time`.
    private func apply(at time: TimeInterval) async throws {
        guard let coordinate = timeline?.position(at: time) else { return }
        try await sink.set(coordinate)
        position = coordinate
    }

    /// Sends the device along the leg from `time`, returning the playback times it covers.
    private func startLeg(at time: TimeInterval) async throws -> Range<TimeInterval> {
        guard let leg = timeline?.leg(at: time) else {
            try await apply(at: time)
            return time..<max(time, duration)
        }
        if leg.speed > 0 {
            try await sink.move(along: leg.waypoints, metersPerSecond: leg.speed)
        } else {
            try await sink.set(leg.waypoints[0])
        }
        position = leg.waypoints[0]
        return time..<leg.end
    }

    private func run() {
        generation += 1
        let generation = generation
        let start = ContinuousClock.now
        let base = elapsed
        clock = (start, base)
        task = Task { [weak self, tick] in
            // The playback times of the leg the device is moving along.
            var leg: Range<TimeInterval>?
            // A moving device starts its first leg at once; per-tick fixes keep the one just applied.
            var wait = self?.reportsSpeed == true ? Duration.zero : tick
            while !Task.isCancelled {
                if wait > .zero { try? await Task.sleep(for: wait) }
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                let duration = self.duration
                var time = base + (ContinuousClock.now - start).timeInterval
                let looping = self.loops && duration > 0
                if looping { time = time.truncatingRemainder(dividingBy: duration) }
                let done = !looping && time >= duration
                time = min(time, duration)
                do {
                    if !self.reportsSpeed || done {
                        // At the end, a coordinate also stops the device reporting the last leg's speed.
                        try await self.apply(at: time)
                    } else if leg?.contains(time) == true {
                        self.position = self.timeline?.position(at: time)
                    } else {
                        leg = try await self.startLeg(at: time)
                    }
                } catch {
                    guard self.generation == generation else { return }
                    self.state = .failed(error.localizedDescription)
                    self.task = nil
                    self.clock = nil
                    return
                }
                guard self.generation == generation else { return }
                self.elapsed = time
                if done {
                    self.state = .finished
                    self.task = nil
                    self.clock = nil
                    return
                }
                wait = tick
                if let leg, self.reportsSpeed {
                    // Hand over to the next leg as the device reaches the end of this one.
                    wait = min(tick, .seconds(max(leg.upperBound - time, 0.02)))
                }
            }
        }
    }
}
