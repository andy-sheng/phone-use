import Foundation

/// Device actions for Android devices and emulators, through the same adb as the daemon: the
/// counterparts of the Xcode actions on an iPhone (restart, sysdiagnose, its folder) and of
/// shutting down a simulator.
public enum AndroidDeviceManagement {
    public enum Action: Hashable, Sendable {
        case restart, shutDown, showInFinder, collectBugReport
    }

    public static func availableActions(for device: DeviceSummary) -> Set<Action> {
        guard device.isAndroid, device.isReady, device.stoppedAVDName == nil else { return [] }
        var actions: Set<Action> = [.restart]
        // `adb bugreport <directory>` writes a zip from Android 7; earlier ones print text.
        if device.osMajorVersion == 0 || device.osMajorVersion >= 7 { actions.insert(.collectBugReport) }
        if device.isAndroidEmulator { actions.formUnion([.shutDown, .showInFinder]) }
        return actions
    }

    public static func restart(_ device: DeviceSummary) async throws {
        _ = try await adb(device, ["reboot"], timeout: .seconds(30))
    }

    /// Closes the emulator on the Mac, as its window's power button does.
    public static func shutDown(_ device: DeviceSummary) async throws {
        guard device.isAndroidEmulator else { throw DeviceHubError.capabilityUnavailable(L("Shutting down a physical Android device")) }
        _ = try await adb(device, ["emu", "kill"], timeout: .seconds(15))
    }

    /// Saves a bug report zip into `folder` and returns it. Takes a minute or more.
    public static func collectBugReport(_ device: DeviceSummary, in folder: URL) async throws -> URL {
        let before = Set(zips(in: folder))
        _ = try await adb(device, ["bugreport", folder.path], timeout: .seconds(900))
        guard let report = zips(in: folder).first(where: { !before.contains($0) }) else {
            throw DeviceHubError.serviceFailed(L("adb did not save a bug report in \(folder.path)"))
        }
        return report
    }

    /// The emulator's AVD folder on this Mac, with its disk images and settings.
    public static func directory(for device: DeviceSummary) async throws -> URL {
        guard device.isAndroidEmulator else { throw DeviceHubError.capabilityUnavailable(L("A Mac folder for a physical Android device")) }
        let adb = try await DeviceHub.shared.androidADBPath()
        guard let name = await AndroidEmulators.avdName(serial: device.serial, adb: adb) else {
            throw DeviceHubError.serviceFailed(L("The emulator did not report its AVD name"))
        }
        guard let folder = avdDirectory(name: name) else {
            throw DeviceHubError.serviceFailed(L("The folder of AVD \(name) was not found"))
        }
        return folder
    }

    /// `<name>.ini` in the AVD home names the folder; by default it sits beside the ini file.
    static func avdDirectory(name: String, environment: [String: String] = ProcessInfo.processInfo.environment,
                             home: String = NSHomeDirectory()) -> URL? {
        guard AndroidEmulators.isValidName(name) else { return nil }
        var homes: [String] = []
        if let avdHome = environment["ANDROID_AVD_HOME"], !avdHome.isEmpty { homes.append(avdHome) }
        if let userHome = environment["ANDROID_USER_HOME"], !userHome.isEmpty { homes.append(userHome + "/avd") }
        homes.append(home + "/.android/avd")
        for avdHome in homes {
            let ini = URL(fileURLWithPath: avdHome).appendingPathComponent("\(name).ini")
            let path = (try? String(contentsOf: ini, encoding: .utf8))?.split(whereSeparator: \.isNewline)
                .first { $0.hasPrefix("path=") }.map { String($0.dropFirst("path=".count)) }
            for candidate in [path, avdHome + "/\(name).avd"].compactMap({ $0 }) {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory), isDirectory.boolValue {
                    return URL(fileURLWithPath: candidate, isDirectory: true)
                }
            }
        }
        return nil
    }

    private static func adb(_ device: DeviceSummary, _ arguments: [String], timeout: Duration) async throws -> Data {
        guard device.isAndroid, device.stoppedAVDName == nil else { throw DeviceHubError.capabilityUnavailable(L("adb on this device")) }
        let adb = try await DeviceHub.shared.androidADBPath()
        return try await AndroidEmulators.run(adb, ["-s", device.serial] + arguments, timeout: timeout)
    }

    private static func zips(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "zip" }
    }
}
