import Foundation
import XCTest
@testable import PhoneUseKit

/// Hibernation and resumption against a simulated `simctl` and the real Apple Archive tool.
final class SimulatorSnapshotTests: XCTestCase {
    private var root: URL!
    private var store: URL { root.appendingPathComponent("Snapshots", isDirectory: true) }
    private var devicesRoot: URL { root.appendingPathComponent("Devices", isDirectory: true) }
    private let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-0"
    private let deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("snapshot-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testHibernationKeepsOnlyAppsAndTheirDataAndResumesThemIntoAFreshSimulator() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let source = try makeDevice(simctl, state: "Booted")
        let engine = makeEngine(simctl)

        // A service may make a private file unopenable; it must not fail the archive.
        let protected = devicesRoot.appendingPathComponent(source).appendingPathComponent("\(Self.dataContainer)/Library/Caches/score")
        try FileManager.default.createDirectory(at: protected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: protected)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: protected.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: protected.path) }

        let hibernation = try await engine.hibernate(source, name: "衣序测试机")
        XCTAssertEqual(hibernation.skipped, ["\(Self.dataContainer)/Library/Caches/score"])
        XCTAssertFalse(simctl.exists(source), "hibernation deletes the simulator")
        XCTAssertGreaterThan(hibernation.freedBytes, 0)
        let snapshot = hibernation.snapshot
        XCTAssertEqual(snapshot.name, "衣序测试机")
        XCTAssertTrue(snapshot.isHibernated)
        XCTAssertEqual(snapshot.productType, "iPhone 17 Pro")
        XCTAssertEqual(snapshot.runtimeBuild, "24A434")
        XCTAssertEqual(snapshot.apps, [SimulatorSnapshot.App(bundleID: "dev.example.wardrobe", name: "衣序", version: "1.2")])
        XCTAssertNotNil(snapshot.previewImage, "a booted simulator leaves its last screen")
        XCTAssertFalse(simctl.calls.contains { $0.first == "delete" && $0.count != 2 })
        let manifest = try XCTUnwrap(SnapshotEngine.readManifest(snapshot.directory))
        XCTAssertEqual(try SnapshotEngine.sha256(snapshot.directory.appendingPathComponent(manifest.archive)), manifest.sha256)
        XCTAssertEqual(manifest.contents, [SnapshotAppContents(
            bundleID: "dev.example.wardrobe", bundle: "data/Containers/Bundle/Application/B/Wardrobe.app",
            data: Self.dataContainer, groups: ["group.dev.example.wardrobe": "data/Containers/Shared/AppGroup/G"])])
        XCTAssertLessThan(manifest.dataSize, hibernation.freedBytes, "system data is freed but not kept")

        let listed = SnapshotEngine.list(store: store, devicesRoot: devicesRoot)
        let row = try XCTUnwrap(SimulatorSnapshots.merging([], snapshots: listed).first)
        XCTAssertEqual(row.udid, "snapshot:\(snapshot.id)")
        XCTAssertTrue(row.isHibernated)
        XCTAssertEqual(row.deviceIdentifier, snapshot.id)

        let resumption = try await engine.resume(snapshot.id)
        let udid = String(resumption.device.dropFirst("simulator:".count))
        XCTAssertNotEqual(udid, source)
        XCTAssertFalse(resumption.runtimeBuildChanged)
        let device = devicesRoot.appendingPathComponent(udid)
        let container = try XCTUnwrap(simctl.container(udid, "dev.example.wardrobe"))
        let closet = container.appendingPathComponent("Documents/closet.json")
        XCTAssertEqual(try String(contentsOf: closet, encoding: .utf8), "10 items")
        XCTAssertEqual(try extendedAttribute("dev.example.tag", of: closet), "kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: container.appendingPathComponent("Library/Preferences/fresh.plist").path),
                       "the fresh container's contents are replaced")
        XCTAssertEqual(try containerIdentity(container), "fresh:dev.example.wardrobe", "the new container keeps its own metadata")
        XCTAssertFalse(FileManager.default.fileExists(atPath: container.appendingPathComponent("Library/Caches/score").path))
        let group = try XCTUnwrap(simctl.groupContainer(udid, "group.dev.example.wardrobe"))
        XCTAssertEqual(try String(contentsOf: group.appendingPathComponent("shared.txt"), encoding: .utf8), "widget data")
        XCTAssertEqual(try containerIdentity(group), "fresh:group.dev.example.wardrobe")
        // System data and other apps' containers start fresh.
        XCTAssertTrue(FileManager.default.fileExists(atPath: device.appendingPathComponent("data/fresh").path))
        for path in ["data/Containers/Data/Application/S", "data/Containers/Shared/AppGroup/H",
                     "data/private/var/MobileAsset", "datacom.apple.modelcatalog"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: device.appendingPathComponent(path).path), path)
        }
        XCTAssertEqual(try String(contentsOf: device.appendingPathComponent("device.plist"), encoding: .utf8), udid)
        XCTAssertEqual(simctl.installed[udid], ["Wardrobe.app"])
        XCTAssertEqual(simctl.state(udid), "Booted")
        // Data goes in while the simulator is shut down, after installing.
        let order = simctl.calls.filter { $0.dropFirst().first == udid }.map { $0[0] }
        XCTAssertEqual(order.suffix(4), ["get_app_container", "get_app_container", "shutdown", "bootstatus"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: device.path).filter { $0.hasPrefix(".phoneuse") }
        XCTAssertEqual(leftovers, [])

        let resumed = try XCTUnwrap(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).first)
        XCTAssertEqual(resumed.resumedDevice, resumption.device)
        XCTAssertFalse(resumed.isHibernated)
        XCTAssertTrue(SimulatorSnapshots.merging([], snapshots: [resumed]).isEmpty, "a resumed snapshot is listed as its simulator")

        // Hibernating it again updates the same snapshot and drops the previous archive.
        try "11 items".write(to: closet, atomically: true, encoding: .utf8)
        let again = try await engine.hibernate(udid, name: nil)
        XCTAssertEqual(again.snapshot.id, snapshot.id)
        XCTAssertEqual(again.snapshot.name, "衣序测试机", "the resumed simulator kept the snapshot's name")
        XCTAssertEqual(again.snapshot.createdAt, snapshot.createdAt)
        let archives = try FileManager.default.contentsOfDirectory(atPath: snapshot.directory.path).filter { $0.hasSuffix(".aar") }
        XCTAssertEqual(archives.count, 1)
        XCTAssertNotEqual(archives.first, manifest.archive)
        XCTAssertEqual(SnapshotEngine.readState(snapshot.directory), .idle)
    }

    func testLargeFilesAreSharedBetweenSnapshotsAndRestoredExactly() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let pool = SnapshotObjectPool(store: store)

        let first = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: "A")
        let manifest = try XCTUnwrap(SnapshotEngine.readManifest(first.snapshot.directory))
        XCTAssertEqual(manifest.objects?.map(\.path), ["\(Self.dataContainer)/Documents/IMG_0001.HEIC"])
        XCTAssertGreaterThan(first.snapshot.pooledBytes, 0)
        XCTAssertLessThan(first.snapshot.archiveSize, 256 << 10, "the large file is not in the snapshot's own archive")
        XCTAssertGreaterThanOrEqual(first.storedBytes, first.snapshot.totalBytes)

        // A second simulator holding the same asset stores only its own small files.
        let second = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: "B")
        XCTAssertEqual(second.storedBytes, second.snapshot.archiveSize)
        XCTAssertEqual(pool.objectCount, 1)

        let resumed = try await engine.resume(second.snapshot.id)
        let container = try XCTUnwrap(simctl.container(String(resumed.device.dropFirst("simulator:".count)), "dev.example.wardrobe"))
        let asset = container.appendingPathComponent("Documents/IMG_0001.HEIC")
        XCTAssertEqual(try Data(contentsOf: asset), Self.sharedAsset)
        XCTAssertEqual(try extendedAttribute("dev.example.asset", of: asset), "v1")
        let attributes = try FileManager.default.attributesOfItem(atPath: asset.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual((attributes[.modificationDate] as? Date)?.timeIntervalSince1970, 1_700_000_000)

        // Hibernating again with the asset unchanged adds nothing to the pool.
        let again = try await engine.hibernate(String(resumed.device.dropFirst("simulator:".count)), name: nil)
        XCTAssertEqual(again.storedBytes, again.snapshot.archiveSize)

        XCTAssertEqual(pool.objectCount, 1, "updating a snapshot keeps objects it still uses")
        try await engine.delete(first.snapshot.id)
        XCTAssertEqual(pool.objectCount, 1, "the other snapshot still uses the object")
        try await engine.delete(second.snapshot.id)
        XCTAssertEqual(pool.objectCount, 0)
    }

    func testIdenticalFilesPooledTogetherCountTheirObjectOnce() async throws {
        let folder = root.appendingPathComponent("Copies", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = (0..<8).map { "copy-\($0).bin" }
        for name in names { try Self.sharedAsset.write(to: folder.appendingPathComponent(name)) }
        let pool = SnapshotObjectPool(store: store)
        try FileManager.default.createDirectory(at: pool.root, withIntermediateDirectories: true)
        let (records, added) = try await SnapshotEngine.pool(names, from: folder, into: pool)
        XCTAssertEqual(records.count, names.count)
        XCTAssertEqual(Set(records.map(\.sha256)).count, 1)
        XCTAssertEqual(pool.objectCount, 1)
        XCTAssertEqual(added, SnapshotEngine.fileSize(pool.objectURL(records[0].sha256)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pool.root.path).filter { $0.hasPrefix("tmp-") }, [])
    }

    func testMissingSharedObjectStopsResumptionBeforeCreatingASimulator() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        try FileManager.default.removeItem(at: store.appendingPathComponent("Objects"))
        do {
            _ = try await engine.resume(snapshot.id)
            XCTFail("a missing shared object must stop resumption")
        } catch {
            XCTAssertTrue("\(error)".contains("missing"), "\(error)")
        }
        XCTAssertFalse(simctl.calls.contains { $0.first == "create" })
    }

    func testFailedResumptionRemovesTheNewSimulatorAndKeepsTheSnapshot() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        XCTAssertNil(snapshot.previewImage)

        simctl.failInstall = true
        do {
            _ = try await engine.resume(snapshot.id)
            XCTFail("install failure must surface")
        } catch {}
        XCTAssertEqual(simctl.deviceCount, 0, "the partial simulator is deleted")
        XCTAssertEqual(SnapshotEngine.readState(snapshot.directory), .idle)
        XCTAssertTrue(try XCTUnwrap(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).first).isHibernated)
    }

    func testFailedHibernationLeavesTheSimulatorAndNoSnapshot() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let source = try makeDevice(simctl, state: "Shutdown")
        var engine = makeEngine(simctl)
        engine.archiver = { _ in throw DeviceHubError.serviceFailed("disk full") }
        do {
            _ = try await engine.hibernate(source, name: nil)
            XCTFail("archive failure must surface")
        } catch {}
        XCTAssertTrue(simctl.exists(source))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.path).filter { $0 != "Objects" }, [])
        XCTAssertEqual(SnapshotObjectPool(store: store).objectCount, 0, "objects pooled for a failed attempt are collected")
    }

    func testMissingRuntimeStopsResumptionBeforeCreatingASimulator() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        simctl.runtimeAvailable = false
        do {
            _ = try await engine.resume(snapshot.id)
            XCTFail("an unavailable runtime must stop resumption")
        } catch {
            XCTAssertTrue("\(error)".contains("27.0"), "\(error)")
        }
        XCTAssertFalse(simctl.calls.contains { $0.first == "create" })
    }

    func testDamagedArchiveIsRejected() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        let manifest = try XCTUnwrap(SnapshotEngine.readManifest(snapshot.directory))
        let handle = try FileHandle(forWritingTo: snapshot.directory.appendingPathComponent(manifest.archive))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        do {
            _ = try await engine.resume(snapshot.id)
            XCTFail("a changed archive must be rejected")
        } catch {
            XCTAssertTrue("\(error)".contains("checksum"), "\(error)")
        }
        XCTAssertEqual(simctl.deviceCount, 0)
    }

    func testRecoveryCleansUpInterruptedOperations() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        // A resumption that exited after creating its simulator, and a hibernation that left a partial archive.
        let orphan = try makeDevice(simctl, state: "Shutdown")
        try JSONEncoder().encode(SnapshotState(device: orphan, ready: false))
            .write(to: snapshot.directory.appendingPathComponent(SnapshotFiles.state))
        try Data("x".utf8).write(to: snapshot.directory.appendingPathComponent("data-1.aar.partial"))
        let unfinished = store.appendingPathComponent("\(UUID().uuidString).simsnap", isDirectory: true)
        try FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: false)

        let listed = try XCTUnwrap(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).first)
        XCTAssertTrue(listed.isHibernated, "an unfinished resumption still lists the snapshot")
        XCTAssertEqual(listed.restoringDevice, orphan)

        await engine.recoverAll()
        XCTAssertFalse(simctl.exists(orphan))
        XCTAssertEqual(SnapshotEngine.readState(snapshot.directory), .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.directory.appendingPathComponent("data-1.aar.partial").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unfinished.path))
        XCTAssertNotNil(SnapshotEngine.readManifest(snapshot.directory))
    }

    func testLockedSnapshotIsBusyAndRefusesASecondOperation() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        let lock = try SnapshotLock.acquire(snapshot.directory)
        XCTAssertTrue(try XCTUnwrap(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).first).isBusy)
        do {
            try await engine.rename(snapshot.id, to: "Other")
            XCTFail("a held snapshot must refuse changes")
        } catch {}
        lock.release()
        try await engine.rename(snapshot.id, to: "Other")
        XCTAssertEqual(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).first?.name, "Other")
        try await engine.delete(snapshot.id)
        XCTAssertTrue(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).isEmpty)
    }

    func testMergingHidesASimulatorThatIsStillBeingRestored() throws {
        let restoring = UUID().uuidString
        let snapshot = SimulatorSnapshot(
            id: UUID().uuidString, name: "Phone", deviceType: deviceType, runtime: runtime, runtimeVersion: "27.0",
            runtimeBuild: nil, createdAt: Date(), hibernatedAt: Date(), archiveSize: 1, pooledBytes: 0, dataSize: 2, apps: [],
            directory: root, isBusy: true, resumedDevice: nil, restoringDevice: restoring)
        let simulator = try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": "simulator:\(restoring)", "platform": "ios", "connection": "simulator", "simulatorState": "Booting",
            "name": "Phone", "state": "disconnected", "session": "closed"]))
        let merged = SimulatorSnapshots.merging([simulator], snapshots: [snapshot])
        XCTAssertEqual(merged.map(\.udid), [snapshot.deviceID])
        let row = merged[0]
        XCTAssertFalse(row.isAvailable)
        XCTAssertFalse(row.isSimulator)
        XCTAssertFalse(row.canStartSimulator)
        XCTAssertFalse(row.isPad)
        XCTAssertEqual(row.osDescription, "iOS 27.0")
        XCTAssertEqual(SimulatorSnapshots.merging(merged, snapshots: [snapshot]).count, 1, "merging twice adds no duplicate")
    }

    func testSnapshotFolderOnAnUnmountedVolumeIsUnreachable() {
        XCTAssertFalse(SimulatorSnapshots.isReachable(URL(fileURLWithPath: "/Volumes/PhoneUse-Missing-\(UUID().uuidString)/Snapshots")))
        XCTAssertTrue(SimulatorSnapshots.isReachable(root))
        XCTAssertEqual(SimulatorSnapshots.productType("com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5"), "iPad Pro 11 inch M5")
    }

    func testSimulatorWithoutAppsHibernatesAndResumesFresh() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let source = simctl.add(name: "Empty", type: deviceType, state: "Shutdown")
        try Data("settings".utf8).write(to: devicesRoot.appendingPathComponent(source).appendingPathComponent("data/settings"))
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(source, name: nil).snapshot
        XCTAssertEqual(snapshot.apps, [])
        let resumed = try await engine.resume(snapshot.id)
        let udid = String(resumed.device.dropFirst("simulator:".count))
        XCTAssertEqual(simctl.state(udid), "Booted")
        XCTAssertFalse(simctl.calls.contains { $0.first == "install" || $0.first == "shutdown" })
    }

    func testOlderSnapshotIsListedButNotResumed() async throws {
        let simctl = FakeSimctl(devicesRoot: devicesRoot, runtime: runtime)
        let engine = makeEngine(simctl)
        let snapshot = try await engine.hibernate(try makeDevice(simctl, state: "Shutdown"), name: nil).snapshot
        var manifest = try XCTUnwrap(SnapshotEngine.readManifest(snapshot.directory))
        manifest.format = 2
        manifest.contents = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: snapshot.directory.appendingPathComponent(SnapshotFiles.manifest))
        // A manifest this version cannot read at all is kept too.
        let unreadable = store.appendingPathComponent("\(UUID().uuidString).simsnap", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: false)
        try Data("{\"format\": 9}".utf8).write(to: unreadable.appendingPathComponent(SnapshotFiles.manifest))
        await engine.recoverAll()
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadable.path))
        XCTAssertEqual(SnapshotEngine.list(store: store, devicesRoot: devicesRoot).map(\.id), [snapshot.id], "recovery keeps it")
        do {
            _ = try await engine.resume(snapshot.id)
            XCTFail("an older snapshot must not resume into an empty simulator")
        } catch {
            XCTAssertTrue("\(error)".contains("earlier version"), "\(error)")
        }
        XCTAssertFalse(simctl.calls.contains { $0.first == "create" })
    }

    func testContainerOutsideTheNewSimulatorIsRefused() throws {
        let device = devicesRoot.appendingPathComponent("D")
        XCTAssertNoThrow(try SnapshotEngine.containerURL(device.appendingPathComponent("data/Containers/Data/Application/X").path, in: device))
        for path in [devicesRoot.appendingPathComponent("E/data/Containers/Data/Application/X").path,
                     device.appendingPathComponent("data/Containers/Data/Application").path,
                     device.appendingPathComponent("data/Containers/Data/Application/X/../../../../Library").path, "/"] {
            XCTAssertThrowsError(try SnapshotEngine.containerURL(path, in: device), path)
        }
    }

    func testAppGroupsAreReadFromTheEntitlementsSectionOfThinAndUniversalExecutables() throws {
        let entitlements = try PropertyListSerialization.data(fromPropertyList: [
            "com.apple.security.application-groups": ["group.dev.example.wardrobe"]], format: .xml, options: 0)
        let thin = Self.machO(entitlements: entitlements)
        XCTAssertEqual(SimulatorAppEntitlements.entitlementsSection(in: thin), entitlements)
        var universal = Data([0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 1])
        universal.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0])  // offset 4096
        universal.append(Data(count: 4096 - universal.count))
        universal.append(thin)
        XCTAssertEqual(SimulatorAppEntitlements.entitlementsSection(in: universal), entitlements)
        XCTAssertNil(SimulatorAppEntitlements.entitlementsSection(in: Data("not a binary".utf8)))

        let bundle = root.appendingPathComponent("Wardrobe.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Wardrobe"], format: .binary, options: 0)
            .write(to: bundle.appendingPathComponent("Info.plist"))
        try universal.write(to: bundle.appendingPathComponent("Wardrobe"))
        XCTAssertEqual(SimulatorAppEntitlements.appGroups(of: bundle), ["group.dev.example.wardrobe"])
    }

    /// A 64-bit Mach-O header with one `__TEXT` segment holding `__entitlements`.
    private static func machO(entitlements: Data) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func name(_ text: String) { var bytes = Array(text.utf8); bytes += Array(repeating: 0, count: 16 - bytes.count); data.append(contentsOf: bytes) }
        let commandSize: UInt32 = 72 + 80
        let payload = UInt32(32 + commandSize)
        append(UInt32(0xFEED_FACF)); append(UInt32(0x0100_000C)); append(UInt32(0)); append(UInt32(2))
        append(UInt32(1)); append(commandSize); append(UInt32(0)); append(UInt32(0))
        append(UInt32(0x19)); append(commandSize); name("__TEXT")
        append(UInt64(0)); append(UInt64(0)); append(UInt64(0)); append(UInt64(0))
        append(UInt32(5)); append(UInt32(5)); append(UInt32(1)); append(UInt32(0))
        name("__entitlements"); name("__TEXT")
        append(UInt64(0)); append(UInt64(entitlements.count)); append(payload)
        append(UInt32(0)); append(UInt32(0)); append(UInt32(0)); append(UInt32(0)); append(UInt32(0)); append(UInt32(0)); append(UInt32(0))
        data.append(entitlements)
        return data
    }

    // MARK: Fixtures

    private static let dataContainer = "data/Containers/Data/Application/A"

    private func makeEngine(_ simctl: FakeSimctl) -> SnapshotEngine {
        var engine = SnapshotEngine(store: store, devicesRoot: devicesRoot,
                                    simctl: { arguments, _ in try simctl.run(arguments) },
                                    archiver: { _ = try await HostCommand.run("/usr/bin/aa", $0) })
        engine.appGroups = { $0.lastPathComponent == "Wardrobe.app" ? ["group.dev.example.unused", "group.dev.example.wardrobe"] : [] }
        return engine
    }

    /// A simulator with one third-party app, its data and app group, and system data that is not kept.
    private func makeDevice(_ simctl: FakeSimctl, state: String) throws -> String {
        let udid = simctl.add(name: "衣序 iPhone 17 Pro", type: deviceType, state: state)
        let device = devicesRoot.appendingPathComponent(udid)
        func container(_ path: String, _ identifier: String) throws -> URL {
            let url = device.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FakeSimctl.writeMetadata(identifier, to: url, fresh: false)
            return url
        }
        let data = try container(Self.dataContainer, "dev.example.wardrobe")
        let documents = data.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let closet = documents.appendingPathComponent("closet.json")
        try "10 items".write(to: closet, atomically: true, encoding: .utf8)
        XCTAssertEqual(setxattr(closet.path, "dev.example.tag", "kept", 4, 0, 0), 0)
        let asset = documents.appendingPathComponent("IMG_0001.HEIC")
        try Self.sharedAsset.write(to: asset)
        XCTAssertEqual(setxattr(asset.path, "dev.example.asset", "v1", 2, 0, 0), 0)
        chmod(asset.path, 0o640)
        var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
        utimensat(AT_FDCWD, asset.path, &times, 0)
        let group = try container("data/Containers/Shared/AppGroup/G", "group.dev.example.wardrobe")
        try "widget data".write(to: group.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)

        let app = device.appendingPathComponent("data/Containers/Bundle/Application/B/Wardrobe.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "dev.example.wardrobe", "CFBundleDisplayName": "衣序",
                                   "CFBundleShortVersionString": "1.2"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: app.appendingPathComponent("Info.plist"))

        // System data: Safari's container, Shortcuts' group, downloaded assets and others.
        let safari = try container("data/Containers/Data/Application/S", "com.apple.mobilesafari")
        try Data(Self.sharedAsset.reversed()).write(to: safari.appendingPathComponent("History.db"))
        _ = try container("data/Containers/Shared/AppGroup/H", "group.is.workflow.shortcuts")
        let systemAsset = device.appendingPathComponent("data/private/var/MobileAsset/AssetsV2/voice.asset")
        try FileManager.default.createDirectory(at: systemAsset.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(Self.sharedAsset.map { $0 ^ 0x5A }).write(to: systemAsset)
        let catalog = device.appendingPathComponent("datacom.apple.modelcatalog", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        try "catalog".write(to: catalog.appendingPathComponent("catalog"), atomically: true, encoding: .utf8)
        return udid
    }

    private func containerIdentity(_ container: URL) throws -> String {
        let data = try Data(contentsOf: container.appendingPathComponent(SnapshotEngine.containerMetadata))
        let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        return "\((plist["fresh"] as? Bool) == true ? "fresh" : "old"):\(plist["MCMMetadataIdentifier"] as? String ?? "")"
    }

    /// 1 MiB of varied bytes, identical in every fixture simulator, like a downloaded system asset.
    private static let sharedAsset: Data = {
        var state: UInt64 = 0x9E3779B97F4A7C15
        return Data((0..<(1 << 20)).map { _ in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        })
    }()

    private func extendedAttribute(_ name: String, of file: URL) throws -> String {
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = getxattr(file.path, name, &buffer, buffer.count, 0, 0)
        guard length >= 0 else { throw DeviceHubError.serviceFailed("missing \(name)") }
        return String(decoding: buffer.prefix(length), as: UTF8.self)
    }
}

/// Simulates the `simctl` commands hibernation and resumption use, with device folders on disk.
private final class FakeSimctl: @unchecked Sendable {
    private struct Device {
        var name: String
        var type: String
        var state: String
    }

    private let lock = NSLock()
    private let devicesRoot: URL
    private let runtime: String
    private var devices: [String: Device] = [:]
    private(set) var calls: [[String]] = []
    private(set) var installed: [String: [String]] = [:]
    /// Containers made on install, by simulator and identifier.
    private var containers: [String: [String: URL]] = [:]
    var entitledGroups = ["dev.example.wardrobe": ["group.dev.example.wardrobe", "group.dev.example.new"]]
    var failInstall = false
    var runtimeAvailable = true

    init(devicesRoot: URL, runtime: String) {
        self.devicesRoot = devicesRoot
        self.runtime = runtime
    }

    var deviceCount: Int { lock.withLock { devices.count } }
    func exists(_ udid: String) -> Bool { lock.withLock { devices[udid] != nil } }
    func state(_ udid: String) -> String? { lock.withLock { devices[udid]?.state } }
    func container(_ udid: String, _ bundleID: String) -> URL? { lock.withLock { containers[udid]?[bundleID] } }
    func groupContainer(_ udid: String, _ group: String) -> URL? { lock.withLock { containers[udid]?[group] } }

    static func writeMetadata(_ identifier: String, to container: URL, fresh: Bool) throws {
        try PropertyListSerialization.data(fromPropertyList: ["MCMMetadataIdentifier": identifier, "fresh": fresh], format: .binary, options: 0)
            .write(to: container.appendingPathComponent(SnapshotEngine.containerMetadata))
    }

    private func makeContainer(_ udid: String, _ folder: String, _ identifier: String) throws -> URL {
        if let existing = container(udid, identifier) { return existing }
        let url = devicesRoot.appendingPathComponent(udid).appendingPathComponent("data/Containers/\(folder)/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Library/Preferences"), withIntermediateDirectories: true)
        try Self.writeMetadata(identifier, to: url, fresh: true)
        try Data("fresh".utf8).write(to: url.appendingPathComponent("Library/Preferences/fresh.plist"))
        lock.withLock { containers[udid, default: [:]][identifier] = url }
        return url
    }

    func add(name: String, type: String, state: String) -> String {
        let udid = UUID().uuidString
        let directory = devicesRoot.appendingPathComponent(udid, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent("data"), withIntermediateDirectories: true)
        try? udid.write(to: directory.appendingPathComponent("device.plist"), atomically: true, encoding: .utf8)
        lock.withLock { devices[udid] = Device(name: name, type: type, state: state) }
        return udid
    }

    func run(_ arguments: [String]) throws -> String {
        lock.withLock { calls.append(arguments) }
        switch arguments.first {
        case "list" where arguments.dropFirst().first == "runtimes":
            return try json(["runtimes": [["identifier": runtime, "version": "27.0", "buildversion": "24A434",
                                           "isAvailable": lock.withLock { runtimeAvailable }]]])
        case "list":
            let udid = arguments[3]
            let rows: [[String: Any]] = lock.withLock {
                devices[udid].map { [["udid": udid, "name": $0.name, "state": $0.state, "deviceTypeIdentifier": $0.type,
                                      "dataPath": devicesRoot.appendingPathComponent(udid).appendingPathComponent("data").path]] } ?? []
            }
            return try json(["devices": [runtime: rows]])
        case "io":
            try Data([0x89, 0x50, 0x4E, 0x47]).write(to: URL(fileURLWithPath: arguments[4]))
            return ""
        case "shutdown":
            lock.withLock { devices[arguments[1]]?.state = "Shutdown" }
            return ""
        case "bootstatus":
            lock.withLock { devices[arguments[1]]?.state = "Booted" }
            return ""
        case "delete":
            lock.withLock { _ = devices.removeValue(forKey: arguments[1]) }
            try FileManager.default.removeItem(at: devicesRoot.appendingPathComponent(arguments[1]))
            return ""
        case "create":
            let udid = add(name: arguments[1], type: arguments[2], state: "Shutdown")
            try Data("fresh".utf8).write(to: devicesRoot.appendingPathComponent(udid).appendingPathComponent("data/fresh"))
            return udid
        case "install":
            if lock.withLock({ failInstall }) { throw DeviceHubError.serviceFailed("install failed") }
            let bundle = URL(fileURLWithPath: arguments[2])
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
            let identifier = try XCTUnwrap(info?["CFBundleIdentifier"] as? String)
            let target = devicesRoot.appendingPathComponent(arguments[1])
                .appendingPathComponent("data/Containers/Bundle/Application/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: bundle, to: target.appendingPathComponent(bundle.lastPathComponent))
            _ = try makeContainer(arguments[1], "Data/Application", identifier)
            lock.withLock { installed[arguments[1], default: []].append(bundle.lastPathComponent) }
            return ""
        case "get_app_container":
            let (udid, identifier) = (arguments[1], arguments[2])
            guard let data = container(udid, identifier) else { throw DeviceHubError.serviceFailed("not installed") }
            if arguments[3] == "data" { return data.path }
            return try (lock.withLock { entitledGroups[identifier] } ?? []).map { group in
                "\(group)\t\(try makeContainer(udid, "Shared/AppGroup", group).path)"
            }.joined(separator: "\n")
        default:
            throw DeviceHubError.serviceFailed("unexpected simctl \(arguments)")
        }
    }

    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
}

extension SnapshotObjectPool {
    var objectCount: Int {
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var count = 0
        while let url = walker?.nextObject() as? URL {
            if url.pathExtension == "lzfse" { count += 1 }
        }
        return count
    }
}
