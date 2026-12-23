import Foundation

/// Android Virtual Devices from the Android SDK: listing the ones not running and starting them.
/// A running emulator is an ordinary adb device (`android:emulator-5554`); one that is not running
/// is listed as `avd:<name>` so it can be started.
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

    static func installedNames(emulator: String) async throws -> [String] {
        let output = try await run(emulator, ["-list-avds"], timeout: .seconds(10))
        return lines(output).filter(isValidName)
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

    /// Serials of the emulators adb knows about, booted or not.
    static func runningSerials(adb: String) async throws -> [String] {
        try lines(await run(adb, ["devices"], timeout: .seconds(5))).compactMap { line in
            let serial = line.split(whereSeparator: \.isWhitespace).first.map(String.init)
            return serial?.hasPrefix("emulator-") == true ? serial : nil
        }
    }

    /// Starts the AVD on the Mac and waits until Android has booted. Returns the device's identifier,
    /// such as `android:emulator-5554`. The emulator keeps running when the caller goes away.
    static func start(_ name: String, emulator: String, adb: String, logDirectory: URL,
                      timeout: Duration = .seconds(240)) async throws -> String {
        guard isValidName(name) else { throw DeviceHubError.deviceNotFound(name) }
        let before = try await runningSerials(adb: adb)
        for serial in before where await avdName(serial: serial, adb: adb) == name {
            // Already running, perhaps started on the Mac a moment ago.
            return try await waitForBoot(serial: serial, adb: adb, process: nil, log: nil, name: name, timeout: timeout)
        }
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let log = logDirectory.appendingPathComponent("emulator-\(name).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try? FileHandle(forWritingTo: log)
        defer { try? output?.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: emulator)
        process.arguments = ["-avd", name]
        process.currentDirectoryURL = URL(fileURLWithPath: emulator).deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output ?? FileHandle.nullDevice
        process.standardError = output ?? FileHandle.nullDevice
        try process.run()
        Diagnostics.record("android.emulator.start", ["avd": name])
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            for serial in try await runningSerials(adb: adb) where !before.contains(serial) {
                if await avdName(serial: serial, adb: adb) == name {
                    return try await waitForBoot(serial: serial, adb: adb, process: process, log: log, name: name,
                                                 timeout: deadline - .now)
                }
            }
            if !process.isRunning { throw failure(name, log: log) }
            try await Task.sleep(for: .seconds(1))
        }
        throw DeviceHubError.timeout(L("waiting for the Android emulator \(name) to start"))
    }

    private static func waitForBoot(serial: String, adb: String, process: Process?, log: URL?, name: String,
                                    timeout: Duration) async throws -> String {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let output = try? await run(adb, ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: .seconds(3)),
               lines(output).first == "1" {
                return "android:" + serial
            }
            if let process, !process.isRunning { throw failure(name, log: log) }
            try await Task.sleep(for: .seconds(1))
        }
        throw DeviceHubError.timeout(L("waiting for the Android emulator \(name) to finish booting"))
    }

    private static func failure(_ name: String, log: URL?) -> DeviceHubError {
        let detail = log.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            .map { lines(Data($0.utf8)).filter { $0.contains("ERROR") || $0.contains("FATAL") }.suffix(3).joined(separator: "\n") }
        guard let detail, !detail.isEmpty else { return .serviceFailed(L("The Android emulator \(name) did not start")) }
        return .serviceFailed(L("The Android emulator \(name) did not start: \(detail)"))
    }

    private static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    static func run(_ executable: String, _ arguments: [String], timeout: Duration) async throws -> Data {
        try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask { try await HostCommand.run(executable, arguments) }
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

/// Installed AVDs that no emulator runs, for remote clients to start. Lists from cached results
/// at once and refreshes them in the background.
@MainActor
final class AndroidEmulatorCatalog {
    private let adbPath: @MainActor () async throws -> String
    private var installed: [String] = []
    private var installedAt: ContinuousClock.Instant?
    private var namesBySerial: [String: String] = [:]

    init(adbPath: @escaping @MainActor () async throws -> String) {
        self.adbPath = adbPath
    }

    /// `devices` followed by every installed AVD no listed emulator runs.
    func listing(_ devices: [DeviceSummary]) -> [DeviceSummary] {
        let running = Set(devices.compactMap { $0.isAndroidEmulator ? namesBySerial[$0.serial] : nil })
        // Until every running emulator's AVD is known, a stopped row could be one that runs.
        let unknown = devices.contains { $0.isAndroidEmulator && namesBySerial[$0.serial] == nil }
        guard !unknown else { return devices }
        return devices + installed.filter { !running.contains($0) }.map(DeviceSummary.init(avd:))
    }

    /// Re-reads installed AVDs (at most every 30 seconds) and the AVDs of newly listed emulators.
    /// Returns whether `listing` changed.
    func refresh(_ devices: [DeviceSummary]) async -> Bool {
        let before = listing(devices)
        guard let adb = try? await adbPath() else { return false }
        if installedAt.map({ ContinuousClock.now - $0 > .seconds(30) }) ?? true,
           let emulator = AndroidEmulators.emulatorPath(adb: adb) {
            installed = (try? await AndroidEmulators.installedNames(emulator: emulator)) ?? installed
            installedAt = .now
        }
        let serials = devices.filter(\.isAndroidEmulator).map(\.serial)
        namesBySerial = namesBySerial.filter { serials.contains($0.key) }
        // An emulator whose AVD cannot be read yet (still booting) is recorded with an empty name,
        // so the other stopped AVDs are listed meanwhile, and is asked again on the next refresh.
        for serial in serials where namesBySerial[serial]?.isEmpty ?? true {
            namesBySerial[serial] = await AndroidEmulators.avdName(serial: serial, adb: adb) ?? ""
        }
        return listing(devices) != before
    }
}

extension DeviceSummary {
    /// The AVD of an Android emulator that is not running and can be started.
    public var stoppedAVDName: String? {
        guard isAndroid, udid.hasPrefix(AndroidEmulators.idPrefix) else { return nil }
        return String(udid.dropFirst(AndroidEmulators.idPrefix.count))
    }

    var isAndroidEmulator: Bool { isAndroid && udid.hasPrefix("android:emulator-") }
    var serial: String { udid.hasPrefix("android:") ? String(udid.dropFirst("android:".count)) : udid }
}
