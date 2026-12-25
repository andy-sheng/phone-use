import Darwin
import Foundation

/// Android Virtual Devices from the Android SDK: finding the tools and files, and starting them.
/// The daemon lists a booted emulator as an ordinary adb device (`android:emulator-5554`) and any
/// other installed AVD as `avd:<name>`.
public enum AndroidEmulators {
    public static let idPrefix = "avd:"

    /// The SDK's emulator tool, from `ANDROID_HOME`, `ANDROID_SDK_ROOT`, the SDK that holds adb, or
    /// Android Studio's default SDK.
    static func emulatorPath(adb: String?, environment: [String: String] = ProcessInfo.processInfo.environment,
                             home: String = NSHomeDirectory(),
                             isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        var roots = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { environment[$0] }.filter { !$0.isEmpty }
        if let adb {
            // <sdk>/platform-tools/adb
            roots.append(URL(fileURLWithPath: adb).resolvingSymlinksInPath()
                .deletingLastPathComponent().deletingLastPathComponent().path)
        }
        roots.append(home + "/Library/Android/sdk")
        return roots.map { $0 + "/emulator/emulator" }.first(where: isExecutable)
    }

    /// AVD names are letters, digits, dots, underscores and hyphens; anything else in the emulator's
    /// output is a log line.
    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && !name.hasPrefix("-") &&
            name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// The AVD a running emulator runs, from its console or, failing that, from Android.
    static func avdName(serial: String, adb: String) async -> String? {
        if let output = try? await run(adb, ["-s", serial, "emu", "avd", "name"], timeout: .seconds(3)),
           let name = lines(output).first, name != "OK", isValidName(name) {
            return name
        }
        for property in ["ro.boot.qemu.avd_name", "ro.kernel.qemu.avd_name"] {
            if let output = try? await run(adb, ["-s", serial, "shell", "getprop", property], timeout: .seconds(3)),
               let name = lines(output).first, isValidName(name) {
                return name
            }
        }
        return nil
    }

    /// The serial of the emulator that runs an AVD, booted or not.
    private static func serial(of name: String, adb: String) async throws -> String? {
        for line in try lines(await run(adb, ["devices"], timeout: .seconds(5))) {
            guard let serial = line.split(whereSeparator: \.isWhitespace).first.map(String.init),
                  serial.hasPrefix("emulator-") else { continue }
            if await avdName(serial: serial, adb: adb) == name { return serial }
        }
        return nil
    }

    private static func hasBooted(serial: String, adb: String) async -> Bool {
        let output = try? await run(adb, ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: .seconds(3))
        return output.flatMap { lines($0).first } == "1"
    }

    /// Starts an AVD on the Mac, or joins one that is starting, and waits until Android has booted.
    /// Returns the booted device's identifier, such as `android:emulator-5554`. The emulator keeps
    /// running when the caller goes away.
    public static func start(_ device: DeviceSummary) async throws -> String {
        guard let name = device.avd else { throw DeviceHubError.capabilityUnavailable(L("Managing this device as an Android emulator")) }
        let adb = try await DeviceHub.shared.androidADBPath()
        guard let emulator = emulatorPath(adb: adb) else {
            throw DeviceHubError.capabilityUnavailable(L("The Android SDK emulator tool (not found on the Mac)"))
        }
        return try await start(name, emulator: emulator, adb: adb,
                               logDirectory: PhoneUseConfiguration.current.logDirectory)
    }

    static func start(_ name: String, emulator: String, adb: String, logDirectory: URL,
                      timeout: Duration = .seconds(240)) async throws -> String {
        guard isValidName(name) else { throw DeviceHubError.deviceNotFound(name) }
        let log = logDirectory.appendingPathComponent("emulator-\(name).log")
        var process: Process?
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let serial = try await serial(of: name, adb: adb) {
                if await hasBooted(serial: serial, adb: adb) { return "android:" + serial }
            } else if let process {
                if !process.isRunning { throw failure(name, log: log) }
            } else if AVDFiles(name: name)?.emulatorPID == nil {
                // Neither started elsewhere nor still shutting down.
                process = try launches.process(for: name) { try launch(name, emulator: emulator, log: log) }
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw DeviceHubError.timeout(L("waiting for the Android emulator \(name) to start"))
    }

    private static let launches = Launches()

    /// The emulators this process started: clients that start the same AVD share one emulator.
    private final class Launches: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [String: Process] = [:]

        func process(for name: String, launch: () throws -> Process) rethrows -> Process {
            try lock.withLock {
                if let process = processes[name], process.isRunning { return process }
                let process = try launch()
                processes[name] = process
                return process
            }
        }
    }

