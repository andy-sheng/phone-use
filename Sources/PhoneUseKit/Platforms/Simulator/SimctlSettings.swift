import Foundation

/// Simulator settings through `xcrun simctl`, for an Xcode whose `devicectl` has no device settings.
struct SimctlSettings: DeviceSettingsBackend {
    typealias Settings = DeviceSettings

    /// The simulator's UDID.
    let identifier: String
    var displayIdentifier: String? = nil
    var source: Settings.Source { .simctl }
    var canRecord: Bool { SimulatorTools.developerDirectory() != nil }

    private func simctl(_ arguments: [String]) async throws -> String {
        guard let developer = SimulatorTools.developerDirectory() else {
            throw DeviceHubError.serviceFailed(L("Xcode is required to change simulator settings"))
        }
        return try await SimulatorTools.simctl(arguments, developerDirectory: developer)
    }

    func appearance() async throws -> Settings.Appearance {
        async let style = simctl(["ui", identifier, "appearance"])
        async let contrast = simctl(["ui", identifier, "increase_contrast"])
        async let size = simctl(["ui", identifier, "content_size"])
        var appearance = Settings.Appearance()
        // simctl answers "unsupported" or "unknown" for settings the runtime does not offer.
        appearance.style = Settings.InterfaceStyle(rawValue: (try? await style) ?? "")
        switch try? await contrast {
        case "enabled"?: appearance.increaseContrast = true
        case "disabled"?: appearance.increaseContrast = false
        default: break
        }
        appearance.textSize = Settings.TextSize(rawValue: (try? await size) ?? "")
        return appearance
    }

    func apply(_ change: Settings.AppearanceChange) async throws {
        switch change {
        case .style(let style): try await simctl(["ui", identifier, "appearance", style.rawValue])
        case .increaseContrast(let on): try await simctl(["ui", identifier, "increase_contrast", on ? "enabled" : "disabled"])
        case .textSize(let size): try await simctl(["ui", identifier, "content_size", size.rawValue])
        default: throw Self.unsupported("\(change)")
        }
    }

    func locations() async throws -> [Settings.Location] {
        Settings.Location.presets
    }

    func simulate(_ location: Settings.Location?) async throws {
        switch location?.kind {
        case .coordinate(let latitude, let longitude)?:
            try await simctl(["location", identifier, "set", "\(latitude),\(longitude)"])
        case .scenario?:
            throw Self.unsupported(L("Location scenarios"))
        case nil:
            try await simctl(["location", identifier, "clear"])
        }
    }

    /// Moves the simulator along waypoints at a steady speed, reporting speed and course with each fix.
    func move(along waypoints: [LocationCoordinate], metersPerSecond speed: Double) async throws {
        // After "--", so a southern latitude is not taken for an option.
        let points = waypoints.map { "\($0.latitude),\($0.longitude)" }
        _ = try await simctl(["location", identifier, "start", "--speed=\(speed)", "--interval=1", "--"] + points)
    }

    func startRecording(to destination: URL) throws -> ScreenRecording {
        guard let developer = SimulatorTools.developerDirectory() else { throw Self.unsupported(L("Screen recording")) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        var arguments = ["simctl", "io", identifier, "recordVideo", "--codec=h264", "--force"]
        if let displayIdentifier { arguments += ["--display", displayIdentifier] }
        process.arguments = arguments + [destination.path]
        process.environment = ProcessInfo.processInfo.environment.merging(["DEVELOPER_DIR": developer]) { $1 }
        process.standardInput = FileHandle.nullDevice
        return try ScreenRecording(process: process, destination: destination)
    }
}
