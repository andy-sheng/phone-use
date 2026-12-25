import Foundation

/// Creates iOS simulators and Android emulators from one list of system versions and models.
public enum SimulatorCreation {
    public struct Options: Sendable {
        public var runtimes: [SimulatorLifecycle.Runtime] = []
        /// Why a platform offers nothing, for example because its developer tools are not installed.
        public var problems: [(platform: String, reason: String)] = []
    }

    /// What this Mac can create. Someone may have only Xcode or only the Android SDK, so this fails
    /// for neither.
    public static func options() async -> Options {
        async let apple = attempt { try await SimulatorLifecycle.creationOptions() }
        async let android = attempt { try await AndroidEmulatorLifecycle.creationOptions() }
        var options = Options()
        for (platform, result) in await [("iOS", apple), ("Android", android)] {
            switch result {
            case .success(let runtimes): options.runtimes += runtimes
            case .failure(let error): options.problems.append((platform, String(describing: error)))
            }
        }
        return options
    }

    /// Returns the exact discovery identifier. Creation leaves the simulator shut down.
    public static func create(name: String?, deviceType: String, runtime: String) async throws -> String {
        try await AndroidEmulatorLifecycle.isRuntime(runtime)
            ? AndroidEmulatorLifecycle.create(name: name, deviceType: deviceType, runtime: runtime)
            : SimulatorLifecycle.create(name: name, deviceType: deviceType, runtime: runtime)
    }

    private static func attempt(_ body: () async throws -> [SimulatorLifecycle.Runtime]) async -> Result<[SimulatorLifecycle.Runtime], Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }
}
