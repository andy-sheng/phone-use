import MapKit
import PhoneUseKit
import PhoneUseUI
import SwiftUI
import UniformTypeIdentifiers

/// Speeds offered for GPX playback: the recorded pace, sped up, or a fixed travel mode.
enum RoutePaceChoice: Hashable, CaseIterable, Identifiable {
    case recorded1, recorded2, recorded5, recorded10
    case walking, running, cycling, driving, highway

    var id: Self { self }

    var pace: LocationRoute.Pace {
        switch self {
        case .recorded1: .recorded(multiplier: 1)
        case .recorded2: .recorded(multiplier: 2)
        case .recorded5: .recorded(multiplier: 5)
        case .recorded10: .recorded(multiplier: 10)
        case .walking: .constant(metersPerSecond: 5 / 3.6)
        case .running: .constant(metersPerSecond: 10 / 3.6)
        case .cycling: .constant(metersPerSecond: 18 / 3.6)
        case .driving: .constant(metersPerSecond: 40 / 3.6)
        case .highway: .constant(metersPerSecond: 100 / 3.6)
        }
    }

    var title: String {
        switch self {
        case .recorded1: "按记录时间"
        case .recorded2: "按记录时间 ×2"
        case .recorded5: "按记录时间 ×5"
        case .recorded10: "按记录时间 ×10"
        case .walking: "步行 5 km/h"
        case .running: "跑步 10 km/h"
        case .cycling: "骑行 18 km/h"
        case .driving: "城市驾车 40 km/h"
        case .highway: "高速 100 km/h"
        }
    }

    var usesTimestamps: Bool {
        if case .recorded = pace { true } else { false }
    }

    static func choices(for route: LocationRoute?) -> [Self] {
        route?.recordedDuration == nil ? allCases.filter { !$0.usesTimestamps } : allCases
    }
}

extension LocationCoordinate {
    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    /// Where Apple Maps draws this WGS-84 position.
    var onMap: CLLocationCoordinate2D {
        let shown = ChinaMapDatum.mapCoordinate(for: self)
        return CLLocationCoordinate2D(latitude: shown.latitude, longitude: shown.longitude)
    }

    var formatted: String {
        String(format: "%.6f, %.6f", latitude, longitude)
    }
}

/// Pick a point on a map or replay a GPX file as the device's simulated location.
struct LocationMapSheet: View {
    let device: DeviceSummary
    let player: LocationRoutePlayer?
    /// Simulates a single coordinate through the device's settings route, or clears it for nil.
    let apply: (DeviceSettings.Location?) -> Void
    var initial: LocationCoordinate?

    var body: some View {
        LocationMapContent(device: device, player: player, apply: apply, initial: initial)
    }
}

