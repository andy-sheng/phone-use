import Foundation

/// Android's counterparts of the iOS appearance and accessibility settings, changed through adb as
/// Settings and Developer options change them, so they stay on the device:
///
/// - Appearance: dark theme (`cmd uimode night`).
/// - Text Size: the font scale. iOS's default size, Large, is Android's default 1.0.
/// - Reduce Motion: Remove animations, the three animation scales at 0.
/// - Increase Contrast: High contrast text.
/// - Color Filter: color correction and grayscale (the display daltonizer).
/// - Show Borders: Show layout bounds (`debug.layout`).
///
/// Emulators also take fixed locations (`emu geo fix`); physical devices need a mock location app.
struct AndroidSettings: DeviceSettingsBackend {
    typealias Settings = DeviceSettings

    let device: DeviceSummary
    var source: Settings.Source { .adb }
    var identifier: String { device.udid }

    // MARK: Appearance

    static let fontScales: [(Settings.TextSize, Double)] = [
        (.extraSmall, 0.85), (.small, 0.9), (.medium, 0.95), (.large, 1.0), (.extraLarge, 1.15),
        (.extraExtraLarge, 1.3), (.extraExtraExtraLarge, 1.5), (.accessibilityMedium, 1.8),
        (.accessibilityLarge, 2.0), (.accessibilityExtraLarge, 2.0), (.accessibilityExtraExtraLarge, 2.0),
        (.accessibilityExtraExtraExtraLarge, 2.0),
    ]

    /// `accessibility_display_daltonizer` values: monochromacy, and the three anomalies.
    static let daltonizers: [(Settings.ColorFilter, Int)] = [
        (.grayscale, 0), (.deuteranopia, 11), (.protanopia, 12), (.tritanopia, 13),
    ]

    /// One line per setting, read in a single shell.
    static let readScript = [
        "echo night=$(cmd uimode night 2>/dev/null)",
        "echo computed=$(dumpsys uimode 2>/dev/null | grep mComputedNightMode)",
        "echo font_scale=$(settings get system font_scale)",
        "echo animator=$(settings get global animator_duration_scale)",
        "echo contrast=$(settings get secure high_text_contrast_enabled)",
        "echo daltonizer_enabled=$(settings get secure accessibility_display_daltonizer_enabled)",
        "echo daltonizer=$(settings get secure accessibility_display_daltonizer)",
        "echo layout=$(getprop debug.layout)",
    ].joined(separator: "; ")

    func appearance() async throws -> Settings.Appearance {
        Self.appearance(from: try await shell(Self.readScript))
    }

    static func appearance(from output: String) -> Settings.Appearance {
        var values: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let equals = line.firstIndex(of: "=") else { continue }
            values[String(line[..<equals])] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        // Unset settings read "null" and take their defaults.
        func number(_ key: String) -> Double? { values[key].flatMap(Double.init) }
        var appearance = Settings.Appearance()
        let night = values["night"]?.lowercased() ?? ""
        if night.hasSuffix(": yes") { appearance.style = .dark }
        else if night.hasSuffix(": no") { appearance.style = .light }
        else if let computed = values["computed"]?.split(separator: " ").first(where: { $0.hasPrefix("mComputedNightMode=") }) {
            // Automatic or scheduled: what the device shows now. The line holds other fields too.
            appearance.style = computed == "mComputedNightMode=true" ? .dark : .light
        }
        let scale = number("font_scale") ?? 1
        appearance.textSize = fontScales.min { abs($0.1 - scale) < abs($1.1 - scale) }?.0
        appearance.reduceMotion = number("animator") == 0
        appearance.increaseContrast = number("contrast") == 1
        appearance.supportedColorFilters = daltonizers.map(\.0)
        if number("daltonizer_enabled") == 1, let mode = number("daltonizer").map(Int.init) {
            appearance.colorFilter = daltonizers.first { $0.1 == mode }?.0
        }
        appearance.showBorders = values["layout"] == "true"
        return appearance
    }

    func apply(_ change: Settings.AppearanceChange) async throws {
        _ = try await shell(try Self.script(for: change))
    }

