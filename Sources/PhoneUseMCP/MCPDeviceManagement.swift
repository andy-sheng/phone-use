import AppKit
import PhoneUseKit

enum MCPManagement: String, CaseIterable {
    case available = "list_management_actions"
    case start = "start_simulator", shutdown = "shutdown_simulator", restart = "restart_device"
    case rename = "rename_device", erase = "erase_simulator", remove = "delete_simulator"
    case hibernate = "hibernate_simulator", deleteSnapshot = "delete_simulator_snapshot"
    case finder = "show_device_in_finder", unpair = "unpair_device"
    case sysdiagnose = "collect_sysdiagnose", carPlay = "open_carplay_simulator"

    var description: String {
        switch self {
        case .available: "List management tools available for the specified device in its current state."
        case .start: "Boot a shut down iOS simulator or Android emulator and wait for boot to complete. For a hibernated simulator (connection: snapshot), create a simulator from its snapshot, restore its apps and data, and boot it. Returns the device identifier to use next: a resumed simulator has a new simulator: identifier, and a booted emulator has an android:emulator- identifier in place of avd:."
        case .hibernate: "Save the apps installed on a simulator, with their sandbox and app group data, as a snapshot, then delete the simulator to free disk space. System settings, keychain items, photos and other system data are not kept: resuming creates a fresh simulator and installs the apps again. Shuts it down first and ends its preview and recordings. It reappears in list_devices with connection: snapshot; start_simulator resumes it. A simulator resumed from a snapshot updates that snapshot. Optional name names the snapshot."
        case .deleteSnapshot: "Permanently delete the explicitly identified hibernated simulator's snapshot (connection: snapshot) from this Mac."
        case .shutdown: "Shut down a booted simulator or a running Android emulator. Ends its preview and active recordings. Returns the device identifier to use next; an emulator that is off is listed as avd:<name>."
        case .restart: "Restart a booted simulator, supported iPhone/iPad, or Android device or emulator. Ends its preview and active recordings."
        case .rename: "Rename the selected simulator, Android emulator, hibernated simulator or supported iPhone/iPad. Identifiers stay the same."
        case .erase: "Erase all apps, content and settings on the explicitly identified simulator or Android emulator. A running emulator is shut down first and stays off."
        case .remove: "Permanently delete the explicitly identified simulator or Android emulator and its data from this Mac."
        case .finder: "Open the selected Apple device's directory, an Android emulator's AVD folder, or a hibernated simulator's snapshot folder, in Finder on the host Mac and return its local path."
        case .unpair: "Remove the specified iPhone/iPad's Xcode pairing with this Mac."
        case .sysdiagnose: "Collect sysdiagnose from a supported iPhone/iPad, or an adb bug report zip from an Android 7+ device or emulator, into an existing absolute directory on the Mac. May take several minutes."
        case .carPlay: "Open the installed CarPlay Simulator on the Mac for a ready USB-connected iPhone."
        }
    }

    var disruptive: Bool { [.shutdown, .restart, .erase, .remove, .unpair, .hibernate, .deleteSnapshot].contains(self) }
    var needsIdentifier: Bool { [.erase, .remove, .unpair, .hibernate, .deleteSnapshot].contains(self) }

