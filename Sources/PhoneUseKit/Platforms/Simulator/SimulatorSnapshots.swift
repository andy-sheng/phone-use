import CryptoKit
import Darwin
import Foundation

/// A hibernated simulator: its own data kept as a compressed snapshot while the simulator is deleted.
///
/// The runtime and device type are shared by every simulator and can be installed again, so a
/// snapshot holds only the device directory beside `device.plist`. Resuming creates a simulator of
/// the same model and runtime (with a new UDID), restores that data, boots it and reinstalls its apps
/// from their own bundles so iOS registers them at the new device path.
public struct SimulatorSnapshot: Hashable, Identifiable, Sendable {
    public static let connection = "snapshot"
    public static let prefix = "snapshot:"

    public struct App: Codable, Hashable, Sendable {
        public let bundleID: String
        public let name: String
        public let version: String?
    }

    public let id: String
    public let name: String
    public let deviceType: String
    public let runtime: String
    public let runtimeVersion: String
    public let runtimeBuild: String?
    public let createdAt: Date
    public let hibernatedAt: Date
    /// The snapshot's own compressed archive of small files.
    public let archiveSize: Int64
    /// Compressed large files it uses from the shared pool; other snapshots may use them too.
    public let pooledBytes: Int64
    /// The simulator's own data as it occupied the disk when it hibernated.
    public let dataSize: Int64
    public let apps: [App]
    public let directory: URL
    /// Another hibernation, resumption or change holds the snapshot.
    public let isBusy: Bool
    /// The running simulator that holds the snapshot's live state, as `simulator:<UDID>`.
    public let resumedDevice: String?
    /// A simulator created by a resumption that has not finished.
    let restoringDevice: String?

    /// The identifier `list_devices` and the sidebar use.
    public var deviceID: String { Self.prefix + id }
    /// What the snapshot would occupy on its own.
    public var totalBytes: Int64 { archiveSize + pooledBytes }
    /// Listed as a hibernated device: nothing currently runs from it.
    public var isHibernated: Bool { resumedDevice == nil }
    public var previewImage: URL? {
        let url = directory.appendingPathComponent(SnapshotFiles.preview)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    /// Model name in the daemon's form, such as `iPhone 17 Pro`.
    public var productType: String? { SimulatorSnapshots.productType(deviceType) }
}

public enum SimulatorSnapshots {
    public enum Stage: String, Sendable {
        case capturingPreview, shuttingDown, archiving, verifying, removingSimulator
        case checkingSnapshot, creatingSimulator, restoringData, booting, reinstallingApps
    }

    public struct Location: Equatable, Sendable {
        public let directory: URL
        /// Chosen by the user rather than the default inside the app's support directory.
        public let isCustom: Bool
        /// False while the volume holding the directory is not mounted.
        public let isReachable: Bool
    }

    public struct Hibernation: Sendable {
        public let snapshot: SimulatorSnapshot
        /// Simulator data deleted from the simulator volume.
        public let freedBytes: Int64
        /// Unreadable private caches left out of the snapshot, relative to the simulator's folder.
        public let skipped: [String]
        /// What this hibernation added to the snapshot folder: its own archive and new shared objects.
        public let storedBytes: Int64
    }

    public struct Resumption: Sendable {
        /// The new simulator, as `simulator:<UDID>`.
        public let device: String
        public let snapshot: SimulatorSnapshot
        /// The runtime build differs from the one the snapshot was taken on.
        public let runtimeBuildChanged: Bool
    }

    /// Posted on the main queue when snapshots or their progress change in this process.
    public static let didChangeNotification = Notification.Name("PhoneUseSimulatorSnapshotsDidChange")

    public static var isEnabled: Bool { PhoneUseConfiguration.current.simulatorSnapshots }

    // MARK: Location

    static let locationVariable = "PHONEUSE_SIMULATOR_SNAPSHOT_DIR"
    private static let settingsFile = "simulator-snapshots.json"

    private struct Settings: Codable { var directory: String }

    public static var defaultDirectory: URL {
        PhoneUseConfiguration.current.supportDirectory.appendingPathComponent("Simulator Snapshots", isDirectory: true)
    }

    /// The snapshot directory, or nil when this app does not hibernate simulators. The choice is kept
    /// in the support directory so the app, CLI and MCP bridge agree on it.
    public static func location() -> Location? {
        guard isEnabled else { return nil }
        let environment = ProcessInfo.processInfo.environment[locationVariable] ?? ""
        let saved = (try? Data(contentsOf: settingsURL)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }?.directory
        let custom = [environment, saved ?? ""].first { $0.hasPrefix("/") }
        let directory = custom.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultDirectory
        return Location(directory: directory, isCustom: custom != nil, isReachable: isReachable(directory))
    }

    /// Moves every snapshot into `directory` (nil restores the default) and keeps the choice.
    public static func setLocation(_ directory: URL?) async throws {
        guard let current = location() else { throw DeviceHubError.capabilityUnavailable(L("Simulator snapshots")) }
        let target = (directory ?? defaultDirectory).standardizedFileURL
        guard isReachable(target) else { throw DeviceHubError.serviceFailed(L("The volume for \(target.path) is not mounted.")) }
        if target != current.directory.standardizedFileURL {
            if target.path.hasPrefix(current.directory.standardizedFileURL.path + "/") {
                throw DeviceHubError.serviceFailed(L("Choose a folder outside the current snapshot folder."))
            }
            try await Task.detached { try move(from: current.directory, to: target) }.value
        }
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if directory == nil {
            try? FileManager.default.removeItem(at: settingsURL)
        } else {
            try JSONEncoder().encode(Settings(directory: target.path)).write(to: settingsURL, options: .atomic)
        }
        postChange()
    }

    private static var settingsURL: URL {
        PhoneUseConfiguration.current.supportDirectory.appendingPathComponent(settingsFile)
    }

