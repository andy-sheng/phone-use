import AppKit
import Charts
import PhoneUseKit
import SwiftUI

/// Samples the selected device about once a second while the panel is visible and keeps a short
/// history for the trend lines. Late replies for a previous device or a stopped panel are dropped.
@MainActor
final class DevicePerformanceModel: ObservableObject {
    typealias Sampler = @Sendable (DeviceSummary) async throws -> DevicePerformance

    struct Point: Equatable {
        let cpu: Double?
        /// Percent of physical memory, or nil when the total is unknown (simulators).
        let memoryPercent: Double?
        let memoryBytes: Double?
        let frameRate: Double?
    }

    static let historyLimit = 60

    @Published private(set) var latest: DevicePerformance?
    @Published private(set) var history: [Point] = []
    @Published private(set) var error: String?
    @Published private(set) var isSampling = false
    private var deviceID: String?
    private var generation = UUID()
    private let interval: Duration
    private let retryInterval: Duration
    private let sampler: Sampler

    init(interval: Duration = .seconds(1), retryInterval: Duration = .seconds(5),
         sampler: @escaping Sampler = { try await $0.performance() }) {
        self.interval = interval
        self.retryInterval = retryInterval
        self.sampler = sampler
    }

    func stop(clear: Bool) {
        generation = UUID()
        isSampling = false
        if clear { reset(for: nil) }
    }

