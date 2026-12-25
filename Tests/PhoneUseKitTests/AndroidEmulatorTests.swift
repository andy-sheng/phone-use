import Foundation
import XCTest
@testable import PhoneUseKit

final class AndroidEmulatorTests: XCTestCase {
    private var home: URL!
    private var avdHome: URL { home.appendingPathComponent(".android/avd") }

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: avdHome, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    // MARK: Devices

    func testAnEmulatorKeepsItsAVDWhileItsIdentifierChanges() throws {
        let off = try emulator("avd:Pixel_9", simulatorState: "Shutdown")
        XCTAssertTrue(off.canStartSimulator)
        XCTAssertTrue(off.isAvailable)
        XCTAssertFalse(off.isReady)
        XCTAssertEqual(off.stoppedAVDName, "Pixel_9")
        XCTAssertEqual(off.deviceIdentifier, "Pixel_9")
        XCTAssertTrue(try emulator("avd:Pixel_9", simulatorState: "Booting").canStartSimulator)
        let closing = try emulator("avd:Pixel_9", simulatorState: "Shutting Down")
        XCTAssertFalse(closing.canStartSimulator)
        XCTAssertTrue(closing.isAvailable)

        let booted = try emulator("android:emulator-5554", state: "ready", simulatorState: "Booted")
        XCTAssertFalse(booted.canStartSimulator)
        XCTAssertNil(booted.stoppedAVDName)
        XCTAssertTrue(booted.isSameDevice(as: off))
        XCTAssertFalse(booted.isSameDevice(as: try emulator("avd:Tablet", avd: "Tablet", simulatorState: "Shutdown")))
        for identifier in ["android:emulator-5554", "emulator-5554", "AVD:pixel_9"] {
            XCTAssertTrue(booted.hasIdentifier(identifier), identifier)
        }
        XCTAssertFalse(booted.hasIdentifier("Pixel"))

        // Two phones without an AVD are not one device.
        let phone = try emulator("android:A", avd: nil, state: "ready", simulatorState: nil)
        XCTAssertFalse(phone.isSameDevice(as: try emulator("android:B", avd: nil, state: "ready", simulatorState: nil)))
    }

    func testActionsFollowThePowerStateAndNeedAnInstalledAVD() throws {
        let actions = AndroidDeviceManagement.availableActions
        XCTAssertEqual(actions(try emulator("avd:Pixel_9", simulatorState: "Shutdown")),
                       [.start, .showInFinder, .rename, .erase, .remove])
        XCTAssertEqual(actions(try emulator("avd:Pixel_9", simulatorState: "Booting")), [.start, .showInFinder, .rename])
        XCTAssertEqual(actions(try emulator("avd:Pixel_9", simulatorState: "Shutting Down")), [.showInFinder, .rename])
        XCTAssertEqual(actions(try emulator("android:emulator-5554", state: "ready", simulatorState: "Booted")),
                       [.restart, .collectBugReport, .shutDown, .showInFinder, .rename, .erase, .remove])
        XCTAssertEqual(actions(try emulator("android:emulator-5554", avd: nil, state: "ready", simulatorState: nil)),
                       [.restart, .collectBugReport, .shutDown, .showInFinder])
    }

    // MARK: Files

