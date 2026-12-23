import Foundation

/// A WGS-84 position, the datum GPS receivers and every location simulation route expect.
public struct LocationCoordinate: Sendable, Hashable, Codable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite && (-90...90).contains(latitude) && (-180...180).contains(longitude)
    }

    /// Great-circle distance in meters.
    public func distance(to other: LocationCoordinate) -> Double {
        let radius = 6_371_008.8
        let φ1 = latitude * .pi / 180, φ2 = other.latitude * .pi / 180
        let Δφ = φ2 - φ1, Δλ = (other.longitude - longitude) * .pi / 180
        let a = sin(Δφ / 2) * sin(Δφ / 2) + cos(φ1) * cos(φ2) * sin(Δλ / 2) * sin(Δλ / 2)
        return 2 * radius * atan2(sqrt(a), sqrt(1 - a))
    }

    /// Linear interpolation, accurate over the short segments of a recorded track.
    func interpolated(to other: LocationCoordinate, fraction: Double) -> LocationCoordinate {
        var Δλ = other.longitude - longitude
        if Δλ > 180 { Δλ -= 360 } else if Δλ < -180 { Δλ += 360 }
        var longitude = self.longitude + Δλ * fraction
        if longitude > 180 { longitude -= 360 } else if longitude < -180 { longitude += 360 }
        return LocationCoordinate(latitude: latitude + (other.latitude - latitude) * fraction, longitude: longitude)
    }
}

/// An ordered path to replay as simulated location, typically from a GPX file.
public struct LocationRoute: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        public let coordinate: LocationCoordinate
        public let time: Date?

        public init(_ coordinate: LocationCoordinate, time: Date? = nil) {
            self.coordinate = coordinate
            self.time = time
        }
    }

    /// How fast playback moves along the route.
    public enum Pace: Sendable, Hashable {
        /// Follows the recorded timestamps, sped up by the multiplier.
        case recorded(multiplier: Double)
        /// Moves at a fixed speed, ignoring timestamps.
        case constant(metersPerSecond: Double)
    }

    public let name: String?
    public let points: [Point]

    public init(name: String? = nil, points: [Point]) {
        self.name = name
        self.points = points
    }

    public var coordinates: [LocationCoordinate] { points.map(\.coordinate) }

    /// Path length in meters.
    public var distance: Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.coordinate.distance(to: $1.1.coordinate) }
    }

    /// The recorded duration, when every point has a time and the times never go backwards.
    public var recordedDuration: TimeInterval? {
        guard points.count > 1, let first = points.first?.time, let last = points.last?.time else { return nil }
        var previous = first
        for point in points {
            guard let time = point.time, time >= previous else { return nil }
            previous = time
        }
        let duration = last.timeIntervalSince(first)
        return duration > 0 ? duration : nil
    }

    public func timeline(_ pace: Pace) -> LocationTimeline {
        var offsets: [TimeInterval] = [0]
        switch pace {
        case .recorded(let multiplier) where recordedDuration != nil:
            let start = points[0].time!
            let rate = multiplier > 0 ? multiplier : 1
            offsets = points.map { $0.time!.timeIntervalSince(start) / rate }
        case .recorded:
            // No usable timestamps: fall back to a walking pace.
            return timeline(.constant(metersPerSecond: 1.4))
        case .constant(let speed):
            let speed = speed > 0 ? speed : 1.4
            for (from, to) in zip(points, points.dropFirst()) {
                offsets.append(offsets[offsets.count - 1] + from.coordinate.distance(to: to.coordinate) / speed)
            }
        }
        return LocationTimeline(coordinates: coordinates, offsets: offsets)
    }
}

/// Positions along a route over playback time.
public struct LocationTimeline: Sendable, Equatable {
    public let coordinates: [LocationCoordinate]
    /// Playback time at which each coordinate is reached, starting at zero.
    public let offsets: [TimeInterval]

    public var duration: TimeInterval { offsets.last ?? 0 }

    public func position(at time: TimeInterval) -> LocationCoordinate? {
        guard let first = coordinates.first else { return nil }
        guard time > 0 else { return first }
        guard time < duration else { return coordinates[coordinates.count - 1] }
        // The first point strictly after `time`; offsets never decrease.
        var low = 1, high = offsets.count - 1
        while low < high {
            let middle = (low + high) / 2
            if offsets[middle] > time { high = middle } else { low = middle + 1 }
        }
        let span = offsets[low] - offsets[low - 1]
        let fraction = span > 0 ? (time - offsets[low - 1]) / span : 1
        return coordinates[low - 1].interpolated(to: coordinates[low], fraction: fraction)
    }

    /// A stretch of the route travelled at one steady speed, which a device can simulate itself
    /// so that apps receive speed and course with each fix.
    public struct Leg: Sendable, Equatable {
        /// Playback time at which the leg ends.
        public let end: TimeInterval
        /// From the position where the leg starts through each route point it reaches.
        public let waypoints: [LocationCoordinate]
        /// Meters per second; zero for a stop, held at the first waypoint.
        public let speed: Double
    }