    func run(device: DeviceSummary) async {
        guard !Task.isCancelled else { return }
        let token = UUID()
        generation = token
        if deviceID != device.id { reset(for: device.id) }
        defer { if generation == token { isSampling = false } }
        while generation == token && !Task.isCancelled {
            let started = ContinuousClock.now
            isSampling = true
            do {
                let sample = try await sampler(device)
                guard generation == token, !Task.isCancelled else { return }
                apply(sample)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                self.error = String(describing: error)
            }
            isSampling = false
            // Sampling itself can take a second (Android); keep roughly one sample per interval.
            let delay = self.error == nil ? interval - started.duration(to: .now) : retryInterval
            guard delay > .zero else { continue }
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    func apply(_ sample: DevicePerformance) {
        latest = sample
        error = nil
        history.append(Point(cpu: sample.cpu?.usage, memoryPercent: sample.memory?.fraction.map { $0 * 100 },
                             memoryBytes: sample.memory.map { Double($0.used) }, frameRate: sample.frameRate?.value))
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
    }

    private func reset(for deviceID: String?) {
        self.deviceID = deviceID
        latest = nil
        history = []
        error = nil
    }
}

/// Live CPU, memory, frame rate, battery and thermal state of the selected device, with its
/// busiest processes. Works without the screen preview.
public struct DevicePerformancePanel: View {
    private let device: DeviceSummary?
    @StateObject private var model = DevicePerformanceModel()
    @State private var isPaused = false

    public init(device: DeviceSummary?) {
        self.device = device
    }

    private var canSample: Bool { device?.canSamplePerformance == true }

    private var pollingKey: String { "\(device?.id ?? "")|\(canSample)|\(isPaused)" }

    private var source: String {
        guard let device else { return "" }
        if device.isSimulator { return L("Measures the simulator's processes on this Mac") }
        return device.isAndroid ? L("Sampled over ADB") : L("Sampled with Instruments")
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("Performance")).font(.headline)
                    Text(!canSample ? L("Sampling starts when the device is ready") : isPaused ? L("Paused") : L("\(source) · Updates every second"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { isPaused.toggle() } label: {
                    Label(isPaused ? L("Resume Sampling") : L("Pause Sampling"), systemImage: isPaused ? "play.fill" : "pause.fill")
                }
                .help(isPaused ? L("Resume Sampling") : L("Pause Sampling"))
                .disabled(!canSample)
                Button(action: copySample) { Label(L("Copy Performance Data"), systemImage: "doc.on.doc") }
                    .help(L("Copy the latest sample as JSON"))
                    .disabled(model.latest == nil)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let latest = model.latest {
                Divider()
                HStack {
                    Text(model.error == nil ? L("Updated") : L("Last updated"))
                    Text(latest.date, format: .dateTime.hour().minute().second())
                    Spacer()
                }
                .font(.caption).foregroundStyle(.secondary).padding(12)
            }
        }
        .task(id: pollingKey) {
            guard let device, canSample, !isPaused else {
                model.stop(clear: !isPaused || !canSample)
                return
            }
            await model.run(device: device)
        }
        .onDisappear { model.stop(clear: true) }
    }

    @ViewBuilder
    private var content: some View {
        if let device {
            if device.isHibernated {
                ContentUnavailableView(L("Simulator Hibernated"), systemImage: "moon.zzz",
                                       description: Text(L("Resume the simulator to see its performance.")))
            } else if !canSample {
                ContentUnavailableView(L("Device Not Ready"), systemImage: "gauge.with.dots.needle.0percent",
                                       description: Text(L("CPU, memory, frame rate and battery status appear here once the device is connected and set up.")))
            } else if let latest = model.latest {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let error = model.error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        PerformanceTiles(device: device, sample: latest, history: model.history)
                    }
                    .padding(12)
                }
            } else if let error = model.error {
                ContentUnavailableView {
                    Label(L("Cannot Read Performance Data"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error).textSelection(.enabled)
                } actions: {
                    Text(L("Retrying automatically in 5 seconds")).font(.caption).foregroundStyle(.secondary)
                }
            } else if isPaused {
                ContentUnavailableView(L("Sampling Paused"), systemImage: "pause.circle")
            } else {
                ProgressView(device.isAndroid || device.isSimulator ? L("Sampling…") : L("Connecting to Instruments…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView(L("No Device Selected"), systemImage: "iphone")
        }
    }

    private func copySample() {
        guard let latest = model.latest else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(latest) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: data, as: UTF8.self), forType: .string)
    }
}

// MARK: Tiles

private struct PerformanceTiles: View {
    let device: DeviceSummary
    let sample: DevicePerformance
    let history: [DevicePerformanceModel.Point]

    var body: some View {
        if let cpu = sample.cpu {
            MetricTile("CPU", systemImage: "cpu", value: Format.percent(cpu.usage), detail: cpuDetail(cpu),
                       trend: history.map(\.cpu), domain: 0...100, format: Format.percent) {
                if !cpu.cores.isEmpty { CoreMeters(cores: cpu.cores) }
            }
        }
        if let memory = sample.memory {
            if let total = memory.total, let fraction = memory.fraction {
                MetricTile(L("Memory"), systemImage: "memorychip", value: Format.bytes(memory.used),
                           detail: L("\(Format.bytes(total)) total · \(Format.percent(fraction * 100)) used"),
                           trend: history.map(\.memoryPercent), domain: 0...100, format: Format.percent)
            } else {
                let peak = history.compactMap(\.memoryBytes).max() ?? Double(memory.used)
                MetricTile(L("Memory"), systemImage: "memorychip", value: Format.bytes(memory.used),
                           detail: L("Physical memory of all simulator processes"),
                           trend: history.map(\.memoryBytes), domain: 0...max(peak * 1.25, 1),
                           format: { Format.bytes(Int64($0)) })
            }
        }
        if let frameRate = sample.frameRate {
            let peak = history.compactMap(\.frameRate).max() ?? 0
            MetricTile(L("Frame rate"), systemImage: "film.stack", value: Format.fps(frameRate.value),
                       detail: frameRateDetail(frameRate),
                       trend: history.map(\.frameRate), domain: 0...max(60, (peak / 30).rounded(.up) * 30),
                       format: Format.fps)
        }
        if let battery = sample.battery {
            BatteryTile(battery: battery)
        }
        if let thermal = sample.thermal {
            ThermalTile(thermal: thermal)
        }
        if let foreground = sample.foreground {
            Tile(L("Foreground app"), systemImage: "app") {
                Text(foreground.name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Text([foreground.pid.map { "PID \($0)" },
                      foreground.cpu.map { "CPU \(Format.percent($0))" },
                      foreground.memory.map { L("Memory \(Format.bytes($0))") }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if !sample.processes.isEmpty {
            ProcessTable(processes: sample.processes, foreground: sample.foreground?.pid,
                         note: device.isSimulator ? L("CPU: 100% is one Mac core") : L("CPU: 100% is one core"))
        }
    }

    private func cpuDetail(_ cpu: DevicePerformance.CPU) -> String {
        if device.isSimulator {
            return L("Share of all \(ProcessInfo.processInfo.activeProcessorCount) cores of this Mac")
        }
        return cpu.cores.isEmpty ? L("Average of all cores") : L("Average of \(cpu.cores.count) cores")
    }

    private func frameRateDetail(_ frameRate: DevicePerformance.FrameRate) -> String {
        switch frameRate.scope {
        case .display:
            let gpu = sample.gpuUsage.map { " · GPU \(Format.percent($0))" } ?? ""
            return L("Whole-screen Core Animation frame rate; 0 while the picture is still\(gpu)")
        case .app:
            let jank = frameRate.jank.map { L(" · \(Format.percent($0)) jank") } ?? ""
            return L("UI rendering of the foreground app; 0 while the picture is still\(jank)")
        }
    }
}

/// A labelled headline number with an optional one-minute trend line and accessory.
private struct MetricTile<Accessory: View>: View {
    let title: String
    let systemImage: String
    let value: String
    let detail: String
    let trend: [Double?]
    let domain: ClosedRange<Double>
    let format: (Double) -> String
    let accessory: Accessory

    init(_ title: String, systemImage: String, value: String, detail: String, trend: [Double?],
         domain: ClosedRange<Double>, format: @escaping (Double) -> String,
         @ViewBuilder accessory: () -> Accessory = { EmptyView() }) {
        self.title = title
        self.systemImage = systemImage
        self.value = value
        self.detail = detail
        self.trend = trend
        self.domain = domain
        self.format = format
        self.accessory = accessory()
    }

    var body: some View {
        Tile(title, systemImage: systemImage) {
            Text(value).font(.title2.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(.secondary)
            if trend.contains(where: { $0 != nil }) {
                Sparkline(values: trend, domain: domain, format: format)
            }
            accessory
        }
    }
}

private struct Tile<Content: View>: View {
    let title: String
    let systemImage: String
    let content: Content

    init(_ title: String, systemImage: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: systemImage).font(.subheadline).foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// The last minute of samples, newest at the right edge; hovering reads out a sample.
private struct Sparkline: View {
    let values: [Double?]
    let domain: ClosedRange<Double>
    let format: (Double) -> String
    @State private var selection: Int?

    private var offset: Int { DevicePerformanceModel.historyLimit - values.count }

    private func value(at position: Int?) -> Double? {
        guard let position, values.indices.contains(position - offset) else { return nil }
        return values[position - offset]
    }

    var body: some View {
        Chart {
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                if let value {
                    AreaMark(x: .value(L("Sample"), offset + index), y: .value(L("Value"), min(value, domain.upperBound)))
                        .foregroundStyle(Color.accentColor.opacity(0.12))
                    LineMark(x: .value(L("Sample"), offset + index), y: .value(L("Value"), min(value, domain.upperBound)))
                        .foregroundStyle(Color.accentColor)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            if let selection, let selected = value(at: selection) {
                RuleMark(x: .value(L("Sample"), selection))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 2,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text(L("\(format(selected)) · \(DevicePerformanceModel.historyLimit - 1 - selection) sec ago"))
                            .font(.caption2).monospacedDigit()
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(.background, in: RoundedRectangle(cornerRadius: 4))
                    }
            }
        }
        .chartXScale(domain: 0...(DevicePerformanceModel.historyLimit - 1))
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartXSelection(value: $selection)
        .frame(height: 40)
        .padding(.top, 14)
        .accessibilityLabel(L("Trend over the last minute"))
    }
}

/// One small meter per core, the track a lighter step of the fill.
private struct CoreMeters: View {
    let cores: [Double]

    var body: some View {
        HStack(alignment: .bottom, spacing: 3) {
            ForEach(Array(cores.enumerated()), id: \.offset) { index, usage in
                GeometryReader { proxy in
                    ZStack(alignment: .bottom) {
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.15))
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor)
                            .frame(height: max(proxy.size.height * min(usage, 100) / 100, usage > 0 ? 2 : 0))
                    }
                }
                .help(L("Core \(index): \(Format.percent(usage))"))
                .accessibilityLabel(L("Core \(index)"))
                .accessibilityValue(Format.percent(usage))
            }
        }
        .frame(height: 22)
        .padding(.top, 4)
    }
}

private struct BatteryTile: View {
    let battery: DevicePerformance.Battery

    private var state: String {
        if battery.full == true { return L("Fully charged") }
        if battery.charging == true { return L("Charging") }
        if battery.externalPower == true { return L("Plugged in, not charging") }
        return L("On battery")
    }

    private var symbol: String {
        if battery.charging == true { return "battery.100percent.bolt" }
        switch battery.level {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var body: some View {
        Tile(L("Battery"), systemImage: symbol) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(battery.level)%").font(.title2.weight(.semibold))
                if battery.level <= 20 && battery.charging != true {
                    Label(L("Low battery"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            ProgressView(value: Double(battery.level), total: 100)
                .tint(battery.level <= 20 && battery.charging != true ? .orange : .accentColor)
                .accessibilityLabel(L("Charge"))
            Text([state,
                  battery.temperature.map { String(format: "%.1f °C", $0) },
                  battery.voltage.map { String(format: "%.2f V", $0) },
                  battery.power.map { String(format: "%.2f W", abs($0)) }].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct ThermalTile: View {
    let thermal: DevicePerformance.Thermal

    private static let names = ["CPU": "CPU", "GPU": "GPU", "SKIN": L("Body"), "BATTERY": L("Battery")]

    private var status: (title: String, color: Color, symbol: String) {
        switch thermal.state {
        case "none": (L("Normal"), .green, "checkmark.circle.fill")
        case "light": (L("Slightly warm"), .yellow, "thermometer.low")
        case "moderate": (L("Warm"), .orange, "thermometer.medium")
        case "severe": (L("Hot; may be throttled"), .red, "thermometer.high")
        case "critical", "emergency": (L("Overheating; the system is limiting performance"), .red, "flame.fill")
        case "shutdown": (L("Overheating; about to shut down"), .red, "flame.fill")
        default: (L("Unknown"), .secondary, "questionmark.circle")
        }
    }

    var body: some View {
        Tile(L("Temperature"), systemImage: "thermometer.medium") {
            if thermal.state != nil {
                Label {
                    Text(status.title).font(.title3.weight(.semibold))
                } icon: {
                    Image(systemName: status.symbol).foregroundStyle(status.color)
                }
            }
            let readings = ["CPU", "GPU", "SKIN", "BATTERY"].compactMap { key in
                thermal.temperatures.first { $0.name == key }.map { "\(Self.names[key] ?? key) \(String(format: "%.1f °C", $0.value))" }
            }
            if !readings.isEmpty {
                Text(readings.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct ProcessTable: View {
    let processes: [DevicePerformance.Process]
    let foreground: Int?
    let note: String

    var body: some View {
        Tile(L("Top processes by CPU"), systemImage: "list.number") {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text(L("Process"))
                    Text("CPU").gridColumnAlignment(.trailing)
                    Text(L("Memory")).gridColumnAlignment(.trailing)
                }
                .font(.caption).foregroundStyle(.secondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(processes) { process in
                    GridRow {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                                if let foreground, process.pid == foreground {
                                    Text(L("Foreground")).font(.caption2).foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.5)))
                                }
                            }
                            if let pid = process.pid {
                                Text(verbatim: "PID \(pid)").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(process.cpu.map(Format.percent) ?? "–").monospacedDigit()
                        Text(process.memory.map(Format.bytes) ?? "–").monospacedDigit()
                    }
                    .font(.callout)
                    .textSelection(.enabled)
                }
            }
            Text(note).font(.caption2).foregroundStyle(.secondary).padding(.top, 2)
        }
    }
}

private enum Format {
    static func percent(_ value: Double) -> String {
        value < 10 ? String(format: "%.1f%%", value) : String(format: "%.0f%%", value)
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .memory)
    }

    static func fps(_ value: Double) -> String {
        String(format: "%.0f fps", value)
    }
}