    func testAVDFolderComesFromItsIniFileOrSitsBesideIt() throws {
        let elsewhere = home.appendingPathComponent("Disks/Pixel.avd")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: avdHome.appendingPathComponent("Tablet.avd"), withIntermediateDirectories: true)
        try "avd.ini.encoding=UTF-8\npath=\(elsewhere.path)\n"
            .write(to: avdHome.appendingPathComponent("Pixel.ini"), atomically: true, encoding: .utf8)
        XCTAssertEqual(files("Pixel")?.folder.path, elsewhere.path)
        XCTAssertEqual(files("Tablet")?.folder.lastPathComponent, "Tablet.avd")
        XCTAssertNil(files("Missing"))
        XCTAssertNil(files("../Pixel"))
        XCTAssertTrue(AVDFiles.isTaken("Pixel", environment: [:], home: home.path))
        XCTAssertFalse(AVDFiles.isTaken("Missing", environment: [:], home: home.path))
    }

    func testEditingTheConfigurationKeepsEverythingElse() {
        var config = AVDConfig("AvdId = Pixel\nhw.ramSize=2G\navd.ini.displayname=Pixel=9\n")
        XCTAssertEqual(config["AvdId"], "Pixel")
        XCTAssertEqual(config["avd.ini.displayname"], "Pixel=9")
        XCTAssertNil(config["hw"])
        config["avd.ini.displayname"] = "测试机"
        config["hw.keyboard"] = "yes"
        config["hw.ramSize"] = nil
        XCTAssertEqual(config.text, "AvdId = Pixel\navd.ini.displayname=测试机\nhw.keyboard=yes\n")
    }

    func testErasingKeepsOnlyWhatDefinesTheEmulator() throws {
        let files = try makeAVD("Pixel", contents: ["userdata-qemu.img", "cache.img", "sdcard.img", "userdata.img", "snapshots/default_boot/ram.bin"])
        try AndroidEmulatorLifecycle.erase(files)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: files.folder.path).sorted(),
                       ["config.ini", "sdcard.img", "userdata.img"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.ini.path))
    }

    func testDeletingRemovesOneEmulatorAndNeverAnotherFolder() throws {
        let kept = try makeAVD("Tablet", contents: ["userdata.img"])
        let files = try makeAVD("Pixel", contents: ["userdata.img"])
        try AndroidEmulatorLifecycle.remove(files)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.ini.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.config.path))

        // An ini file that names some other folder loses nothing.
        let documents = home.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try "hello".write(to: documents.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        try "path=\(documents.path)\n".write(to: avdHome.appendingPathComponent("Odd.ini"), atomically: true, encoding: .utf8)
        let odd = try XCTUnwrap(self.files("Odd"))
        XCTAssertThrowsError(try AndroidEmulatorLifecycle.remove(odd))
        XCTAssertThrowsError(try AndroidEmulatorLifecycle.erase(odd))
        XCTAssertTrue(FileManager.default.fileExists(atPath: documents.appendingPathComponent("config.ini").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: odd.ini.path))
    }

    func testOnlyALiveEmulatorHoldsItsAVD() throws {
        let files = try makeAVD("Pixel", contents: [])
        XCTAssertNil(files.emulatorPID)
        // A crash leaves the lock behind, and another program may have its process number now.
        try "\(getpid())\0".write(to: files.folder.appendingPathComponent("hardware-qemu.ini.lock"), atomically: true, encoding: .utf8)
        XCTAssertNil(files.emulatorPID)
    }

    // MARK: Creation

    func testNamesBecomeIdentifiersTheSDKAccepts() throws {
        func identifier(_ name: String, taken: Set<String> = []) -> String {
            AndroidEmulatorLifecycle.unusedIdentifier(for: name, fallback: "Pixel 9 API 37.0", isTaken: taken.contains)
        }
        XCTAssertEqual(identifier("Pixel 9 (Work)"), "Pixel_9_Work")
        XCTAssertEqual(identifier("测试机"), "Pixel_9_API_37.0")
        XCTAssertEqual(identifier("测试机 2"), "Pixel_9_API_37.0", "A name without its letters says nothing")
        XCTAssertEqual(identifier("-wipe-data"), "wipe-data")
        XCTAssertEqual(identifier("Pixel", taken: ["Pixel", "Pixel_2"]), "Pixel_3")
        for name in ["测试机 (一)", "Pixel-9_a.b"] { XCTAssertEqual(try AndroidEmulatorLifecycle.checkedName(" \(name) "), name) }
        for name in ["", "  ", "a\nb", "a=b/c", String(repeating: "a", count: 101)] {
            XCTAssertThrowsError(try AndroidEmulatorLifecycle.checkedName(name), name)
        }
    }

    func testModelsListPixelsFirstWithoutLegacyHardware() {
        let output = """
        Available Android devices:
        id: 0 or "Galaxy Nexus"
            Name: Galaxy Nexus
            OEM : Google
        ---------
        id: 3 or "pixel_9"
            Name: Pixel 9
            OEM : Google
        ---------
        id: 4 or "pixel_10_pro"
            Name: Pixel 10 Pro
            OEM : Google
        ---------
        id: 5 or "medium_phone"
            Name: Medium Phone
            OEM : Generic
        ---------
        id: 6 or "wearos_small_round"
            Name: Wear OS Small Round
            OEM : Google
            Tag : android-wear
        """
        let models = AndroidEmulatorLifecycle.decodeModels(Data(output.utf8))
        XCTAssertEqual(models.map(\.identifier), ["pixel_10_pro", "pixel_9", "medium_phone", "wearos_small_round"])
        XCTAssertEqual(models.last?.tag, "android-wear")
        XCTAssertEqual(AndroidEmulatorLifecycle.defaultName(
            model: .init(identifier: "pixel_9", name: "Pixel 9", productFamily: "Android"),
            runtime: "system-images;android-37.0;google_apis_playstore;arm64-v8a"), "Pixel 9 API 37.0")
    }

    func testSystemImagesAreTheOnesThisMacRunsNewestFirst() throws {
        #if arch(arm64)
        let (abi, foreign) = ("arm64-v8a", "x86_64")
        #else
        let (abi, foreign) = ("x86_64", "arm64-v8a")
        #endif
        let sdk = home.appendingPathComponent("sdk")
        func install(_ platform: String, _ tag: String, _ abi: String, api: String, release: String?) throws {
            let folder = sdk.appendingPathComponent("system-images/\(platform)/\(tag)/\(abi)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "AndroidVersion.ApiLevel=\(api)\nSystemImage.TagDisplay=\(tag)\n"
                .write(to: folder.appendingPathComponent("source.properties"), atomically: true, encoding: .utf8)
            if let release {
                try "ro.build.version.release=\(release)\n".write(to: folder.appendingPathComponent("build.prop"), atomically: true, encoding: .utf8)
            }
        }
        try install("android-9", "default", abi, api: "9", release: nil)
        try install("android-36", "google_apis", abi, api: "36", release: "16")
        try install("android-36", "google_apis_playstore", abi, api: "36", release: "16")
        try install("android-37", "google_apis", foreign, api: "37", release: "17")
        try install("android-34", "android-wear", abi, api: "34", release: "14")
        let images = AndroidEmulatorLifecycle.SystemImage.installed(in: sdk)
        XCTAssertEqual(images.map(\.identifier), [
            "system-images;android-36;google_apis_playstore;\(abi)", "system-images;android-36;google_apis;\(abi)",
            "system-images;android-34;android-wear;\(abi)", "system-images;android-9;default;\(abi)",
        ])
        XCTAssertEqual(images.first?.name, "Android 16 (API 36) · google_apis_playstore")
        XCTAssertTrue(images.allSatisfy { AndroidEmulatorLifecycle.isRuntime($0.identifier) })
        XCTAssertFalse(AndroidEmulatorLifecycle.isRuntime("com.apple.CoreSimulator.SimRuntime.iOS-27-0"))

        let phone = AndroidEmulatorLifecycle.Model(identifier: "pixel_9", name: "Pixel 9")
        let watch = AndroidEmulatorLifecycle.Model(identifier: "wear", name: "Wear", tag: "android-wear")
        XCTAssertEqual(images[0].models(from: [phone, watch]), [phone])
        XCTAssertEqual(images[2].models(from: [phone, watch]), [watch])
        XCTAssertEqual(AndroidEmulatorLifecycle.SystemImage.installed(in: home.appendingPathComponent("none")), [])
    }

    func testNewestCommandLineToolsAndTheirErrorsAreUsed() throws {
        let sdk = home.appendingPathComponent("sdk")
        XCTAssertNil(AndroidEmulatorLifecycle.SDKTools.avdmanager(in: sdk))
        for version in ["9.0", "19.0", "latest"] {
            _ = try script("sdk/cmdline-tools/\(version)/bin/avdmanager", "exit 0")
            XCTAssertEqual(AndroidEmulatorLifecycle.SDKTools.avdmanager(in: sdk),
                           sdk.appendingPathComponent("cmdline-tools/\(version)/bin/avdmanager").path)
        }
        XCTAssertEqual(AndroidEmulatorLifecycle.SDKTools.message("[===   ] 25% Loading...\rError: Package path is not valid.\nValid paths are:\nnull\n"),
                       "Package path is not valid.\nValid paths are:")
        XCTAssertEqual(AndroidEmulatorLifecycle.SDKTools.message("Unsupported class file"), "Unsupported class file")
    }

    // MARK: Starting

    func testClientsThatStartOneEmulatorShareItsProcess() async throws {
        let name = "PhoneUse_Test_\(UUID().uuidString.prefix(8))"
        let booted = home.appendingPathComponent("booted").path
        let arguments = home.appendingPathComponent("arguments").path
        let emulator = try script("emulator/emulator", "echo \"$@\" >> '\(arguments)'; sleep 1; touch '\(booted)'; exec sleep 5")
        let adb = try script("platform-tools/adb", """
        [ -e '\(booted)' ] || { echo 'List of devices attached'; exit 0; }
        case "$*" in
        devices) printf 'List of devices attached\\nR5CT\\tdevice\\nemulator-5554\\tdevice\\nemulator-5556\\tdevice\\n' ;;
        '-s emulator-5554 emu avd name') printf 'Another\\r\\nOK\\r\\n' ;;
        '-s emulator-5556 emu avd name') printf '\(name)\\r\\nOK\\r\\n' ;;
        '-s emulator-5556 shell getprop sys.boot_completed') echo 1 ;;
        esac
        """)
        let logs = home!
        async let first = AndroidEmulators.start(name, emulator: emulator, adb: adb, logDirectory: logs, timeout: .seconds(20))
        async let second = AndroidEmulators.start(name, emulator: emulator, adb: adb, logDirectory: logs, timeout: .seconds(20))
        let serials = try await [first, second]
        XCTAssertEqual(serials, ["android:emulator-5556", "android:emulator-5556"])
        XCTAssertEqual(try String(contentsOfFile: arguments, encoding: .utf8), "-avd \(name) -qt-hide-window\n")
    }

    func testAnEmulatorThatQuitsReportsItsOwnError() async throws {
        let name = "PhoneUse_Test_\(UUID().uuidString.prefix(8))"
        let emulator = try script("emulator/emulator", "echo 'INFO    | starting'; echo 'ERROR   | Not enough disk space' >&2; exit 1")
        let adb = try script("platform-tools/adb", "echo 'List of devices attached'")
        do {
            _ = try await AndroidEmulators.start(name, emulator: emulator, adb: adb, logDirectory: home, timeout: .seconds(20))
            XCTFail("The emulator quit")
        } catch {
            XCTAssertTrue("\(error)".contains("Not enough disk space"), "\(error)")
            XCTAssertFalse("\(error)".contains("starting"), "\(error)")
        }
    }

    // MARK: Helpers

    private func files(_ name: String) -> AVDFiles? { AVDFiles(name: name, environment: [:], home: home.path) }

    private func makeAVD(_ name: String, contents: [String]) throws -> AVDFiles {
        let folder = avdHome.appendingPathComponent("\(name).avd")
        for path in ["config.ini"] + contents {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x=1\n".write(to: file, atomically: true, encoding: .utf8)
        }
        try "path=\(folder.path)\n".write(to: avdHome.appendingPathComponent("\(name).ini"), atomically: true, encoding: .utf8)
        return try XCTUnwrap(files(name))
    }

    private func script(_ path: String, _ body: String) throws -> String {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n\(body)\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }

    private func emulator(_ udid: String, avd: String? = "Pixel_9", state: String = "disconnected",
                          simulatorState: String?) throws -> DeviceSummary {
        var fields: [String: Any] = ["udid": udid, "platform": "android", "connection": "emulator", "name": "Pixel 9",
                                     "productVersion": "16", "state": state, "session": "closed"]
        fields["avd"] = avd
        fields["simulatorState"] = simulatorState
        return try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}