    /// The leg starting at `time`: consecutive segments whose speeds stay within `tolerance` of the first,
    /// or a stop while the speed stays below `stoppedBelow` meters per second. Nil once the route is over.
    public func leg(at time: TimeInterval, tolerance: Double = 0.15, stoppedBelow: Double = 0.3) -> Leg? {
        let time = max(time, 0)
        guard coordinates.count > 1, time < duration, let start = position(at: time) else { return nil }
        // Segment `index` runs from point `index` to the next and contains `time`.
        var low = 1, high = offsets.count - 1
        while low < high {
            let middle = (low + high) / 2
            if offsets[middle] > time { high = middle } else { low = middle + 1 }
        }
        let first = low - 1
        func speed(_ segment: Int) -> Double? {
            let span = offsets[segment + 1] - offsets[segment]
            return span > 0 ? coordinates[segment].distance(to: coordinates[segment + 1]) / span : nil
        }
        let initial = speed(first) ?? 0
        let stopped = initial < stoppedBelow
        var last = first
        while last + 2 < coordinates.count {
            // A segment without duration is a jump in the recording; it belongs to the current leg.
            if let next = speed(last + 1) {
                let continues = stopped ? next < stoppedBelow
                    : next >= stoppedBelow && abs(next - initial) <= tolerance * initial
                guard continues else { break }
            }
            last += 1
        }
        let end = offsets[last + 1]
        if stopped { return Leg(end: end, waypoints: [start], speed: 0) }
        let waypoints = [start] + coordinates[(first + 1)...(last + 1)]
        let distance = zip(waypoints, waypoints.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
        return Leg(end: end, waypoints: waypoints, speed: distance / (end - time))
    }
}

// MARK: GPX

extension LocationRoute {
    public enum GPXError: Error, LocalizedError, Equatable {
        case malformed(String)
        case empty

        public var errorDescription: String? {
            switch self {
            case .malformed(let reason): L("Invalid GPX file: \(reason)")
            case .empty: L("The GPX file has no track points, route points or waypoints")
            }
        }
    }

    /// Reads track points, or route points, or waypoints when the file has nothing else.
    /// Multiple tracks and segments are joined in file order.
    public static func gpx(_ data: Data) throws -> LocationRoute {
        let reader = GPXReader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse() else {
            throw GPXError.malformed(reader.failure ?? parser.parserError?.localizedDescription ?? L("The XML could not be parsed"))
        }
        if let failure = reader.failure { throw GPXError.malformed(failure) }
        guard let points = [reader.track, reader.route, reader.waypoints].first(where: { !$0.isEmpty }) else {
            throw GPXError.empty
        }
        return LocationRoute(name: reader.name, points: points)
    }

    public static func gpx(contentsOf url: URL) throws -> LocationRoute {
        try gpx(Data(contentsOf: url))
    }
}

private final class GPXReader: NSObject, XMLParserDelegate {
    var track: [LocationRoute.Point] = []
    var route: [LocationRoute.Point] = []
    var waypoints: [LocationRoute.Point] = []
    var name: String?
    var failure: String?

    private var path: [String] = []
    private var pending: (kind: String, coordinate: LocationCoordinate)?
    private var pendingTime: Date?
    private var text = ""

    private static let plainTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let fractionalTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        let element = Self.local(elementName)
        path.append(element)
        text = ""
        guard ["trkpt", "rtept", "wpt"].contains(element) else { return }
        guard let latitude = attributes["lat"].flatMap(Double.init), let longitude = attributes["lon"].flatMap(Double.init) else {
            failure = L("\(element) has no lat or lon")
            parser.abortParsing()
            return
        }
        let coordinate = LocationCoordinate(latitude: latitude, longitude: longitude)
        guard coordinate.isValid else {
            failure = L("Coordinates out of range: \(String(latitude)), \(String(longitude))")
            parser.abortParsing()
            return
        }
        pending = (element, coordinate)
        pendingTime = nil
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let element = Self.local(elementName)
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = path.dropLast().last
        if element == "time", let pending, parent == pending.kind {
            pendingTime = Self.fractionalTime.date(from: value) ?? Self.plainTime.date(from: value)
        } else if element == "name", name == nil, parent == "trk" || parent == "rte" || parent == "metadata" {
            name = value.isEmpty ? nil : value
        } else if let pending, element == pending.kind {
            let point = LocationRoute.Point(pending.coordinate, time: pendingTime)
            switch element {
            case "trkpt": track.append(point)
            case "rtept": route.append(point)
            default: waypoints.append(point)
            }
            self.pending = nil
        }
        path.removeLast()
        text = ""
    }
}