    static func script(for change: Settings.AppearanceChange) throws -> String {
        switch change {
        case .style(let style):
            return "cmd uimode night \(style == .dark ? "yes" : "no")"
        case .textSize(let size):
            guard let scale = fontScales.first(where: { $0.0 == size })?.1 else { throw unsupported(L("Text size \(size.rawValue)")) }
            return "settings put system font_scale \(scale)"
        case .reduceMotion(let on):
            let scale = on ? "0" : "1"
            return ["window_animation_scale", "transition_animation_scale", "animator_duration_scale"]
                .map { "settings put global \($0) \(scale)" }.joined(separator: "; ")
        case .increaseContrast(let on):
            return "settings put secure high_text_contrast_enabled \(on ? 1 : 0)"
        case .colorFilter(let filter):
            guard let filter else { return "settings put secure accessibility_display_daltonizer_enabled 0" }
            guard let mode = daltonizers.first(where: { $0.0 == filter })?.1 else { throw unsupported(L("Color filter \(filter.rawValue)")) }
            return "settings put secure accessibility_display_daltonizer \(mode); settings put secure accessibility_display_daltonizer_enabled 1"
        case .showBorders(let on):
            // SYSPROPS_TRANSACTION makes running apps read the property again, as Developer options does.
            return "setprop debug.layout \(on); service call activity 1599295570 > /dev/null"
        case .tintedLiquidGlass, .liquidGlassOpacity, .reduceTransparency:
            throw unsupported("\(change) on Android")
        }
    }

    // MARK: Location

    func locations() async throws -> [Settings.Location] {
        guard device.isAndroidEmulator else {
            throw Self.unsupported(L("Location on a physical Android device; it needs a mock location app"))
        }
        return Settings.Location.presets
    }

    func simulate(_ location: Settings.Location?) async throws {
        guard device.isAndroidEmulator else { throw Self.unsupported(L("Location on a physical Android device")) }
        switch location?.kind {
        case .coordinate(let latitude, let longitude)?:
            // The console takes longitude first.
            _ = try await adb(["emu", "geo", "fix", String(longitude), String(latitude)])
        case .scenario?:
            throw Self.unsupported(L("Location scenarios on Android"))
        case nil:
            throw DeviceHubError.serviceFailed(L("An Android emulator has no real location to return to; choose another location instead"))
        }
    }

    // MARK: Developer actions

    /// The 9:41 status bar uses SystemUI's demo mode, as Android's screenshot tooling does.
    /// SystemUI drops demo commands until it has seen `sysui_demo_allowed` change, so the first
    /// time the script waits for it. `fully` shows the networks as connected rather than with a "!".
    static let demoStatusBarScript = [
        #"[ "$(settings get global sysui_demo_allowed)" = 1 ] || { settings put global sysui_demo_allowed 1; sleep 1; }"#,
        "command enter", "command clock -e hhmm 0941", "command battery -e level 100 -e plugged false",
        "command network -e wifi show -e level 4 -e fully true",
        "command network -e mobile show -e datatype none -e level 4 -e fully true",
        "command notifications -e visible false",
    ].map { $0.hasPrefix("command") ? "am broadcast -a com.android.systemui.demo -e \($0) > /dev/null" : $0 }
        .joined(separator: "; ")

    static let clearStatusBarScript = "am broadcast -a com.android.systemui.demo -e command exit > /dev/null"

    static func openURLScript(_ url: String) -> String {
        "am start -a android.intent.action.VIEW -d \(quoted(url))"
    }

    func run(_ action: SimulatorDeveloperAction) async throws {
        switch action {
        case .screenshotStatusBar: _ = try await shell(Self.demoStatusBarScript)
        case .clearStatusBar: _ = try await shell(Self.clearStatusBarScript)
        case .openURL(let url):
            let output = try await shell(Self.openURLScript(url))
            // `am start` reports an unresolved intent in its output rather than its exit status.
            if let error = output.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("Error") }) {
                throw DeviceHubError.serviceFailed(String(error))
            }
        case .push:
            throw Self.unsupported(L("Simulated push on Android; Firebase messages need the app's server credentials"))
        }
    }

    // MARK: adb

    /// One argument for the device's shell.
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    private func shell(_ script: String) async throws -> String {
        String(decoding: try await adb(["shell", script]), as: UTF8.self)
    }

    private func adb(_ arguments: [String]) async throws -> Data {
        guard device.isReady else { throw DeviceHubError.deviceNotReady(L("Connect the Android device first.")) }
        let adb = try await DeviceHub.shared.androidADBPath()
        return try await AndroidEmulators.run(adb, ["-s", device.serial] + arguments, timeout: .seconds(20))
    }
}