private struct LocationMapContent: View {
    let device: DeviceSummary
    @ObservedObject private var player: LocationRoutePlayer
    private let hasPlayer: Bool
    let apply: (DeviceSettings.Location?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var camera: MapCameraPosition
    @State private var picked: LocationCoordinate?
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var searching = false
    @State private var importing = false
    @State private var pendingRoute: LocationRoute?
    @State private var routeFile: String?
    @State private var paceChoice = RoutePaceChoice.recorded1
    @State private var loops = false
    @State private var scrubbing: Double?
    @State private var busy = false
    @State private var message: String?

    init(device: DeviceSummary, player: LocationRoutePlayer?, apply: @escaping (DeviceSettings.Location?) -> Void,
         initial: LocationCoordinate?) {
        self.device = device
        // A placeholder keeps one view type; GPX controls stay hidden without a real player.
        _player = ObservedObject(wrappedValue: player ?? LocationRoutePlayer(sink: UnavailableSink()))
        hasPlayer = player != nil
        self.apply = apply
        let start = player?.position ?? initial
        _picked = State(initialValue: initial)
        _latitude = State(initialValue: initial.map { String(format: "%.6f", $0.latitude) } ?? "")
        _longitude = State(initialValue: initial.map { String(format: "%.6f", $0.longitude) } ?? "")
        _camera = State(initialValue: start.map {
            .region(MKCoordinateRegion(center: $0.onMap, latitudinalMeters: 1500, longitudinalMeters: 1500))
        } ?? .automatic)
        if let route = player?.route {
            _pendingRoute = State(initialValue: route)
        }
    }

    private var route: LocationRoute? { player.route ?? pendingRoute }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 300)
            Divider()
            map
        }
        .frame(minWidth: 900, minHeight: 600)
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "gpx") ?? .xml, .xml]) { result in
            openRoute(result)
        }
    }

    // MARK: Map

    private var map: some View {
        MapReader { proxy in
            Map(position: $camera) {
                if let route {
                    MapPolyline(coordinates: route.coordinates.map(\.onMap))
                        .stroke(.blue.opacity(0.75), lineWidth: 4)
                    if let first = route.coordinates.first {
                        Marker("起点", systemImage: "flag", coordinate: first.onMap).tint(.green)
                    }
                    if let last = route.coordinates.last, route.points.count > 1 {
                        Marker("终点", systemImage: "flag.checkered", coordinate: last.onMap).tint(.red)
                    }
                }
                if let picked {
                    Marker("选中位置", coordinate: picked.onMap)
                }
                if let position = player.position, player.isActive || player.state == .finished {
                    Annotation("当前位置", coordinate: position.onMap) {
                        Circle()
                            .fill(.blue)
                            .stroke(.white, lineWidth: 3)
                            .frame(width: 18, height: 18)
                            .shadow(radius: 2)
                    }
                }
            }
            .mapControls {
                MapZoomStepper()
                MapCompass()
                MapScaleView()
            }
            .onTapGesture { point in
                guard let coordinate = proxy.convert(point, from: .local) else { return }
                select(ChinaMapDatum.geographicCoordinate(for: LocationCoordinate(coordinate)))
            }
        }
        .overlay(alignment: .top) {
            Text("点按地图选择位置")
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .padding(.top, 10)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            Form {
                Section("搜索地点") {
                    TextField("地点或地址", text: $query)
                        .onSubmit(search)
                    if searching { ProgressView().controlSize(.small) }
                    ForEach(Array(results.enumerated()), id: \.offset) { _, item in
                        Button {
                            let coordinate = Self.coordinate(of: item)
                            select(ChinaMapDatum.geographicCoordinate(for: LocationCoordinate(coordinate)), center: true)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(item.name ?? "未命名地点")
                                Text(LocationCoordinate(Self.coordinate(of: item)).formatted)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section {
                    TextField("纬度", text: $latitude).onSubmit(applyTypedCoordinate)
                    TextField("经度", text: $longitude).onSubmit(applyTypedCoordinate)
                    HStack {
                        Button("模拟此位置") { simulatePicked() }
                            .disabled(typedCoordinate == nil || busy)
                        Button("恢复真实位置") { clear() }
                            .disabled(busy)
                    }
                } header: {
                    Text("位置")
                } footer: {
                    Text("WGS-84 坐标，与 GPS 和 GPX 一致。在中国大陆地图上选点时会自动换算地图偏移。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if hasPlayer {
                    Section("GPX 轨迹") { routeControls }
                }
                if let message {
                    Section {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private var routeControls: some View {
        Button(route == nil ? "打开 GPX 文件…" : "更换 GPX 文件…") { importing = true }
            .disabled(busy)
        if let route {
            LabeledContent("轨迹", value: route.name ?? routeFile ?? "未命名")
            LabeledContent("点数", value: "\(route.points.count)")
            LabeledContent("长度", value: Self.distance(route.distance))
            if let recorded = route.recordedDuration {
                LabeledContent("记录时长", value: Self.time(recorded))
            }
            Picker("速度", selection: $paceChoice) {
                ForEach(RoutePaceChoice.choices(for: route)) { Text($0.title).tag($0) }
            }
            .onChange(of: paceChoice) { _, choice in player.setPace(choice.pace) }
            Toggle("循环播放", isOn: $loops)
                .onChange(of: loops) { _, loops in player.loops = loops }
            if player.timeline != nil {
                Slider(value: Binding(get: { scrubbing ?? progress }, set: { scrubbing = $0 }), in: 0...1) { editing in
                    if !editing, let fraction = scrubbing {
                        scrubbing = nil
                        run { try await player.seek(to: fraction) }
                    }
                }
                Text("\(Self.time(player.elapsed)) / \(Self.time(player.duration))  \(stateText)")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                switch player.state {
                case .playing:
                    Button("暂停") { run { try await player.pause() } }
                case .paused:
                    Button("继续") { player.resume() }
                default:
                    Button("开始播放") { play(route) }
                        .disabled(busy)
                }
                Button("停止并恢复") { run { try await player.stop(clear: true) } }
                    .disabled(busy || player.timeline == nil)
            }
        }
    }

    private var progress: Double {
        player.duration > 0 ? min(player.elapsed / player.duration, 1) : 0
    }

    private var stateText: String {
        switch player.state {
        case .idle: ""
        case .playing: "播放中"
        case .paused: "已暂停"
        case .finished: "已到终点"
        case .failed(let reason): "已中断：\(reason)"
        }
    }

    // MARK: Actions

    private var typedCoordinate: LocationCoordinate? {
        guard let latitude = Double(latitude.trimmingCharacters(in: .whitespaces)),
              let longitude = Double(longitude.trimmingCharacters(in: .whitespaces)) else { return nil }
        let coordinate = LocationCoordinate(latitude: latitude, longitude: longitude)
        return coordinate.isValid ? coordinate : nil
    }

    private func select(_ coordinate: LocationCoordinate, center: Bool = false) {
        picked = coordinate
        latitude = String(format: "%.6f", coordinate.latitude)
        longitude = String(format: "%.6f", coordinate.longitude)
        if center {
            camera = .region(MKCoordinateRegion(center: coordinate.onMap, latitudinalMeters: 1500, longitudinalMeters: 1500))
        }
    }

    private func applyTypedCoordinate() {
        guard let coordinate = typedCoordinate else { return }
        select(coordinate, center: true)
    }

    private func simulatePicked() {
        guard let coordinate = typedCoordinate else { return }
        select(coordinate)
        message = nil
        apply(DeviceSettings.Location(name: "地图选点 \(coordinate.formatted)",
                                      kind: .coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude)))
    }

    private func clear() {
        message = nil
        apply(nil)
    }

    private func play(_ route: LocationRoute) {
        run {
            try await player.play(route, pace: paceChoice.pace, loops: loops)
            pendingRoute = nil
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await operation() } catch { message = error.localizedDescription }
        }
    }

    private func openRoute(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let route = try LocationRoute.gpx(contentsOf: url)
            routeFile = url.deletingPathExtension().lastPathComponent
            message = nil
            run {
                if player.isActive { try await player.stop(clear: false) }
                pendingRoute = route
                if !RoutePaceChoice.choices(for: route).contains(paceChoice) { paceChoice = .walking }
                if route.recordedDuration != nil, !paceChoice.usesTimestamps { paceChoice = .recorded1 }
                let region = MKCoordinateRegion(route.coordinates.map(\.onMap))
                camera = region.map { .region($0) } ?? camera
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searching = true
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        Task { @MainActor in
            defer { searching = false }
            do {
                results = Array(try await MKLocalSearch(request: request).start().mapItems.prefix(8))
                if results.isEmpty { message = "没有找到“\(text)”" }
            } catch {
                results = []
                message = "搜索失败：\(error.localizedDescription)"
            }
        }
    }

    static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D {
        if #available(macOS 26.0, *) { return item.location.coordinate }
        return item.placemark.coordinate
    }

    static func distance(_ meters: Double) -> String {
        meters >= 1000 ? String(format: "%.2f km", meters / 1000) : String(format: "%.0f m", meters)
    }

    static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct UnavailableSink: LocationSink {
    func set(_ coordinate: LocationCoordinate) async throws {
        throw DeviceHubError.capabilityUnavailable("Route playback")
    }
    func clear() async throws {}
}

extension MKCoordinateRegion {
    /// The smallest region showing every coordinate, with a margin.
    init?(_ coordinates: [CLLocationCoordinate2D]) {
        guard let first = coordinates.first else { return nil }
        var (south, north, west, east) = (first.latitude, first.latitude, first.longitude, first.longitude)
        for coordinate in coordinates {
            south = min(south, coordinate.latitude)
            north = max(north, coordinate.latitude)
            west = min(west, coordinate.longitude)
            east = max(east, coordinate.longitude)
        }
        let span = MKCoordinateSpan(latitudeDelta: max((north - south) * 1.3, 0.005),
                                    longitudeDelta: max((east - west) * 1.3, 0.005))
        self.init(center: CLLocationCoordinate2D(latitude: (south + north) / 2, longitude: (west + east) / 2), span: span)
    }
}
