import Foundation

/// Apple Maps draws mainland China with GCJ-02 map data, offset by a few hundred meters from the
/// WGS-84 coordinates that GPS, GPX files and location simulation use. Convert at the map boundary:
/// to GCJ-02 before drawing a simulated position, and back to WGS-84 for a point picked on the map.
public enum ChinaMapDatum {
    private static let semiMajorAxis = 6_378_245.0
    private static let eccentricitySquared = 0.006_693_421_622_965_943_23

    /// Mainland China, where map data uses GCJ-02. Hong Kong, Macau and Taiwan use WGS-84.
    /// The regions are approximated by boxes, so points within a few kilometers of a border may be misjudged.
    public static func isOffset(_ coordinate: LocationCoordinate) -> Bool {
        let (latitude, longitude) = (coordinate.latitude, coordinate.longitude)
        guard (0.8293...55.8271).contains(latitude), (72.004...137.8347).contains(longitude) else { return false }
        let excluded: [(ClosedRange<Double>, ClosedRange<Double>)] = [
            (21.85...25.35, 119.9...122.1),  // Taiwan
            (22.15...22.50, 113.82...114.42), // Hong Kong
            (22.10...22.22, 113.52...113.60), // Macau
        ]
        return !excluded.contains { $0.0.contains(latitude) && $0.1.contains(longitude) }
    }

    /// The map coordinate at which Apple Maps shows a WGS-84 position.
    public static func mapCoordinate(for coordinate: LocationCoordinate) -> LocationCoordinate {
        guard isOffset(coordinate) else { return coordinate }
        let (Δlatitude, Δlongitude) = offset(coordinate)
        return LocationCoordinate(latitude: coordinate.latitude + Δlatitude, longitude: coordinate.longitude + Δlongitude)
    }

    /// The WGS-84 position of a point picked on Apple Maps, by fixed-point iteration (well under a meter).
    public static func geographicCoordinate(for mapCoordinate: LocationCoordinate) -> LocationCoordinate {
        guard isOffset(mapCoordinate) else { return mapCoordinate }
        var guess = mapCoordinate
        for _ in 0..<8 {
            let shown = self.mapCoordinate(for: guess)
            let Δlatitude = shown.latitude - mapCoordinate.latitude
            let Δlongitude = shown.longitude - mapCoordinate.longitude
            guess = LocationCoordinate(latitude: guess.latitude - Δlatitude, longitude: guess.longitude - Δlongitude)
            if abs(Δlatitude) < 1e-9 && abs(Δlongitude) < 1e-9 { break }
        }
        return guess
    }

    private static func offset(_ coordinate: LocationCoordinate) -> (Double, Double) {
        let x = coordinate.longitude - 105, y = coordinate.latitude - 35
        var latitude = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        latitude += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        latitude += (20 * sin(y * .pi) + 40 * sin(y / 3 * .pi)) * 2 / 3
        latitude += (160 * sin(y / 12 * .pi) + 320 * sin(y * .pi / 30)) * 2 / 3
        var longitude = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        longitude += (20 * sin(6 * x * .pi) + 20 * sin(2 * x * .pi)) * 2 / 3
        longitude += (20 * sin(x * .pi) + 40 * sin(x / 3 * .pi)) * 2 / 3
        longitude += (150 * sin(x / 12 * .pi) + 300 * sin(x / 30 * .pi)) * 2 / 3
        let radians = coordinate.latitude / 180 * .pi
        var magic = sin(radians)
        magic = 1 - eccentricitySquared * magic * magic
        let root = sqrt(magic)
        latitude = latitude * 180 / ((semiMajorAxis * (1 - eccentricitySquared)) / (magic * root) * .pi)
        longitude = longitude * 180 / (semiMajorAxis / root * cos(radians) * .pi)
        return (latitude, longitude)
    }
}
