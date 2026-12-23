import PhoneUseKit
import PhoneUseUI
import SwiftUI

/// The selected device's appearance, accessibility, location and audio settings, read from the
/// device and applied as soon as a control changes.
@MainActor
final class DeviceSettingsModel: ObservableObject {
    typealias Settings = DeviceSettings

    @Published private(set) var appearance: Settings.Appearance?
    @Published private(set) var voiceOver: Bool?
    @Published private(set) var audio: Settings.Audio?
    @Published private(set) var locations: [Settings.Location] = []
    @Published private(set) var location: Settings.Location?
    /// Shared GPX playback for the device; nil where positions cannot be streamed.
    @Published private(set) var player: LocationRoutePlayer?
    @Published private(set) var source: Settings.Source?
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    /// The last change the device rejected.
    @Published private(set) var error: String?

    private var settings: Settings?
    private var deviceID: String?

    func load(_ device: DeviceSummary) async {
        deviceID = device.id
        settings = nil
        source = nil
        appearance = nil
        voiceOver = nil
        audio = nil
        locations = []
        location = nil
        player = nil
        error = nil
        loadError = nil
        isLoading = true
        defer { if deviceID == device.id { isLoading = false } }
        guard let settings = await Settings.resolve(for: device),
              deviceID == device.id, !Task.isCancelled else { return }
        self.settings = settings
        source = settings.source
        player = try? LocationRoutePlayer.player(for: device)
        // Each group is optional: a device lacking one capability still shows the others.
        async let appearance = attempt { try await settings.appearance() }
        async let voiceOver = attempt { try await settings.voiceOver() }
        async let audio = attempt { try await settings.audio() }
        async let locations = attempt { try await settings.locations() }
        let loaded = await (appearance, voiceOver, audio, locations)
        guard deviceID == device.id, !Task.isCancelled else { return }
        self.appearance = try? loaded.0.get()
        self.voiceOver = try? loaded.1.get()
        self.audio = try? loaded.2.get()
        self.locations = (try? loaded.3.get()) ?? []
        if case .failure(let failure) = loaded.0, self.voiceOver == nil, self.audio == nil {
            loadError = String(describing: failure)
        }
    }

    func apply(_ change: Settings.AppearanceChange, update: (inout Settings.Appearance) -> Void) {
        guard let settings, var current = appearance else { return }
        let previous = current
        update(&current)
        appearance = current
        perform({ try await settings.apply(change) }, revert: { [weak self] in self?.appearance = previous })
    }

    func setVoiceOver(_ enabled: Bool) {
        guard let settings else { return }
        let previous = voiceOver
        voiceOver = enabled
        perform({ try await settings.setVoiceOver(enabled) }, revert: { [weak self] in self?.voiceOver = previous })
    }

    func setAudio(volume: Int? = nil, output: Settings.AudioRoute? = nil, input: Settings.AudioRoute? = nil) {
        guard let settings, var current = audio else { return }
        let previous = current
        if let volume { current.volume = volume }
        if let output { current.output = output }
        if let input { current.input = input }
        audio = current
        perform({ try await settings.setAudio(volume: volume, output: output, input: input) },
                revert: { [weak self] in self?.audio = previous })
    }

    func simulate(_ location: Settings.Location?) {
        guard let settings else { return }
        let previous = self.location
        self.location = location
        let player = player
        perform({
            // Playback and a fixed location may use different device routes; release playback first.
            if let player, await player.holdsLocation { try await player.stop(clear: true) }
            try await settings.simulate(location)
        }, revert: { [weak self] in self?.location = previous })
    }

    private func perform(_ operation: @escaping @Sendable () async throws -> Void, revert: @escaping @MainActor () -> Void) {
        let deviceID = deviceID
        error = nil
        Task {
            do {
                try await operation()
            } catch {
                guard self.deviceID == deviceID else { return }
                revert()
                self.error = String(describing: error)
            }
        }
    }
}

private func attempt<Value: Sendable>(_ body: @Sendable () async throws -> Value) async -> Result<Value, Error> {
    do { return .success(try await body()) } catch { return .failure(error) }
}

