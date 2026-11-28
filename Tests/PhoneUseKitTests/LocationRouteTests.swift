import Foundation
import XCTest
@testable import PhoneUseKit

final class LocationRouteTests: XCTestCase {
    private let track = """
    <?xml version="1.0" encoding="UTF-8"?>
    <gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1">
      <metadata><name>Morning run</name></metadata>
      <wpt lat="0" lon="0"><name>ignored while a track exists</name></wpt>
      <trk><name>Track name</name>
        <trkseg>
          <trkpt lat="31.2304" lon="121.4737"><ele>4</ele><time>2026-05-01T08:00:00Z</time></trkpt>
          <trkpt lat="31.2314" lon="121.4737"><time>2026-05-01T08:00:10.500Z</time></trkpt>
        </trkseg>
        <trkseg>
          <trkpt lat="31.2324" lon="121.4737"><time>2026-05-01T08:00:20Z</time></trkpt>
        </trkseg>
      </trk>
    </gpx>
    """

    func testGPXJoinsSegmentsAndReadsTimes() throws {
        let route = try LocationRoute.gpx(Data(track.utf8))
        XCTAssertEqual(route.name, "Morning run")
        XCTAssertEqual(route.coordinates.map(\.latitude), [31.2304, 31.2314, 31.2324])
        XCTAssertEqual(route.recordedDuration, 20)
        XCTAssertEqual(route.points[1].time?.timeIntervalSince(route.points[0].time!), 10.5)
        XCTAssertEqual(route.distance, 222.4, accuracy: 0.5)
    }