    /// A folder on another volume must not be recreated on the startup disk while that volume is away.
    static func isReachable(_ directory: URL) -> Bool {
        let components = directory.standardizedFileURL.pathComponents
        guard components.count >= 3, components[1] == "Volumes" else { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: "/Volumes/" + components[2], isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func move(from source: URL, to target: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
        let snapshots = ((try? fileManager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SnapshotFiles.directoryExtension }
        // Hold every snapshot so none is hibernating or resuming while it moves.
        let locks = try snapshots.map { try SnapshotLock.acquire($0) }
        defer { locks.forEach { $0.release() } }
        for snapshot in snapshots where fileManager.fileExists(atPath: target.appendingPathComponent(snapshot.lastPathComponent).path) {
            throw DeviceHubError.serviceFailed(L("\(target.path) already contains \(snapshot.lastPathComponent)."))
        }
        for snapshot in snapshots {
            try fileManager.moveItem(at: snapshot, to: target.appendingPathComponent(snapshot.lastPathComponent))
        }
    }

    // MARK: Listing

    /// Snapshots in the current location, most recently hibernated first. Reads only the files.
    public static func list() -> [SimulatorSnapshot] {
        guard let location = location(), location.isReachable else { return [] }
        return SnapshotEngine.list(store: location.directory, devicesRoot: SnapshotEngine.defaultDevicesRoot)
    }

    /// Adds hibernated rows to a discovery list, hiding a simulator that a resumption is still preparing.
    public static func merging(_ devices: [DeviceSummary]) -> [DeviceSummary] {
        merging(devices, snapshots: list())
    }

    public static func merging(_ devices: [DeviceSummary], snapshots: [SimulatorSnapshot]) -> [DeviceSummary] {
        let restoring = Set(snapshots.compactMap(\.restoringDevice))
        return devices.filter { !$0.isHibernated && !($0.isSimulator && restoring.contains($0.deviceIdentifier.uppercased())) }
            + snapshots.filter(\.isHibernated).map(DeviceSummary.init(snapshot:))
    }

    /// The snapshot behind a hibernated row, or the one a running simulator was resumed from.
    public static func snapshot(for device: DeviceSummary) -> SimulatorSnapshot? {
        if device.isHibernated { return list().first { $0.id == device.deviceIdentifier } }
        guard device.isSimulator else { return nil }
        return list().first { $0.resumedDevice?.caseInsensitiveCompare(device.udid) == .orderedSame }
    }

    // MARK: Progress

    private static let activityLock = NSLock()
    nonisolated(unsafe) private static var stages: [String: Stage] = [:]

    /// What this process is doing to the device row with this identifier.
    public static func stage(for deviceID: String) -> Stage? {
        activityLock.withLock { stages[deviceID] }
    }

    static func report(_ stage: Stage?, for deviceID: String) {
        activityLock.withLock { stages[deviceID] = stage }
        postChange()
    }

    static func postChange() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
    }

    // MARK: Operations

    /// Shuts the simulator down, archives its data, verifies the archive and deletes the simulator.
    /// A simulator resumed from a snapshot updates that snapshot; `name` renames it.
    public static func hibernate(_ device: DeviceSummary, name: String? = nil) async throws -> Hibernation {
        guard device.isSimulator, UUID(uuidString: device.deviceIdentifier) != nil else {
            throw DeviceHubError.capabilityUnavailable(L("Hibernating this device"))
        }
        return try await SnapshotEngine.live().hibernate(device.deviceIdentifier.uppercased(), name: name)
    }

    /// Creates a simulator from the snapshot and boots it. A snapshot that is already running returns
    /// its simulator.
    public static func resume(_ device: DeviceSummary) async throws -> Resumption {
        guard device.isHibernated else { throw DeviceHubError.capabilityUnavailable(L("Resuming this device")) }
        return try await SnapshotEngine.live().resume(device.deviceIdentifier)
    }

    public static func rename(_ device: DeviceSummary, to name: String) async throws {
        guard device.isHibernated else { throw DeviceHubError.capabilityUnavailable(L("Renaming this snapshot")) }
        try await SnapshotEngine.live().rename(device.deviceIdentifier, to: name)
    }

    /// Permanently deletes the snapshot. A simulator running from it keeps running.
    public static func delete(_ device: DeviceSummary) async throws {
        guard device.isHibernated else { throw DeviceHubError.capabilityUnavailable(L("Deleting this snapshot")) }
        try await SnapshotEngine.live().delete(device.deviceIdentifier)
    }

    /// Deletes a snapshot from the list, including one a running simulator was resumed from.
    public static func delete(_ snapshot: SimulatorSnapshot) async throws {
        try await SnapshotEngine.live().delete(snapshot.id)
    }

    /// Cleans up after a hibernation or resumption that an exit interrupted: partial archives,
    /// snapshots that never completed and simulators that a resumption did not finish.
    public static func recoverInterruptedOperations() async {
        guard let engine = try? SnapshotEngine.live() else { return }
        await engine.recoverAll()
    }

    /// The disk space the simulator's own data occupies, which hibernation frees.
    public static func dataSize(of device: DeviceSummary) async throws -> Int64 {
        let directory = try await SimulatorLifecycle.directory(for: device)
        return try await SnapshotEngine.diskUsage(directory)
    }

    /// Bytes every snapshot in the current location occupies together, counting shared files once.
    public static func storageUsage() -> Int64 {
        guard let location = location(), location.isReachable else { return 0 }
        let pool = SnapshotObjectPool(store: location.directory)
        return list().reduce(pool.usage()) { $0 + $1.archiveSize }
    }

    /// Free space on the volume that holds simulators, for resumption checks in the UI.
    public static func simulatorVolumeFreeSpace() -> Int64? {
        SnapshotEngine.freeSpace(SnapshotEngine.defaultDevicesRoot)
    }

    /// `com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro` -> `iPhone 17 Pro`, as discovery reports it.
    static func productType(_ deviceType: String) -> String? {
        let prefix = "com.apple.CoreSimulator.SimDeviceType."
        guard deviceType.hasPrefix(prefix) else { return nil }
        let words = deviceType.dropFirst(prefix.count).split(separator: "-")
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

enum SnapshotFiles {
    static let directoryExtension = "simsnap"
    static let manifest = "manifest.json"
    static let state = "state.json"
    static let lock = ".lock"
    static let preview = "preview.png"
    static let partial = ".partial"
    static let newPrefix = ".new-"
}

/// What a snapshot holds; written last, so a manifest always names a complete, verified archive.
struct SnapshotManifest: Codable, Equatable {
    static let currentFormat = 3

    var format: Int
    var name: String
    var deviceType: String
    var runtime: String
    var runtimeVersion: String
    var runtimeBuild: String?
    var createdAt: Date
    var hibernatedAt: Date
    var archive: String
    var archiveSize: Int64
    /// Bytes of app files the snapshot restores.
    var dataSize: Int64
    var sha256: String
    var apps: [SimulatorSnapshot.App]
    /// Where each app's files sit in the archive (format 3).
    var contents: [SnapshotAppContents]?
    /// Paths the simulator's own services had made unreadable to other processes, left out.
    var skipped: [String]?
    /// Large files kept in the shared object pool rather than in `archive` (format 2).
    var objects: [PooledFile]?
    /// Compressed bytes of the pooled objects this snapshot uses, shared or not.
    var objectBytes: Int64?
}

/// One third-party app's files in a snapshot, relative to the simulator's folder. The rest of the
/// simulator, system data and settings included, is not kept: a resumed simulator starts fresh and
/// gets these back.
struct SnapshotAppContents: Codable, Equatable, Sendable {
    var bundleID: String
    /// The `.app` bundle, installed again on resumption.
    var bundle: String
    /// The app's data container, its sandbox, once it has run.
    var data: String?
    /// App group containers the app or its extensions are entitled to, by group identifier.
    var groups: [String: String]
}

/// Which simulator holds the snapshot's live state. `ready` is false while a resumption prepares it.
struct SnapshotState: Codable, Equatable {
    var device: String?
    var ready: Bool

    static let idle = SnapshotState(device: nil, ready: true)
}

/// An exclusive `flock` on a snapshot, shared with other PhoneUse processes. The kernel releases it if
/// the process exits.
final class SnapshotLock: @unchecked Sendable {
    private var descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    /// `wait` keeps trying for up to two minutes, for the object pool's short exclusive holds.
    static func acquire(_ directory: URL, exclusive: Bool = true, wait: Bool = false) throws -> SnapshotLock {
        let descriptor = open(directory.appendingPathComponent(SnapshotFiles.lock).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw DeviceHubError.serviceFailed(L("Could not open \(directory.path): \(String(cString: strerror(errno)))"))
        }
        // `isHeld` probes the same lock for a moment while listing; only a lasting holder is busy.
        var attempts = 0
        while flock(descriptor, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            attempts += 1
            if attempts < (wait ? 6000 : 10) && errno == EWOULDBLOCK {
                usleep(20_000)
                continue
            }
            close(descriptor)
            throw DeviceHubError.serviceFailed(L("Another hibernation, resumption or change is using this snapshot. Try again when it finishes."))
        }
        return SnapshotLock(descriptor)
    }

    static func isHeld(_ directory: URL) -> Bool {
        let descriptor = open(directory.appendingPathComponent(SnapshotFiles.lock).path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_SH | LOCK_NB) != 0
    }

    func release() {
        guard descriptor >= 0 else { return }
        close(descriptor)
        descriptor = -1
    }

    deinit { release() }
}

/// Hibernation and resumption, with simctl and Apple Archive supplied so tests can replace them.
struct SnapshotEngine: Sendable {
    var store: URL
    var devicesRoot: URL
    /// `simctl` arguments and an optional timeout; returns trimmed standard output.
    var simctl: @Sendable ([String], Duration?) async throws -> String
    /// `aa` arguments.
    var archiver: @Sendable ([String]) async throws -> Void
    var freeSpace: @Sendable (URL) -> Int64? = { SnapshotEngine.freeSpace($0) }
    /// App groups an app bundle is entitled to.
    var appGroups: @Sendable (URL) -> [String] = { SimulatorAppEntitlements.appGroups(of: $0) }
    var now: @Sendable () -> Date = { Date() }

    static var defaultDevicesRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
    }

    static func live() throws -> SnapshotEngine {
        guard let location = SimulatorSnapshots.location() else {
            throw DeviceHubError.capabilityUnavailable(L("Simulator snapshots"))
        }
        guard location.isReachable else {
            throw DeviceHubError.serviceFailed(L("The snapshot folder \(location.directory.path) is on a volume that is not mounted."))
        }
        let developer = try SimulatorLifecycle.developerDirectory()
        return SnapshotEngine(
            store: location.directory, devicesRoot: defaultDevicesRoot,
            simctl: { arguments, timeout in
                try await SimulatorTools.simctl(arguments, developerDirectory: developer, timeout: timeout)
            },
            archiver: { _ = try await HostCommand.run("/usr/bin/aa", $0) })
    }

    // MARK: Hibernation

    func hibernate(_ udid: String, name: String?) async throws -> SimulatorSnapshots.Hibernation {
        let rowID = "simulator:\(udid)"
        defer { SimulatorSnapshots.report(nil, for: rowID) }
        let device = try await inventory(udid)
        guard ["Booted", "Shutdown"].contains(device.state) else {
            throw DeviceHubError.deviceNotReady(L("The simulator is \(device.state.lowercased()). Try again once it has finished."))
        }
        let deviceDirectory = try device.directory(udid)
        let runtime = try await runtimeInfo(device.runtime)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: store, withIntermediateDirectories: true)

        let directory: URL
        let lock: SnapshotLock
        let isNew: Bool
        if let existing = snapshotDirectories().first(where: { readState($0).device == udid && readManifest($0) != nil }) {
            lock = try SnapshotLock.acquire(existing)
            directory = existing
            isNew = false
        } else {
            // Prepare and lock it under a hidden name so a cleanup never sees it without its lock.
            let identifier = UUID().uuidString
            let staging = store.appendingPathComponent(SnapshotFiles.newPrefix + identifier, isDirectory: true)
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
            lock = try SnapshotLock.acquire(staging)
            directory = store.appendingPathComponent("\(identifier).\(SnapshotFiles.directoryExtension)", isDirectory: true)
            try fileManager.moveItem(at: staging, to: directory)
            isNew = true
        }
        defer { lock.release() }
        await recover(directory)
        let previous = readManifest(directory)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let snapshotName = trimmed.isEmpty ? device.name : trimmed

        let stamp = Int64(now().timeIntervalSince1970 * 1000)
        let archiveName = "data-\(stamp)-\(UUID().uuidString.prefix(8)).aar"
        let partial = directory.appendingPathComponent(archiveName + SnapshotFiles.partial)
        let exclusions = directory.appendingPathComponent(".exclude" + SnapshotFiles.partial)
        let inclusions = directory.appendingPathComponent(".include" + SnapshotFiles.partial)
        defer {
            try? fileManager.removeItem(at: exclusions)
            try? fileManager.removeItem(at: inclusions)
        }
        let freedBytes: Int64
        let skipped: [String]
        var storedBytes: Int64 = 0
        let pool = SnapshotObjectPool(store: store)
        var poolLock: SnapshotLock?
        defer { poolLock?.release() }
        do {
            if device.state == "Booted" {
                SimulatorSnapshots.report(.capturingPreview, for: rowID)
                let image = directory.appendingPathComponent(SnapshotFiles.preview + SnapshotFiles.partial)
                if (try? await simctl(["io", udid, "screenshot", "--type=png", image.path], nil)) != nil,
                   fileManager.fileExists(atPath: image.path) {
                    _ = try? fileManager.replaceItemAt(directory.appendingPathComponent(SnapshotFiles.preview), withItemAt: image)
                }
                SimulatorSnapshots.report(.shuttingDown, for: rowID)
                _ = try await simctl(["shutdown", udid], nil)
            }
            let contents = Self.appContents(in: deviceDirectory, appGroups: appGroups)
            let scope = Self.paths(of: contents)
            let inspection = try await Task.detached { try Self.inspect(deviceDirectory, within: scope) }.value
            freedBytes = inspection.size
            skipped = inspection.unreadable
            if let free = freeSpace(directory), free < inspection.scopeSize / 2 + (256 << 20) {
                throw DeviceHubError.serviceFailed(L("\(store.path) needs about \(Self.format(inspection.scopeSize / 2 + (256 << 20))) free to hold the snapshot; it has \(Self.format(free))."))
            }
            SimulatorSnapshots.report(.archiving, for: rowID)
            // Large files go to the shared pool, held so garbage collection keeps what this adds.
            poolLock = try await Task.detached { try pool.lock(exclusive: false, wait: true) }.value
            let (objects, added) = try await Self.pool(inspection.large, from: deviceDirectory, into: pool)
            storedBytes += added
            try (skipped + objects.map(\.path)).joined(separator: "\n").write(to: exclusions, atomically: true, encoding: .utf8)
            // Without apps the archive is empty; an include list naming nothing keeps it so.
            try (scope.isEmpty ? [".phoneuse-no-apps"] : scope).joined(separator: "\n")
                .write(to: inclusions, atomically: true, encoding: .utf8)
            try await archiver(["archive", "-d", deviceDirectory.path, "-o", partial.path,
                                "-include-path-list", inclusions.path, "-exclude-path-list", exclusions.path,
                                "-include-type", "dfhl"])
            SimulatorSnapshots.report(.verifying, for: rowID)
            try await archiver(["list", "-i", partial.path])
            let digest = try Self.sha256(partial)
            let archive = directory.appendingPathComponent(archiveName)
            try fileManager.moveItem(at: partial, to: archive)
            let manifest = SnapshotManifest(
                format: SnapshotManifest.currentFormat, name: snapshotName, deviceType: device.deviceTypeIdentifier,
                runtime: device.runtime, runtimeVersion: runtime.version, runtimeBuild: runtime.buildversion,
                createdAt: previous?.createdAt ?? now(), hibernatedAt: now(), archive: archiveName,
                archiveSize: Self.fileSize(archive), dataSize: inspection.scopeSize, sha256: digest,
                apps: Self.apps(in: deviceDirectory), contents: contents, skipped: skipped.isEmpty ? nil : skipped,
                objects: objects, objectBytes: Set(objects.map(\.sha256)).reduce(0) { $0 + Self.fileSize(pool.objectURL($1)) })
            storedBytes += manifest.archiveSize
            // The simulator still holds the state until it is deleted.
            try writeState(SnapshotState(device: udid, ready: true), in: directory)
            try write(manifest, in: directory)
            if let previous, previous.archive != archiveName {
                try? fileManager.removeItem(at: directory.appendingPathComponent(previous.archive))
            }
            poolLock?.release()
            if previous?.objects != nil { collectGarbage() }
        } catch {
            try? fileManager.removeItem(at: partial)
            if isNew { try? fileManager.removeItem(at: directory) }
            // Objects added for this attempt belong to no snapshot.
            poolLock?.release()
            collectGarbage()
            throw error
        }

        SimulatorSnapshots.report(.removingSimulator, for: rowID)
        let simctl = simctl
        do {
            // Once the snapshot is committed, finish even if the caller stops waiting.
            try await Task.detached { _ = try await simctl(["delete", udid], nil) }.value
        } catch {
            throw DeviceHubError.serviceFailed(L("The snapshot was saved, but deleting the simulator failed: \(String(describing: error))"))
        }
        try? writeState(.idle, in: directory)
        SimulatorSnapshots.postChange()
        guard let snapshot = Self.load(directory, devicesRoot: devicesRoot) else {
            throw DeviceHubError.serviceFailed(L("The snapshot at \(directory.path) could not be read back."))
        }
        return .init(snapshot: snapshot, freedBytes: freedBytes, skipped: skipped, storedBytes: storedBytes)
    }

    /// Adds the large files to the pool, a few at a time; returns their records and the bytes added.
    static func pool(_ files: [String], from directory: URL, into pool: SnapshotObjectPool) async throws -> ([PooledFile], Int64) {
        try await withThrowingTaskGroup(of: (PooledFile, Int64).self) { group in
            var records: [PooledFile] = []
            var added: Int64 = 0
            var pending = files[...]
            func start() {
                guard let path = pending.popFirst() else { return }
                group.addTask { try pool.add(directory.appendingPathComponent(path), relativePath: path) }
            }
            for _ in 0..<4 { start() }
            while let (record, bytes) = try await group.next() {
                records.append(record)
                added += bytes
                start()
            }
            return (records.sorted { $0.path < $1.path }, added)
        }
    }

    /// Drops pooled objects that no snapshot in this location uses any more.
    func collectGarbage() {
        let referenced = Set(snapshotDirectories().flatMap { readManifest($0)?.objects ?? [] }.map(\.sha256))
        SnapshotObjectPool(store: store).collectGarbage(referenced: referenced)
    }

    // MARK: Resumption

    func resume(_ identifier: String) async throws -> SimulatorSnapshots.Resumption {
        let directory = try snapshotDirectory(identifier)
        let rowID = SimulatorSnapshot.prefix + identifier
        defer { SimulatorSnapshots.report(nil, for: rowID) }
        let lock = try SnapshotLock.acquire(directory)
        defer { lock.release() }
        await recover(directory)
        guard let manifest = readManifest(directory) else { throw DeviceHubError.deviceNotFound(rowID) }
        guard manifest.format == SnapshotManifest.currentFormat else {
            throw DeviceHubError.serviceFailed(L("This snapshot was saved by an earlier version of PhoneUse and cannot be resumed. Delete it."))
        }
        let state = readState(directory)
        if let udid = state.device, state.ready, deviceExists(udid) {
            SimulatorSnapshots.report(.booting, for: rowID)
            _ = try await simctl(["bootstatus", udid, "-b"], .seconds(300))
            return try resumption(udid, directory: directory, manifest: manifest, runtimeBuild: manifest.runtimeBuild)
        }

        SimulatorSnapshots.report(.checkingSnapshot, for: rowID)
        let runtime = try await runtimeInfo(manifest.runtime)
        guard runtime.isAvailable else {
            throw DeviceHubError.serviceFailed(L("Install the iOS \(manifest.runtimeVersion) simulator runtime (\(manifest.runtimeBuild ?? manifest.runtime)) in Xcode > Settings > Components, then resume again."))
        }
        let needed = manifest.dataSize + (1 << 30)
        if let free = freeSpace(devicesRoot), free < needed {
            throw DeviceHubError.serviceFailed(L("Resuming needs about \(Self.format(needed)) free on the startup disk; it has \(Self.format(free))."))
        }
        let archive = directory.appendingPathComponent(manifest.archive)
        guard try Self.sha256(archive) == manifest.sha256 else {
            throw DeviceHubError.serviceFailed(L("The snapshot archive \(archive.path) is damaged; its checksum does not match."))
        }
        let pool = SnapshotObjectPool(store: store)
        let missing = (manifest.objects ?? []).filter { !pool.contains($0.sha256) }
        guard missing.isEmpty else {
            throw DeviceHubError.serviceFailed(L("\(missing.count) shared snapshot files are missing from \(pool.root.path), such as \(missing[0].path)."))
        }

        SimulatorSnapshots.report(.creatingSimulator, for: rowID)
        let output = try await simctl(["create", manifest.name, manifest.deviceType, manifest.runtime], nil)
        guard let uuid = UUID(uuidString: output) else {
            throw DeviceHubError.serviceFailed(L("Xcode did not return the created simulator’s identifier."))
        }
        let udid = uuid.uuidString
        try writeState(SnapshotState(device: udid, ready: false), in: directory)
        do {
            let deviceDirectory = try await inventory(udid).directory(udid)
            try await restore(archive, manifest: manifest, into: udid, at: deviceDirectory, reporting: rowID)
            try writeState(SnapshotState(device: udid, ready: true), in: directory)
        } catch {
            let simctl = simctl
            // Remove the partial simulator even when the caller cancelled.
            _ = try? await Task.detached { try await simctl(["delete", udid], nil) }.value
            try? writeState(.idle, in: directory)
            throw error
        }
        SimulatorSnapshots.postChange()
        return try resumption(udid, directory: directory, manifest: manifest, runtimeBuild: runtime.buildversion)
    }

    private func resumption(_ udid: String, directory: URL, manifest: SnapshotManifest,
                            runtimeBuild: String?) throws -> SimulatorSnapshots.Resumption {
        guard let snapshot = Self.load(directory, devicesRoot: devicesRoot, assumeUnlocked: true) else {
            throw DeviceHubError.serviceFailed(L("The snapshot at \(directory.path) could not be read back."))
        }
        return .init(device: "simulator:\(udid)", snapshot: snapshot,
                     runtimeBuildChanged: manifest.runtimeBuild != nil && runtimeBuild != manifest.runtimeBuild)
    }

    /// Installs the snapshot's apps on the new simulator, then moves their saved data into the
    /// containers it made for them while it is shut down, so no service holds the old contents.
    /// Leaves the simulator booted.
    func restore(_ archive: URL, manifest: SnapshotManifest, into udid: String, at deviceDirectory: URL,
                 reporting rowID: String) async throws {
        let fileManager = FileManager.default
        let staging = deviceDirectory.appendingPathComponent(".phoneuse-restore-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: staging) }
        SimulatorSnapshots.report(.restoringData, for: rowID)
        try await archiver(["extract", "-i", archive.path, "-d", staging.path])
        let pool = SnapshotObjectPool(store: store)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var pending = (manifest.objects ?? [])[...]
            func start() {
                guard let file = pending.popFirst() else { return }
                group.addTask { try pool.materialize(file, under: staging) }
            }
            for _ in 0..<4 { start() }
            while try await group.next() != nil { start() }
        }

        SimulatorSnapshots.report(.booting, for: rowID)
        _ = try await simctl(["bootstatus", udid, "-b"], .seconds(300))
        SimulatorSnapshots.report(.reinstallingApps, for: rowID)
        var moves: [(saved: URL, container: URL)] = []
        var restoredGroups = Set<String>()
        for app in manifest.contents ?? [] {
            _ = try await simctl(["install", udid, staging.appendingPathComponent(app.bundle).path], nil)
            if let data = app.data {
                let container = try await appContainer(udid, app.bundleID, "data", in: deviceDirectory)
                moves.append((staging.appendingPathComponent(data), container))
            }
            let pending = app.groups.filter { !restoredGroups.contains($0.key) }
            guard !pending.isEmpty else { continue }
            let listing = try await simctl(["get_app_container", udid, app.bundleID, "groups"], nil)
            var live: [String: String] = [:]
            for line in listing.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
                if fields.count == 2 { live[fields[0]] = fields[1] }
            }
            for (group, saved) in pending.sorted(by: { $0.key < $1.key }) {
                guard let path = live[group] else { continue }
                moves.append((staging.appendingPathComponent(saved), try Self.containerURL(path, in: deviceDirectory)))
                restoredGroups.insert(group)
            }
        }
        guard !moves.isEmpty else { return }
        SimulatorSnapshots.report(.shuttingDown, for: rowID)
        _ = try await simctl(["shutdown", udid], nil)
        SimulatorSnapshots.report(.restoringData, for: rowID)
        for move in moves { try Self.replaceContents(of: move.container, with: move.saved) }
        SimulatorSnapshots.report(.booting, for: rowID)
        _ = try await simctl(["bootstatus", udid, "-b"], .seconds(300))
    }

    private func appContainer(_ udid: String, _ bundleID: String, _ kind: String, in deviceDirectory: URL) async throws -> URL {
        try Self.containerURL(try await simctl(["get_app_container", udid, bundleID, kind], nil), in: deviceDirectory)
    }

    /// A container path simctl reported, checked to lie in the new simulator's containers before
    /// its contents are replaced.
    static func containerURL(_ path: String, in deviceDirectory: URL) throws -> URL {
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let containers = deviceDirectory.appendingPathComponent("data/Containers", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path + "/"
        guard url.path.hasPrefix(containers), url.path.dropFirst(containers.count).split(separator: "/").count == 3 else {
            throw DeviceHubError.serviceFailed(L("Xcode reported an unexpected app container: \(path)"))
        }
        return url
    }

    /// Swaps a container's contents for the saved ones, keeping the container's own metadata.
    static func replaceContents(of container: URL, with saved: URL) throws {
        let fileManager = FileManager.default
        let metadata = containerMetadata
        for entry in try fileManager.contentsOfDirectory(atPath: container.path) where entry != metadata {
            try fileManager.removeItem(at: container.appendingPathComponent(entry))
        }
        for entry in (try? fileManager.contentsOfDirectory(atPath: saved.path)) ?? [] where entry != metadata {
            try fileManager.moveItem(at: saved.appendingPathComponent(entry), to: container.appendingPathComponent(entry))
        }
    }

    // MARK: Other changes

    func rename(_ identifier: String, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw DeviceHubError.serviceFailed(L("Enter a snapshot name.")) }
        let directory = try snapshotDirectory(identifier)
        let lock = try SnapshotLock.acquire(directory)
        defer { lock.release() }
        guard var manifest = readManifest(directory) else { throw DeviceHubError.deviceNotFound(SimulatorSnapshot.prefix + identifier) }
        manifest.name = name
        try write(manifest, in: directory)
        SimulatorSnapshots.postChange()
    }

    func delete(_ identifier: String) async throws {
        let directory = try snapshotDirectory(identifier)
        let lock = try SnapshotLock.acquire(directory)
        defer { lock.release() }
        // Move it aside first so a partly deleted snapshot never looks complete.
        let trash = store.appendingPathComponent(SnapshotFiles.newPrefix + "deleted-" + identifier, isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: trash)
        try FileManager.default.removeItem(at: trash)
        collectGarbage()
        SimulatorSnapshots.postChange()
    }

    // MARK: Recovery

    func recoverAll() async {
        let fileManager = FileManager.default
        let entries = (try? fileManager.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let name = entry.lastPathComponent
            guard entry.pathExtension == SnapshotFiles.directoryExtension || name.hasPrefix(SnapshotFiles.newPrefix),
                  let lock = try? SnapshotLock.acquire(entry) else { continue }
            let manifest = entry.appendingPathComponent(SnapshotFiles.manifest)
            if name.hasPrefix(SnapshotFiles.newPrefix) || !fileManager.fileExists(atPath: manifest.path) {
                // Never completed: the simulator it came from was left untouched. A manifest this
                // version cannot read is kept.
                try? fileManager.removeItem(at: entry)
            } else {
                await recover(entry)
            }
            lock.release()
        }
        collectGarbage()
        SimulatorSnapshots.postChange()
    }

    /// Requires the snapshot's lock.
    func recover(_ directory: URL) async {
        let fileManager = FileManager.default
        let manifest = readManifest(directory)
        for file in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let isArchive = file.hasPrefix("data-") && (file.hasSuffix(".aar") || file.hasSuffix(".aar" + SnapshotFiles.partial))
            if file.hasSuffix(SnapshotFiles.partial) || (isArchive && manifest != nil && file != manifest?.archive) {
                try? fileManager.removeItem(at: directory.appendingPathComponent(file))
            }
        }
        let state = readState(directory)
        if let udid = state.device, !state.ready {
            if deviceExists(udid) { _ = try? await simctl(["delete", udid], nil) }
            try? writeState(.idle, in: directory)
        }
    }

