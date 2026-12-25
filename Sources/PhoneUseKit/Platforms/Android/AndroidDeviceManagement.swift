import Foundation

/// Device actions for Android devices and emulators, through the same adb as the daemon: the
/// counterparts of the Xcode actions on an iPhone (restart, sysdiagnose, its folder) and of the
/// power and file actions on a simulator.
public enum AndroidDeviceManagement {
    public enum Action: Hashable, Sendable {
        case restart, shutDown, showInFinder, collectBugReport
        /// Only for emulators whose AVD is installed on this Mac.
        case start, rename, erase, remove
    }

    public static func availableActions(for device: DeviceSummary) -> Set<Action> {
        if device.stoppedAVDName != nil {
            var actions: Set<Action> = [.showInFinder, .rename]
            if device.canStartSimulator { actions.insert(.start) }
            if device.simulatorState == "Shutdown" { actions.formUnion([.erase, .remove]) }
            return actions
        }
        guard device.isAndroid, device.isReady else { return [] }
        var actions: Set<Action> = [.restart]
        // `adb bugreport <directory>` writes a zip from Android 7; earlier ones print text.
        if device.osMajorVersion == 0 || device.osMajorVersion >= 7 { actions.insert(.collectBugReport) }
        if device.isAndroidEmulator { actions.formUnion([.shutDown, .showInFinder]) }
        if device.avd != nil { actions.formUnion([.rename, .erase, .remove]) }
        return actions
    }

    public static func restart(_ device: DeviceSummary) async throws {
        _ = try await adb(device, ["reboot"], timeout: .seconds(30))
    }

    /// Closes the emulator on the Mac, as its window's power button does, and waits until it has
    /// saved its state and quit.
    public static func shutDown(_ device: DeviceSummary) async throws {
        guard device.isAndroidEmulator else { throw DeviceHubError.capabilityUnavailable(L("Shutting down a physical Android device")) }
        _ = try await adb(device, ["emu", "kill"], timeout: .seconds(15))
        guard let files = device.avd.flatMap({ AVDFiles(name: $0) }) else { return }
        let deadline = ContinuousClock.now + .seconds(60)
        while files.emulatorPID != nil {
            guard ContinuousClock.now < deadline else { throw DeviceHubError.timeout(L("waiting for \(device.name) to shut down")) }
            try await Task.sleep(for: .milliseconds(300))
        }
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
        guard device.isAndroidEmulator || device.stoppedAVDName != nil else {
            throw DeviceHubError.capabilityUnavailable(L("A Mac folder for a physical Android device"))
        }
        guard device.avd != nil else { throw DeviceHubError.serviceFailed(L("The emulator did not report its AVD name")) }
        return try AndroidEmulatorLifecycle.files(of: device).folder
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