    func testGPXFallsBackToRoutePointsThenWaypointsAndRejectsBadFiles() throws {
        let rte = #"<gpx><rte><rtept lat="1" lon="2"/><rtept lat="1.5" lon="2"/></rte><wpt lat="9" lon="9"/></gpx>"#
        XCTAssertEqual(try LocationRoute.gpx(Data(rte.utf8)).coordinates, [.init(latitude: 1, longitude: 2), .init(latitude: 1.5, longitude: 2)])
        let wpt = #"<gpx><wpt lat="-33.86" lon="151.21"/></gpx>"#
        XCTAssertEqual(try LocationRoute.gpx(Data(wpt.utf8)).points.count, 1)
        XCTAssertThrowsError(try LocationRoute.gpx(Data("<gpx></gpx>".utf8))) { XCTAssertEqual($0 as? LocationRoute.GPXError, .empty) }
        XCTAssertThrowsError(try LocationRoute.gpx(Data(#"<gpx><trk><trkseg><trkpt lat="91" lon="0"/></trkseg></trk></gpx>"#.utf8)))
        XCTAssertThrowsError(try LocationRoute.gpx(Data("<gpx><trk>".utf8)))
    }

    func testTimelineFollowsRecordedTimesOrConstantSpeed() throws {
        let route = try LocationRoute.gpx(Data(track.utf8))
        let recorded = route.timeline(.recorded(multiplier: 2))
        XCTAssertEqual(recorded.offsets, [0, 5.25, 10])
        let midway = try XCTUnwrap(recorded.position(at: 5.25 + 2.375))
        XCTAssertEqual(midway.latitude, 31.2319, accuracy: 1e-9)
        XCTAssertEqual(recorded.position(at: -1), route.coordinates.first)
        XCTAssertEqual(recorded.position(at: 99), route.coordinates.last)

        let walking = route.timeline(.constant(metersPerSecond: 10))
        XCTAssertEqual(walking.duration, route.distance / 10, accuracy: 1e-9)
        let untimed = LocationRoute(points: route.coordinates.map { .init($0) })
        XCTAssertNil(untimed.recordedDuration)
        XCTAssertEqual(untimed.timeline(.recorded(multiplier: 1)).duration, route.distance / 1.4, accuracy: 1e-6)
    }

    func testInterpolationCrossesTheAntimeridian() {
        let east = LocationCoordinate(latitude: 0, longitude: 179.9)
        let west = LocationCoordinate(latitude: 0, longitude: -179.9)
        XCTAssertEqual(east.interpolated(to: west, fraction: 0.5).longitude.magnitude, 180, accuracy: 1e-9)
    }

    func testChinaMapDatumRoundTripsAndLeavesOtherRegions() {
        let tiananmen = LocationCoordinate(latitude: 39.908692, longitude: 116.397477)
        let shown = ChinaMapDatum.mapCoordinate(for: tiananmen)
        XCTAssertEqual(shown.latitude - tiananmen.latitude, 0.0014, accuracy: 0.0003)
        XCTAssertEqual(shown.longitude - tiananmen.longitude, 0.0062, accuracy: 0.0003)
        let back = ChinaMapDatum.geographicCoordinate(for: shown)
        XCTAssertLessThan(back.distance(to: tiananmen), 0.05)
        for place in [LocationCoordinate(latitude: 37.33182, longitude: -122.03118),
                      LocationCoordinate(latitude: 22.2783, longitude: 114.1747),
                      LocationCoordinate(latitude: 25.0330, longitude: 121.5654)] {
            XCTAssertEqual(ChinaMapDatum.mapCoordinate(for: place), place)
        }
    }
}

final class LocationRoutePlayerTests: XCTestCase {
    private actor RecordingSink: LocationSink {
        var fixes: [LocationCoordinate] = []
        var clears = 0
        var failing = false

        func set(_ coordinate: LocationCoordinate) async throws {
            if failing { throw DeviceHubError.serviceFailed("device went away") }
            fixes.append(coordinate)
        }
        func clear() async throws { clears += 1 }
        func fail() { failing = true }
    }

    private let line = LocationRoute(points: [
        .init(.init(latitude: 0, longitude: 0)),
        .init(.init(latitude: 0, longitude: 0.001)),
    ])

    @MainActor
    private func wait(_ player: LocationRoutePlayer, until condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "state \(player.state)")
    }

    @MainActor
    func testPlaysToTheEndAndStopRestoresRealLocation() async throws {
        let sink = RecordingSink()
        let player = LocationRoutePlayer(sink: sink, tick: .milliseconds(20))
        // About 111 m at 1 km/s: a 0.11 s route.
        try await player.play(line, pace: .constant(metersPerSecond: 1000))
        XCTAssertEqual(player.state, .playing)
        try await wait(player) { player.state == .finished }
        let fixes = await sink.fixes
        XCTAssertGreaterThanOrEqual(fixes.count, 3)
        XCTAssertEqual(fixes.first, line.coordinates.first)
        XCTAssertEqual(fixes.last, line.coordinates.last)
        XCTAssertEqual(player.position, line.coordinates.last)
        XCTAssertFalse(player.isActive)
        XCTAssertTrue(player.holdsLocation, "a finished route still holds the device at its end")
        try await player.stop(clear: true)
        XCTAssertEqual(player.state, .idle)
        XCTAssertFalse(player.holdsLocation)
        let clears = await sink.clears
        XCTAssertEqual(clears, 1)
    }

    @MainActor
    func testPauseSeekLoopAndFailure() async throws {
        let sink = RecordingSink()
        let player = LocationRoutePlayer(sink: sink, tick: .milliseconds(10))
        try await player.play(line, pace: .constant(metersPerSecond: 1), loops: true)
        player.pause()
        XCTAssertEqual(player.state, .paused)
        try await player.seek(to: 0.5)
        XCTAssertEqual(player.state, .paused)
        XCTAssertEqual(player.position?.longitude ?? 0, 0.0005, accuracy: 1e-9)
        player.setPace(.constant(metersPerSecond: 10_000))
        XCTAssertEqual(player.elapsed, player.duration / 2, accuracy: 1e-9)
        player.resume()
        // Looping never finishes; the position keeps wrapping around the short route.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(player.state, .playing)
        await sink.fail()
        try await wait(player) { if case .failed = player.state { true } else { false } }
        try await player.stop(clear: false)
        let clears = await sink.clears
        XCTAssertEqual(clears, 0)
    }
}
