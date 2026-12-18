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
        if device.isSimulator { return "统计模拟器在这台 Mac 上的进程" }
        return device.isAndroid ? "通过 ADB 采样" : "通过 Instruments 采样"
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("性能").font(.headline)
                    Text(!canSample ? "设备就绪后开始采样" : isPaused ? "已暂停" : "\(source) · 每秒刷新")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { isPaused.toggle() } label: {
                    Label(isPaused ? "继续采样" : "暂停采样", systemImage: isPaused ? "play.fill" : "pause.fill")
                }
                .help(isPaused ? "继续采样" : "暂停采样")
                .disabled(!canSample)
                Button(action: copySample) { Label("复制性能数据", systemImage: "doc.on.doc") }
                    .help("以 JSON 复制最近一次采样")
                    .disabled(model.latest == nil)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(16)
            Divider()
            content
            if let latest = model.latest {
                Divider()
                HStack {
                    Text(model.error == nil ? "更新于" : "上次成功更新")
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
                ContentUnavailableView("模拟器已休眠", systemImage: "moon.zzz",
                                       description: Text("恢复模拟器后可查看性能。"))
            } else if !canSample {
                ContentUnavailableView("设备未就绪", systemImage: "gauge.with.dots.needle.0percent",
                                       description: Text("完成连接与设置后，这里会显示 CPU、内存、帧率和电池状态。"))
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
                    Label("无法读取性能数据", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error).textSelection(.enabled)
                } actions: {
                    Text("5 秒后自动重试").font(.caption).foregroundStyle(.secondary)
                }
            } else if isPaused {
                ContentUnavailableView("采样已暂停", systemImage: "pause.circle")
            } else {
                ProgressView(device.isAndroid || device.isSimulator ? "正在采样…" : "正在连接 Instruments…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView("未选择设备", systemImage: "iphone")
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
                MetricTile("内存", systemImage: "memorychip", value: Format.bytes(memory.used),
                           detail: "共 \(Format.bytes(total)) · 已用 \(Format.percent(fraction * 100))",
                           trend: history.map(\.memoryPercent), domain: 0...100, format: Format.percent)
            } else {
                let peak = history.compactMap(\.memoryBytes).max() ?? Double(memory.used)
                MetricTile("内存", systemImage: "memorychip", value: Format.bytes(memory.used),
                           detail: "模拟器进程的物理内存合计",
                           trend: history.map(\.memoryBytes), domain: 0...max(peak * 1.25, 1),
                           format: { Format.bytes(Int64($0)) })
            }
        }
        if let frameRate = sample.frameRate {
            let peak = history.compactMap(\.frameRate).max() ?? 0
            MetricTile("帧率", systemImage: "film.stack", value: Format.fps(frameRate.value),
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
            Tile("前台应用", systemImage: "app") {
                Text(foreground.name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Text([foreground.pid.map { "PID \($0)" },
                      foreground.cpu.map { "CPU \(Format.percent($0))" },
                      foreground.memory.map { "内存 \(Format.bytes($0))" }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if !sample.processes.isEmpty {
            ProcessTable(processes: sample.processes, foreground: sample.foreground?.pid,
                         note: device.isSimulator ? "CPU 以单个 Mac 核心为 100%" : "CPU 以单个核心为 100%")
        }
    }

    private func cpuDetail(_ cpu: DevicePerformance.CPU) -> String {
        if device.isSimulator {
            return "占这台 Mac 全部 \(ProcessInfo.processInfo.activeProcessorCount) 核的比例"
        }
        return cpu.cores.isEmpty ? "全部核心平均" : "\(cpu.cores.count) 核平均"
    }

    private func frameRateDetail(_ frameRate: DevicePerformance.FrameRate) -> String {
        switch frameRate.scope {
        case .display:
            let gpu = sample.gpuUsage.map { " · GPU \(Format.percent($0))" } ?? ""
            return "整屏 Core Animation 帧率，画面静止时为 0\(gpu)"
        case .app:
            let jank = frameRate.jank.map { " · 卡顿 \(Format.percent($0))" } ?? ""
            return "前台应用界面渲染，画面静止时为 0\(jank)"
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
                    AreaMark(x: .value("采样", offset + index), y: .value("数值", min(value, domain.upperBound)))
                        .foregroundStyle(Color.accentColor.opacity(0.12))
                    LineMark(x: .value("采样", offset + index), y: .value("数值", min(value, domain.upperBound)))
                        .foregroundStyle(Color.accentColor)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
            }
            if let selection, let selected = value(at: selection) {
                RuleMark(x: .value("采样", selection))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 2,
                                overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        Text("\(format(selected)) · \(DevicePerformanceModel.historyLimit - 1 - selection) 秒前")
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
        .accessibilityLabel("最近一分钟趋势")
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
                .help("核心 \(index)：\(Format.percent(usage))")
                .accessibilityLabel("核心 \(index)")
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
        if battery.full == true { return "已充满" }
        if battery.charging == true { return "充电中" }
        if battery.externalPower == true { return "已接电源，未充电" }
        return "使用电池"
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
        Tile("电池", systemImage: symbol) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(battery.level)%").font(.title2.weight(.semibold))
                if battery.level <= 20 && battery.charging != true {
                    Label("电量低", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            ProgressView(value: Double(battery.level), total: 100)
                .tint(battery.level <= 20 && battery.charging != true ? .orange : .accentColor)
                .accessibilityLabel("电量")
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

    private static let names = ["CPU": "CPU", "GPU": "GPU", "SKIN": "机身", "BATTERY": "电池"]

    private var status: (title: String, color: Color, symbol: String) {
        switch thermal.state {
        case "none": ("正常", .green, "checkmark.circle.fill")
        case "light": ("轻度发热", .yellow, "thermometer.low")
        case "moderate": ("中度发热", .orange, "thermometer.medium")
        case "severe": ("严重发热，可能降频", .red, "thermometer.high")
        case "critical", "emergency": ("过热，系统正在限制性能", .red, "flame.fill")
        case "shutdown": ("过热，即将关机", .red, "flame.fill")
        default: ("未知", .secondary, "questionmark.circle")
        }
    }

    var body: some View {
        Tile("温度", systemImage: "thermometer.medium") {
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
        Tile("CPU 占用最高的进程", systemImage: "list.number") {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    Text("进程")
                    Text("CPU").gridColumnAlignment(.trailing)
                    Text("内存").gridColumnAlignment(.trailing)
                }
                .font(.caption).foregroundStyle(.secondary)
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(processes) { process in
                    GridRow {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text(verbatim: process.name).lineLimit(1).truncationMode(.middle)
                                if let foreground, process.pid == foreground {
                                    Text("前台").font(.caption2).foregroundStyle(.secondary)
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