    /// Like an iOS simulator, the emulator opens no window of its own: this app shows its screen.
    private static func launch(_ name: String, emulator: String, log: URL) throws -> Process {
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try? FileHandle(forWritingTo: log)
        defer { try? output?.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: emulator)
        process.arguments = ["-avd", name, "-qt-hide-window"]
        process.currentDirectoryURL = URL(fileURLWithPath: emulator).deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = output ?? FileHandle.nullDevice
        try process.run()
        Diagnostics.record("android.emulator.start", ["avd": name])
        return process
    }

    private static func failure(_ name: String, log: URL) -> DeviceHubError {
        let output = (try? Data(contentsOf: log)) ?? Data()
        let detail = lines(output).filter { $0.contains("ERROR") || $0.contains("FATAL") }.suffix(3).joined(separator: "\n")
        guard !detail.isEmpty else { return .serviceFailed(L("The Android emulator \(name) did not start")) }
        return .serviceFailed(L("The Android emulator \(name) did not start: \(detail)"))
    }

    static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:],
                    timeout: Duration) async throws -> Data {
        try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask { try await HostCommand.run(executable, arguments, environment: environment) }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let result = try await group.next(), let data = result else {
                throw DeviceHubError.timeout("running \(URL(fileURLWithPath: executable).lastPathComponent)")
            }
            return data
        }
    }
}

/// The files of an installed AVD: `<name>.ini` in the AVD home names its folder, which by default
/// sits beside the ini file.
struct AVDFiles {
    let name: String
    let ini: URL
    let folder: URL

    init?(name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
          home: String = NSHomeDirectory()) {
        guard AndroidEmulators.isValidName(name) else { return nil }
        for avdHome in Self.homes(environment: environment, home: home) {
            let ini = avdHome.appendingPathComponent("\(name).ini")
            let path = (try? String(contentsOf: ini, encoding: .utf8)).flatMap { AVDConfig($0)["path"] }
            for candidate in [path.map { URL(fileURLWithPath: $0) }, avdHome.appendingPathComponent("\(name).avd")].compactMap({ $0 }) {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    self.name = name
                    self.ini = ini
                    folder = URL(fileURLWithPath: candidate.path, isDirectory: true)
                    return
                }
            }
        }
        return nil
    }

    private static func homes(environment: [String: String], home: String) -> [URL] {
        var homes: [String] = []
        if let avdHome = environment["ANDROID_AVD_HOME"], !avdHome.isEmpty { homes.append(avdHome) }
        if let userHome = environment["ANDROID_USER_HOME"], !userHome.isEmpty { homes.append(userHome + "/avd") }
        homes.append(home + "/.android/avd")
        return homes.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Whether the SDK's tools would find anything under this name, even a broken AVD.
    static func isTaken(_ name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                        home: String = NSHomeDirectory()) -> Bool {
        homes(environment: environment, home: home).contains { avdHome in
            ["ini", "avd"].contains { FileManager.default.fileExists(atPath: avdHome.appendingPathComponent("\(name).\($0)").path) }
        }
    }

    var config: URL { folder.appendingPathComponent("config.ini") }

    /// The live emulator process that holds this AVD. One that crashed leaves its lock behind.
    var emulatorPID: pid_t? {
        guard let text = try? String(contentsOf: folder.appendingPathComponent("hardware-qemu.ini.lock"), encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))), pid > 0
        else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).contains("qemu") else { return nil }
        return pid
    }
}

/// The `key=value` lines of an AVD's ini files, kept in order.
struct AVDConfig {
    private(set) var text: String

    init(_ text: String) { self.text = text }

    private static func key(_ line: Substring) -> String? {
        line.firstIndex(of: "=").map { line[..<$0].trimmingCharacters(in: .whitespaces) }
    }

    subscript(key: String) -> String? {
        get {
            text.split(whereSeparator: \.isNewline).first { Self.key($0) == key }
                .map { $0.drop { $0 != "=" }.dropFirst().trimmingCharacters(in: .whitespaces) }
        }
        set {
            var lines = text.split(whereSeparator: \.isNewline)
            let index = lines.firstIndex { Self.key($0) == key } ?? lines.endIndex
            lines.removeAll { Self.key($0) == key }
            if let newValue { lines.insert("\(key)=\(newValue)", at: min(index, lines.endIndex)) }
            text = lines.joined(separator: "\n") + "\n"
        }
    }
}

extension DeviceSummary {
    /// The AVD of an installed Android emulator that has not booted and can be started.
    public var stoppedAVDName: String? {
        guard isAndroid, udid.hasPrefix(AndroidEmulators.idPrefix) else { return nil }
        return String(udid.dropFirst(AndroidEmulators.idPrefix.count))
    }

    /// An emulator adb lists, booted or not.
    var isAndroidEmulator: Bool { isAndroid && udid.hasPrefix("android:emulator-") }
    var serial: String { udid.hasPrefix("android:") ? String(udid.dropFirst("android:".count)) : udid }
}