    // MARK: Files

    static func list(store: URL, devicesRoot: URL) -> [SimulatorSnapshot] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension == SnapshotFiles.directoryExtension }
            .compactMap { load($0, devicesRoot: devicesRoot) }
            .sorted { ($0.hibernatedAt, $0.id) > ($1.hibernatedAt, $1.id) }
    }

    static func load(_ directory: URL, devicesRoot: URL, assumeUnlocked: Bool = false) -> SimulatorSnapshot? {
        guard let manifest = readManifest(directory) else { return nil }
        let state = readState(directory)
        let live = state.device.flatMap { udid in
            FileManager.default.fileExists(atPath: devicesRoot.appendingPathComponent(udid).appendingPathComponent("device.plist").path) ? udid : nil
        }
        return SimulatorSnapshot(
            id: directory.deletingPathExtension().lastPathComponent, name: manifest.name, deviceType: manifest.deviceType,
            runtime: manifest.runtime, runtimeVersion: manifest.runtimeVersion, runtimeBuild: manifest.runtimeBuild,
            createdAt: manifest.createdAt, hibernatedAt: manifest.hibernatedAt, archiveSize: manifest.archiveSize, pooledBytes: manifest.objectBytes ?? 0,
            dataSize: manifest.dataSize, apps: manifest.apps, directory: directory,
            isBusy: !assumeUnlocked && SnapshotLock.isHeld(directory),
            resumedDevice: state.ready ? live.map { "simulator:\($0)" } : nil,
            restoringDevice: state.ready ? nil : live)
    }

    private func snapshotDirectories() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: store, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == SnapshotFiles.directoryExtension }
    }

    private func snapshotDirectory(_ identifier: String) throws -> URL {
        guard UUID(uuidString: identifier) != nil else { throw DeviceHubError.deviceNotFound(SimulatorSnapshot.prefix + identifier) }
        let directory = store.appendingPathComponent("\(identifier).\(SnapshotFiles.directoryExtension)", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else {
            throw DeviceHubError.deviceNotFound(SimulatorSnapshot.prefix + identifier)
        }
        return directory
    }

    private func deviceExists(_ udid: String) -> Bool {
        FileManager.default.fileExists(atPath: devicesRoot.appendingPathComponent(udid).appendingPathComponent("device.plist").path)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    static func readManifest(_ directory: URL) -> SnapshotManifest? {
        (try? Data(contentsOf: directory.appendingPathComponent(SnapshotFiles.manifest)))
            .flatMap { try? decoder.decode(SnapshotManifest.self, from: $0) }
    }

    private func readManifest(_ directory: URL) -> SnapshotManifest? { Self.readManifest(directory) }

    static func readState(_ directory: URL) -> SnapshotState {
        (try? Data(contentsOf: directory.appendingPathComponent(SnapshotFiles.state)))
            .flatMap { try? decoder.decode(SnapshotState.self, from: $0) } ?? .idle
    }

    private func readState(_ directory: URL) -> SnapshotState { Self.readState(directory) }

    private func write(_ manifest: SnapshotManifest, in directory: URL) throws {
        try Self.encoder.encode(manifest).write(to: directory.appendingPathComponent(SnapshotFiles.manifest), options: .atomic)
    }

    private func writeState(_ state: SnapshotState, in directory: URL) throws {
        try Self.encoder.encode(state).write(to: directory.appendingPathComponent(SnapshotFiles.state), options: .atomic)
    }

    static func appBundles(in deviceDirectory: URL) -> [URL] {
        let root = deviceDirectory.appendingPathComponent("data/Containers/Bundle/Application", isDirectory: true)
        let fileManager = FileManager.default
        return ((try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .flatMap { container in
                ((try? fileManager.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension == "app" }
            }
            .sorted { $0.path < $1.path }
    }

    static func apps(in deviceDirectory: URL) -> [SimulatorSnapshot.App] {
        appBundles(in: deviceDirectory).compactMap { bundle in
            guard let data = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist")),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let identifier = info["CFBundleIdentifier"] as? String else { return nil }
            let name = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String
                ?? bundle.deletingPathExtension().lastPathComponent
            return SimulatorSnapshot.App(bundleID: identifier, name: name, version: info["CFBundleShortVersionString"] as? String)
        }
        .sorted { $0.bundleID < $1.bundleID }
    }

    static let containerMetadata = ".com.apple.mobile_container_manager.metadata.plist"

    /// The third-party apps' bundles, data containers and the app group containers they use.
    static func appContents(in deviceDirectory: URL, appGroups: (URL) -> [String]) -> [SnapshotAppContents] {
        let data = containers(in: deviceDirectory, at: "data/Containers/Data/Application")
        let groups = containers(in: deviceDirectory, at: "data/Containers/Shared/AppGroup")
        let base = deviceDirectory.standardizedFileURL.path + "/"
        return appBundles(in: deviceDirectory).compactMap { bundle in
            guard let info = try? Data(contentsOf: bundle.appendingPathComponent("Info.plist")),
                  let plist = try? PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any],
                  let identifier = plist["CFBundleIdentifier"] as? String else { return nil }
            let path = bundle.standardizedFileURL.path
            guard path.hasPrefix(base) else { return nil }
            var entitled: [String: String] = [:]
            for group in appGroups(bundle) { entitled[group] = groups[group] }
            return SnapshotAppContents(bundleID: identifier, bundle: String(path.dropFirst(base.count)),
                                       data: data[identifier], groups: entitled)
        }
        .sorted { $0.bundleID < $1.bundleID }
    }

    /// Every path the apps' files are under, each once.
    static func paths(of contents: [SnapshotAppContents]) -> [String] {
        Array(Set(contents.flatMap { [$0.bundle] + ($0.data.map { [$0] } ?? []) + Array($0.groups.values) })).sorted()
    }

    /// Containers under `folder` by the identifier in their metadata, relative to the simulator.
    private static func containers(in deviceDirectory: URL, at folder: String) -> [String: String] {
        let root = deviceDirectory.appendingPathComponent(folder, isDirectory: true)
        var result: [String: String] = [:]
        for container in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: container.appendingPathComponent(containerMetadata)),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let identifier = plist["MCMMetadataIdentifier"] as? String else { continue }
            result[identifier] = "\(folder)/\(container.lastPathComponent)"
        }
        return result
    }

    static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(_ file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func diskUsage(_ directory: URL) async throws -> Int64 {
        try await Task.detached { try inspect(directory).size }.value
    }

    /// The space the folder occupies, and within `scope` (paths relative to it) the space, the
    /// files that cannot be read and the large files for the shared pool.
    ///
    /// A simulator's services may mark a private file so that no other process can open it; Apple
    /// Archive would then fail the whole archive. Such files are left out.
    static func inspect(_ directory: URL, within scope: [String]? = nil)
        throws -> (size: Int64, scopeSize: Int64, unreadable: [String], large: [String]) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        var unreadable: [String] = []
        let base = directory.standardizedFileURL.path + "/"
        func relative(_ url: URL) -> String {
            let path = url.standardizedFileURL.path
            return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
        }
        func inScope(_ path: String) -> Bool {
            guard let scope else { return true }
            return scope.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys, options: [],
                                                          errorHandler: { url, _ in unreadable.append(relative(url)); return true }) else {
            throw DeviceHubError.serviceFailed(L("Could not read \(directory.path)."))
        }
        var size: Int64 = 0
        var scopeSize: Int64 = 0
        var large: [String] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            size += allocated
            let path = relative(url)
            guard inScope(path) else { continue }
            scopeSize += allocated
            if values.isRegularFile == true {
                let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard descriptor >= 0 else {
                    unreadable.append(path)
                    continue
                }
                var info = stat()
                // Hard links stay in the archive, which keeps them linked.
                if fstat(descriptor, &info) == 0, Int64(info.st_size) >= SnapshotObjectPool.threshold, info.st_nlink == 1 {
                    large.append(path)
                }
                close(descriptor)
            }
        }
        let unreadableSet = Set(unreadable.filter(inScope))
        return (size, scopeSize, unreadableSet.sorted(), large.filter { !unreadableSet.contains($0) }.sorted())
    }

    /// Free space for the nearest existing folder at or above `url`.
    static func freeSpace(_ url: URL) -> Int64? {
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path), candidate.pathComponents.count > 1 {
            candidate.deleteLastPathComponent()
        }
        let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: simctl

    struct InventoryEntry {
        let name: String
        let state: String
        let dataPath: String
        let deviceTypeIdentifier: String
        let runtime: String

        func directory(_ udid: String) throws -> URL {
            let data = URL(fileURLWithPath: dataPath, isDirectory: true)
            guard dataPath.hasPrefix("/"), data.lastPathComponent == "data",
                  data.deletingLastPathComponent().lastPathComponent.caseInsensitiveCompare(udid) == .orderedSame else {
                throw DeviceHubError.serviceFailed(L("Unexpected simulator data path: \(dataPath)"))
            }
            return data.deletingLastPathComponent()
        }
    }

    func inventory(_ udid: String) async throws -> InventoryEntry {
        struct Listing: Decodable {
            struct Entry: Decodable {
                let udid: String
                let name: String
                let state: String
                let dataPath: String
                let deviceTypeIdentifier: String?
            }
            let devices: [String: [Entry]]
        }
        let output = try await simctl(["list", "devices", "--json", udid], nil)
        let listing = try JSONDecoder().decode(Listing.self, from: Data(output.utf8))
        for (runtime, entries) in listing.devices {
            if let entry = entries.first(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) {
                guard let type = entry.deviceTypeIdentifier else {
                    throw DeviceHubError.serviceFailed(L("Xcode did not report the simulator’s model."))
                }
                return InventoryEntry(name: entry.name, state: entry.state, dataPath: entry.dataPath,
                                      deviceTypeIdentifier: type, runtime: runtime)
            }
        }
        throw DeviceHubError.deviceNotFound("simulator:\(udid)")
    }

    struct RuntimeInfo: Decodable {
        let identifier: String
        let version: String
        let buildversion: String?
        let isAvailable: Bool
    }

    func runtimeInfo(_ identifier: String) async throws -> RuntimeInfo {
        struct Listing: Decodable { let runtimes: [RuntimeInfo] }
        let output = try await simctl(["list", "runtimes", "--json"], nil)
        let runtimes = try JSONDecoder().decode(Listing.self, from: Data(output.utf8)).runtimes
        if let runtime = runtimes.first(where: { $0.identifier == identifier }) { return runtime }
        let version = identifier.split(separator: ".").last.map { $0.replacingOccurrences(of: "-", with: " ") } ?? identifier
        throw DeviceHubError.serviceFailed(L("The \(version) simulator runtime is not installed. Install it in Xcode > Settings > Components."))
    }
}