    @MainActor static func available(for device: DeviceSummary) async -> Set<Self> {
        if device.isHibernated {
            guard SimulatorSnapshots.isEnabled, let snapshot = SimulatorSnapshots.snapshot(for: device), !snapshot.isBusy else { return [] }
            return [.start, .rename, .finder, .deleteSnapshot]
        }
        if device.isSimulator {
            guard await SimulatorLifecycle.isAvailable(for: device) else { return [] }
            var operations = Set<Self>()
            if device.canStartSimulator { operations.insert(.start) }
            if device.isReady { operations.formUnion([.shutdown, .restart]) }
            if ["Booted", "Shutdown"].contains(device.simulatorState) {
                operations.formUnion([.rename, .erase, .remove, .finder])
                if SimulatorSnapshots.isEnabled { operations.insert(.hibernate) }
            }
            return operations
        }
        if device.isAndroid {
            let mapping: [AndroidDeviceManagement.Action: Self] = [.restart: .restart, .shutDown: .shutdown,
                                                                   .showInFinder: .finder, .collectBugReport: .sysdiagnose,
                                                                   .start: .start, .rename: .rename, .erase: .erase, .remove: .remove]
            return Set(AndroidDeviceManagement.availableActions(for: device).compactMap { mapping[$0] })
        }
        let actions = await IOSDeviceManagement.availableActions(for: device)
        let mapping: [IOSDeviceManagement.Action: Self] = [.rename: .rename, .restart: .restart, .unpair: .unpair,
                                                             .collectSysdiagnose: .sysdiagnose, .showInFinder: .finder]
        var operations = Set(actions.compactMap { mapping[$0] })
        if device.isReady, device.isWired, !device.isPad, carPlayURL != nil { operations.insert(.carPlay) }
        return operations
    }