/// Device settings in the style of Xcode's device window: grouped rows with a leading symbol.
struct DeviceSettingsPanel: View {
    let device: DeviceSummary?
    @StateObject private var model = DeviceSettingsModel()
    @State private var textSizeIndex: Double = 3
    @State private var glassOpacity: Double = 0.5
    @State private var volume: Double = 50
    @State private var hostAudio: HostAudioDevices?
    @State private var showsMap = false

    var body: some View {
        Group {
            if let device, !device.isReady {
                ContentUnavailableView(L("Device Not Ready"), systemImage: device.deviceIcon)
            } else if device == nil {
                ContentUnavailableView(L("No Device Selected"), systemImage: "iphone")
            } else {
                form
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: device.map { "\($0.id)|\($0.isReady)" }) {
            guard let device, device.isReady else { return }
            await model.load(device)
            syncSliders()
        }
    }

    private func reload() {
        guard let device else { return }
        Task {
            await model.load(device)
            syncSliders()
        }
    }

    private func syncSliders() {
        if model.audio != nil { hostAudio = HostAudioDevices() }
        if let size = model.appearance?.textSize {
            textSizeIndex = Double(DeviceSettings.TextSize.standard.firstIndex(of: size)
                                   ?? DeviceSettings.TextSize.standard.count - 1)
        }
        glassOpacity = model.appearance?.liquidGlassOpacity ?? 0.5
        volume = Double(model.audio?.volume ?? 50)
    }

    private var form: some View {
        Form {
            if let device, device.isSimulator || device.isAndroid {
                SimulatorActionsSection(device: device)
                    .id(device.id)
            }
            if model.isLoading && model.appearance == nil {
                ProgressView(L("Reading device settings…")).controlSize(.small)
            } else if let failure = model.loadError {
                Section(L("Cannot Read Device Settings")) {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                    Button(L("Retry")) { reload() }.glassButton()
                }
            }
            if let appearance = model.appearance {
                Section { appearanceRows(appearance) }
            } else if let voiceOver = model.voiceOver {
                Section { voiceOverRow(voiceOver) }
            }
            if let device, !model.locations.isEmpty || model.player != nil {
                Section {
                    if let player = model.player {
                        LocationSettingRows(model: model, player: player) { showsMap = true }
                    } else {
                        LocationPresetRow(model: model)
                        LocationMapRow { showsMap = true }
                    }
                }
                .sheet(isPresented: $showsMap) {
                    LocationMapSheet(device: device, player: model.player, apply: { model.simulate($0) },
                                     initial: model.location?.coordinate)
                }
            }
            if let audio = model.audio {
                Section { audioRows(audio) }
            }
            if let error = model.error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            if let source = model.source {
                Section {
                    Text(sourceDescription(source))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private func appearanceRows(_ appearance: DeviceSettings.Appearance) -> some View {
        if let style = appearance.style {
            SettingRow(L("Appearance"), "circle.lefthalf.filled") {
                Picker(L("Appearance"), selection: Binding(get: { style }, set: { style in
                    model.apply(.style(style)) { $0.style = style }
                })) {
                    Text(L("Light")).tag(DeviceSettings.InterfaceStyle.light)
                    Text(L("Dark")).tag(DeviceSettings.InterfaceStyle.dark)
                }
            }
        }
        if appearance.supportedLooksAndFeels.count > 1 {
            let tinted = appearance.lookAndFeel?.localizedCaseInsensitiveContains("tinted") == true
            SettingRow(L("Liquid Glass"), "rectangle.on.rectangle") {
                Picker(L("Liquid Glass"), selection: Binding(get: { tinted }, set: { tinted in
                    let name = appearance.supportedLooksAndFeels.first {
                        $0.localizedCaseInsensitiveContains(tinted ? "tinted" : "clear")
                    }
                    model.apply(.tintedLiquidGlass(tinted)) { $0.lookAndFeel = name }
                })) {
                    Text(L("Clear")).tag(false)
                    Text(L("Tinted")).tag(true)
                }
            }
        } else if appearance.liquidGlassOpacity != nil {
            SettingRow(L("Liquid Glass"), "rectangle.on.rectangle") {
                Slider(value: $glassOpacity, in: 0...1) { editing in
                    guard !editing else { return }
                    let value = glassOpacity
                    model.apply(.liquidGlassOpacity(value)) { $0.liquidGlassOpacity = value }
                }
                .frame(width: 130)
            }
        }
        if appearance.supportedColorFilters == [.grayscale] {
            toggle(L("Grayscale"), "camera.filters", appearance.colorFilter == .grayscale) { on in
                model.apply(.colorFilter(on ? .grayscale : nil)) { $0.colorFilter = on ? .grayscale : nil }
            }
        } else if !appearance.supportedColorFilters.isEmpty {
            SettingRow(L("Color Filter"), "camera.filters") {
                Picker(L("Color Filter"), selection: Binding(get: { appearance.colorFilter }, set: { filter in
                    model.apply(.colorFilter(filter)) { $0.colorFilter = filter }
                })) {
                    Text(L("None")).tag(DeviceSettings.ColorFilter?.none)
                    Divider()
                    ForEach(appearance.supportedColorFilters, id: \.self) { filter in
                        Text(Self.title(of: filter)).tag(Optional(filter))
                    }
                }
            }
        }
        if appearance.textSize != nil {
            SettingRow(L("Text Size"), "textformat.size") {
                Slider(value: $textSizeIndex, in: 0...Double(DeviceSettings.TextSize.standard.count - 1), step: 1) { editing in
                    guard !editing else { return }
                    let size = DeviceSettings.TextSize.standard[Int(textSizeIndex.rounded())]
                    model.apply(.textSize(size)) { $0.textSize = size }
                }
                .frame(width: 130)
            }
        }
        if let on = appearance.reduceMotion {
            toggle(L("Reduce Motion"), "circle.dotted.circle", on) { on in
                model.apply(.reduceMotion(on)) { $0.reduceMotion = on }
            }
        }
        if let on = appearance.increaseContrast {
            toggle(L("Increase Contrast"), "circle.righthalf.filled", on) { on in
                model.apply(.increaseContrast(on)) { $0.increaseContrast = on }
            }
        }
        if let on = appearance.showBorders {
            toggle(L("Show Borders"), "square.dashed", on) { on in
                model.apply(.showBorders(on)) { $0.showBorders = on }
            }
        }
        if let on = appearance.reduceTransparency {
            toggle(L("Reduce Transparency"), "square.on.square.intersection.dashed", on) { on in
                model.apply(.reduceTransparency(on)) { $0.reduceTransparency = on }
            }
        }
        if let voiceOver = model.voiceOver {
            voiceOverRow(voiceOver)
        }
    }

    private static func title(of filter: DeviceSettings.ColorFilter) -> String {
        switch filter {
        case .grayscale: L("Grayscale")
        case .protanopia: L("Red/Green")
        case .deuteranopia: L("Green/Red")
        case .tritanopia: L("Blue/Yellow")
        }
    }

    private func sourceDescription(_ source: DeviceSettings.Source) -> String {
        switch source {
        case .xcode: L("Settings are read and changed through Xcode (devicectl)")
        case .deviceServices: L("Settings are changed through device services. They apply only while PhoneUse is connected to this device and are restored afterwards. With Xcode 27 or later installed, device settings are changed directly, and appearance, VoiceOver, sound and screen recording are available too.")
        case .simctl: L("Settings are read and changed through simctl. Xcode 27 or later offers more options.")
        case .adb: L("Changes system settings on the device over ADB; they stay after disconnecting. Reduce Motion is “Remove animations” on Android, Increase Contrast is “High contrast text”, and Show Borders is “Show layout bounds” in Developer options.")
        }
    }

    private func voiceOverRow(_ enabled: Bool) -> some View {
        toggle("VoiceOver", "person.wave.2", enabled) { model.setVoiceOver($0) }
    }

    @ViewBuilder
    private func audioRows(_ audio: DeviceSettings.Audio) -> some View {
        if audio.volume != nil {
            SettingRow(L("Sound"), "speaker.wave.2") {
                Slider(value: $volume, in: 0...100) { editing in
                    guard !editing else { return }
                    model.setAudio(volume: Int(volume.rounded()))
                }
                .frame(width: 130)
            }
        }
        SettingRow(L("Output"), "headphones") {
            routePicker(L("Output"), selection: audio.output, devices: hostAudio?.outputs ?? []) { model.setAudio(output: $0) }
        }
        SettingRow(L("Input"), "mic") {
            routePicker(L("Input"), selection: audio.input, devices: hostAudio?.inputs ?? []) { model.setAudio(input: $0) }
        }
    }

    private func routePicker(_ title: String, selection: DeviceSettings.AudioRoute,
                             devices: [HostAudioDevices.Device],
                             set: @escaping (DeviceSettings.AudioRoute) -> Void) -> some View {
        Picker(title, selection: Binding(get: { selection }, set: set)) {
            Text(L("System")).tag(DeviceSettings.AudioRoute.systemDefault)
            if !devices.isEmpty { Divider() }
            ForEach(devices) { Text($0.name).tag(DeviceSettings.AudioRoute.device($0.id)) }
            // Keeps a device that is no longer attached selectable as the current value.
            if case .device(let uid) = selection, !devices.contains(where: { $0.id == uid }) {
                Text(uid).tag(selection)
            }
        }
    }

    private func toggle(_ title: String, _ systemImage: String, _ value: Bool,
                        set: @escaping (Bool) -> Void) -> some View {
        SettingRow(title, systemImage) {
            Toggle(title, isOn: Binding(get: { value }, set: set))
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// A settings row: a symbol and title, with its control trailing.
private struct LocationSettingRows: View {
    @ObservedObject var model: DeviceSettingsModel
    @ObservedObject var player: LocationRoutePlayer
    let showMap: () -> Void

    var body: some View {
        if player.isActive || player.state == .finished {
            SettingRow(L("Route"), "point.topleft.down.to.point.bottomright.curvepath") {
                HStack {
                    Text(status).monospacedDigit().foregroundStyle(.secondary)
                    if player.state == .playing {
                        Button(L("Pause")) { Task { try? await player.pause() } }
                    } else if player.state == .paused {
                        Button(L("Resume")) { player.resume() }
                    }
                    Button(L("Stop")) { Task { try? await player.stop(clear: true) } }
                }
            }
        } else {
            LocationPresetRow(model: model)
        }
        if case .failed(let reason) = player.state {
            Label(L("GPX playback was interrupted: \(reason)"), systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        }
        LocationMapRow(action: showMap)
    }

    private var status: String {
        let percent = player.duration > 0 ? Int((player.elapsed / player.duration * 100).rounded()) : 100
        let name = player.route?.name ?? "GPX"
        switch player.state {
        case .finished: return L("\(name) reached the end")
        case .paused: return L("\(name) paused at \(percent)%")
        default: return "\(name) \(percent)%"
        }
    }
}

private struct LocationPresetRow: View {
    @ObservedObject var model: DeviceSettingsModel

    var body: some View {
        SettingRow(L("Location"), "location") {
            Picker(L("Location"), selection: Binding(get: { model.location }, set: { model.simulate($0) })) {
                Text(L("None")).tag(DeviceSettings.Location?.none)
                Divider()
                ForEach(model.locations) { Text(title($0)).tag(Optional($0)) }
                if let custom = model.location, !model.locations.contains(custom) {
                    Divider()
                    Text(custom.name).tag(Optional(custom))
                }
            }
        }
    }

    /// Our own places are translated; the scenarios of a device keep the names it gives them.
    private func title(_ location: DeviceSettings.Location) -> String {
        switch location.name {
        case "Beijing": L("Beijing")
        case "Shanghai": L("Shanghai")
        case "Tokyo": L("Tokyo")
        case "London": L("London")
        case "New York": L("New York")
        default: location.name
        }
    }
}

private struct LocationMapRow: View {
    let action: () -> Void

    var body: some View {
        SettingRow(L("Map & GPX"), "map") {
            Button(L("Map and GPX…"), action: action)
        }
    }
}

private extension DeviceSettings.Location {
    var coordinate: LocationCoordinate? {
        if case .coordinate(let latitude, let longitude) = kind { LocationCoordinate(latitude: latitude, longitude: longitude) } else { nil }
    }
}

private struct SettingRow<Control: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var control: Control

    init(_ title: String, _ systemImage: String, @ViewBuilder control: () -> Control) {
        self.title = title
        self.systemImage = systemImage
        self.control = control()
    }

    var body: some View {
        LabeledContent {
            control.labelsHidden()
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage).foregroundStyle(.secondary)
            }
        }
    }
}