    @MainActor private static var carPlayURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.CarPlaySimulator")
    }

    @MainActor func execute(_ device: DeviceSummary, name: String?, directory: URL?,
                            recordings: MCPRecordings, workspace: MCPWorkspaceAccess?) async throws -> [String: Any] {
        let available = await Self.available(for: device)
        var output: [String: Any] = ["device": device.udid, "operation": rawValue]
        if self == .available {
            output["actions"] = available.map(\.rawValue).sorted()
            return try mcpObject(output)
        }
        guard available.contains(self) else {
            throw ToolFailure(message: "\(rawValue) is unavailable for \(device.name) in state \(device.state.rawValue).")
        }
        if disruptive || self == .start {
            if let movie = try await recordings.finish(for: device.id) { output["saved_recording"] = movie.metadata }
            await workspace?.endPreview(device)
            await ScreenFeedCenter.shared.terminate(deviceID: device.id)
            await DeviceHub.shared.closeSession(for: device.id)
        }
        if device.isHibernated { return try await executeSnapshot(device, name: name, output: output) }
        switch self {
        case .start:
            if device.isAndroid {
                let id = try await AndroidEmulators.start(device)
                try await DeviceHub.shared.waitUntilReady(id)
                output["device"] = id
            } else {
                try await SimulatorLifecycle.start(device)
            }
        case .shutdown:
            if device.isAndroid { try await AndroidDeviceManagement.shutDown(device) }
            else { try await SimulatorLifecycle.shutDown(device) }
            if let avd = device.avd { output["device"] = AndroidEmulators.idPrefix + avd }
        case .restart:
            if device.isAndroid { try await AndroidDeviceManagement.restart(device) }
            else if device.isSimulator { try await SimulatorLifecycle.restart(device) }
            else { try await IOSDeviceManagement.restart(device) }
        case .rename:
            guard let name else { throw ToolFailure(message: "Missing name.") }
            if device.isAndroid { try await AndroidEmulatorLifecycle.rename(device, to: name) }
            else if device.isSimulator { try await SimulatorLifecycle.rename(device, to: name) }
            else { try await IOSDeviceManagement.rename(device, to: name) }
        case .erase:
            if device.isAndroid { try await AndroidEmulatorLifecycle.erase(device) }
            else { try await SimulatorLifecycle.erase(device) }
            if let avd = device.avd { output["device"] = AndroidEmulators.idPrefix + avd }
        case .remove:
            if device.isAndroid { try await AndroidEmulatorLifecycle.remove(device) }
            else { try await SimulatorLifecycle.remove(device) }
        case .hibernate:
            let result = try await SimulatorSnapshots.hibernate(device, name: name)
            output.merge(Self.fields(result.snapshot)) { _, new in new }
            output["device"] = result.snapshot.deviceID
            output["hibernated_device"] = device.udid
            output["freed_bytes"] = result.freedBytes
            output["stored_bytes"] = result.storedBytes
            if !result.skipped.isEmpty { output["skipped_unreadable_files"] = result.skipped }
        case .deleteSnapshot: break
        case .unpair: try await IOSDeviceManagement.unpairFromXcode(device)
        case .finder:
            let url = try await device.isAndroid ? AndroidDeviceManagement.directory(for: device)
                : device.isSimulator ? SimulatorLifecycle.directory(for: device) : IOSDeviceManagement.directory(for: device)
            guard NSWorkspace.shared.open(url) else { throw ToolFailure(message: "Finder could not open \(url.path).") }
            output["local_path"] = url.path
        case .sysdiagnose:
            var isDirectory: ObjCBool = false
            guard let directory, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ToolFailure(message: "Choose an existing destination directory on the Mac.")
            }
            if device.isAndroid {
                output["local_path"] = try await AndroidDeviceManagement.collectBugReport(device, in: directory).path
            } else {
                try await IOSDeviceManagement.collectSysdiagnose(device, in: directory)
            }
            output["directory"] = directory.path
        case .carPlay:
            guard let url = Self.carPlayURL else { throw ToolFailure(message: "CarPlay Simulator is unavailable.") }
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        case .available: break
        }
        return try mcpObject(output)
    }

    @MainActor private func executeSnapshot(_ device: DeviceSummary, name: String?, output: [String: Any]) async throws -> [String: Any] {
        var output = output
        switch self {
        case .start:
            let result = try await SimulatorSnapshots.resume(device)
            output.merge(Self.fields(result.snapshot)) { _, new in new }
            output["device"] = result.device
            output["resumed_from"] = device.udid
            if result.runtimeBuildChanged { output["runtime_build_changed"] = true }
            output["next"] = "Call select_device and connect_device with device \(result.device). Call hibernate_simulator with it when finished to free disk space again."
            // Discovery lists a new simulator within a few seconds; wait so the next call finds it.
            try await DeviceHub.shared.waitUntilReady(result.device)
        case .rename:
            guard let name else { throw ToolFailure(message: "Missing name.") }
            try await SimulatorSnapshots.rename(device, to: name)
        case .finder:
            guard let snapshot = SimulatorSnapshots.snapshot(for: device) else { throw DeviceHubError.deviceNotFound(device.udid) }
            guard NSWorkspace.shared.open(snapshot.directory) else { throw ToolFailure(message: "Finder could not open \(snapshot.directory.path).") }
            output["local_path"] = snapshot.directory.path
        case .deleteSnapshot:
            try await SimulatorSnapshots.delete(device)
            output["deleted"] = true
        default:
            throw ToolFailure(message: "\(rawValue) is unavailable for hibernated simulators.")
        }
        return try mcpObject(output)
    }

    /// Snapshot details for list_devices rows and hibernation results.
    static func fields(_ snapshot: SimulatorSnapshot) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        var fields: [String: Any] = [
            "snapshot": snapshot.deviceID, "snapshot_name": snapshot.name,
            "snapshot_bytes": snapshot.totalBytes, "snapshot_shared_bytes": snapshot.pooledBytes, "snapshot_data_bytes": snapshot.dataSize,
            "hibernated_at": formatter.string(from: snapshot.hibernatedAt), "snapshot_path": snapshot.directory.path,
            "apps": snapshot.apps.map { app -> [String: Any] in
                var row: [String: Any] = ["bundle_id": app.bundleID, "name": app.name]
                if let version = app.version { row["version"] = version }
                return row
            },
        ]
        if let build = snapshot.runtimeBuild { fields["runtime_build"] = build }
        return fields
    }
}

func mcpObject(_ object: [String: Any]) throws -> [String: Any] {
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return ["content": [mcpText(String(decoding: data, as: UTF8.self))], "structuredContent": object]
}
