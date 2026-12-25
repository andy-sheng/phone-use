import Foundation

/// Creating, renaming, erasing and deleting Android emulators, the counterpart of
/// `SimulatorLifecycle`. Creation goes through the SDK's `avdmanager`, which needs Java; the rest
/// changes the AVD's files as Android Studio's Device Manager does.
public enum AndroidEmulatorLifecycle {
    public typealias Runtime = SimulatorLifecycle.Runtime
    static let runtimePrefix = "system-images;"
    static let family = "Android"

    /// Whether a runtime identifier from `creationOptions` is an Android system image.
    public static func isRuntime(_ identifier: String) -> Bool { identifier.hasPrefix(runtimePrefix) }

    // MARK: Creation

    /// The installed system images this Mac can run, newest first, each with the models that fit it.
    /// Empty when the SDK has no such image.
    public static func creationOptions() async throws -> [Runtime] {
        try await creationOptions(tools: SDKTools.find())
    }

    private static func creationOptions(tools: SDKTools) async throws -> [Runtime] {
        let images = SystemImage.installed(in: tools.root)
        // Listing models needs Java, which someone without any image may not have either.
        guard !images.isEmpty else { return [] }
        let models = decodeModels(try await tools.avdmanager(["list", "device"]))
        return images.compactMap { image in
            let supported = image.models(from: models)
            guard !supported.isEmpty else { return nil }
            return Runtime(identifier: image.identifier, name: image.name, version: image.version,
                           supportedDeviceTypes: supported.map { .init(identifier: $0.identifier, name: $0.name, productFamily: family) })
        }
    }

    /// What Android Studio calls such an emulator, as `Pixel 9 API 37.0`.
    public static func defaultName(model: Runtime.Model, runtime: String) -> String {
        let platform = runtime.split(separator: ";").dropFirst().first ?? ""
        return "\(model.name.filter { isAllowed($0) }) API \(platform.replacingOccurrences(of: "android-", with: ""))"
    }

    /// Returns the exact discovery identifier. Creation leaves the emulator shut down.
    public static func create(name: String?, deviceType: String, runtime: String) async throws -> String {
        let tools = try await SDKTools.find()
        guard let model = try await creationOptions(tools: tools).first(where: { $0.id == runtime })?
            .supportedDeviceTypes.first(where: { $0.id == deviceType }) else {
            throw DeviceHubError.serviceFailed(L("The selected simulator model and runtime are unavailable or incompatible."))
        }
        let fallback = defaultName(model: model, runtime: runtime)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName = trimmed.isEmpty ? fallback : try checkedName(trimmed)
        let identifier = unusedIdentifier(for: displayName, fallback: fallback) { AVDFiles.isTaken($0) }
        _ = try await tools.avdmanager(["create", "avd", "--name", identifier, "--package", runtime, "--device", deviceType])
        guard let files = AVDFiles(name: identifier) else {
            throw DeviceHubError.serviceFailed(L("The Android SDK did not create the emulator."))
        }
        try edit(files) { configure(&$0, identifier: identifier, displayName: displayName, runtime: runtime) }
        return AndroidEmulators.idPrefix + identifier
    }

    /// `avdmanager` leaves the Mac's keyboard, the GPU and the Play Store off, unlike Android Studio.
    static func configure(_ config: inout AVDConfig, identifier: String, displayName: String, runtime: String) {
        config["AvdId"] = identifier
        config["avd.ini.displayname"] = displayName
        config["hw.keyboard"] = "yes"
        config["hw.gpu.enabled"] = "yes"
        config["hw.gpu.mode"] = "auto"
        config["hw.camera.front"] = "emulated"
        config["PlayStore.enabled"] = runtime.contains("playstore") ? "true" : "false"
    }

    // MARK: Names

    /// The characters Android Studio takes in a name, and letters and digits of every language.
    private static func isAllowed(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || " ._-()".unicodeScalars.contains($0) }
    }

    static func checkedName(_ text: String) throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw DeviceHubError.serviceFailed(L("Enter a simulator name.")) }
        guard name.count <= 100, name.allSatisfy(isAllowed) else {
            throw DeviceHubError.serviceFailed(L("Use at most 100 letters, digits, spaces and . _ - ( ) in an Android emulator’s name."))
        }
        return name
    }

    /// The name the SDK's tools and files use, which allows only some ASCII characters.
    static func unusedIdentifier(for name: String, fallback: String, isTaken: (String) -> Bool) -> String {
        func identifier(_ name: String) -> String {
            name.split { !($0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))) }.joined(separator: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        }
        let base = [name, fallback].map(identifier).first { $0.contains(where: \.isLetter) } ?? family
        var candidate = base
        var number = 2
        while isTaken(candidate) {
            candidate = "\(base)_\(number)"
            number += 1
        }
        return candidate
    }

    // MARK: Management

    /// Changes the name people see, also while the emulator runs. Its identifier stays the same, as
    /// an iOS simulator's does.
    public static func rename(_ device: DeviceSummary, to name: String) async throws {
        let name = try checkedName(name)
        try edit(files(of: device)) { $0["avd.ini.displayname"] = name }
    }

    /// Shuts the emulator down and returns it to its first boot.
    public static func erase(_ device: DeviceSummary) async throws {
        let files = try files(of: device)
        try await stop(device, files: files)
        try erase(files)
    }

    /// Shuts the emulator down and deletes it with all its data.
    public static func remove(_ device: DeviceSummary) async throws {
        let files = try files(of: device)
        try await stop(device, files: files)
        try remove(files)
    }

    /// What Android Studio keeps when it wipes an AVD; the emulator makes everything else again.
    private static let keptFiles: Set<String> = ["config.ini", "sdcard.img", "user-settings.ini", "boot.prop",
                                                 "environments", "environment.ini", "userdata.img"]

    static func erase(_ files: AVDFiles) throws {
        try checkFolder(files)
        for item in try FileManager.default.contentsOfDirectory(at: files.folder, includingPropertiesForKeys: nil)
        where !keptFiles.contains(item.lastPathComponent) {
            try FileManager.default.removeItem(at: item)
        }
    }

    static func remove(_ files: AVDFiles) throws {
        try checkFolder(files)
        // Without its ini file the AVD is gone for every tool, even if deleting the folder fails.
        try FileManager.default.removeItem(at: files.ini)
        try FileManager.default.removeItem(at: files.folder)
    }

    /// The ini file may name any folder; only one that looks like an AVD may lose its files.
    private static func checkFolder(_ files: AVDFiles) throws {
        guard files.folder.pathExtension == "avd", FileManager.default.fileExists(atPath: files.config.path) else {
            throw DeviceHubError.serviceFailed(L("\(files.folder.path) is not the folder of an Android emulator. Nothing was deleted."))
        }
    }

    static func files(of device: DeviceSummary) throws -> AVDFiles {
        guard let name = device.avd else {
            throw DeviceHubError.capabilityUnavailable(L("Managing this device as an Android emulator"))
        }
        guard let files = AVDFiles(name: name) else {
            throw DeviceHubError.serviceFailed(L("The folder of AVD \(name) was not found"))
        }
        return files
    }

    private static func stop(_ device: DeviceSummary, files: AVDFiles) async throws {
        if device.isAndroidEmulator { try await AndroidDeviceManagement.shutDown(device) }
        guard files.emulatorPID == nil else {
            throw DeviceHubError.deviceNotReady(L("The emulator \(device.name) is still running. Shut it down and try again."))
        }
    }

    private static func edit(_ files: AVDFiles, _ change: (inout AVDConfig) -> Void) throws {
        var config = AVDConfig(try String(contentsOf: files.config, encoding: .utf8))
        change(&config)
        try config.text.write(to: files.config, atomically: true, encoding: .utf8)
    }

    // MARK: SDK

    struct Model: Equatable {
        let identifier: String
        let name: String
        /// Set for anything but phones and tablets, such as `android-wear`.
        var tag: String?
        var maker: String?

        /// Hardware and screen shapes from before Pixel, which no current image is made for.
        var isLegacy: Bool { tag == nil && ["Google", "Generic"].contains(maker) && identifier.contains(" ") }
    }

    /// Reads `avdmanager list device`, Pixel phones first from the newest.
    static func decodeModels(_ output: Data) -> [Model] {
        var models: [Model] = []
        for line in AndroidEmulators.lines(output) {
            if line.hasPrefix("id: "), let quoted = line.firstIndex(of: "\""), line.hasSuffix("\"") {
                let identifier = String(line[line.index(after: quoted)...].dropLast())
                models.append(Model(identifier: identifier, name: identifier))
            } else if let last = models.popLast() {
                let value = line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                let field = line.split(separator: ":").first?.trimmingCharacters(in: .whitespaces)
                models.append(Model(identifier: last.identifier, name: field == "Name" ? value : last.name,
                                    tag: field == "Tag" ? value : last.tag, maker: field == "OEM" ? value : last.maker))
            }
        }
        func generation(_ model: Model) -> Int {
            guard model.name.hasPrefix("Pixel") else { return -1 }
            return Int(model.name.dropFirst("Pixel ".count).prefix(while: \.isNumber)) ?? 0
        }
        return models.filter { !$0.isLegacy }.sorted {
            (generation($1), $0.name) < (generation($0), $1.name)
        }
    }

    /// A system image in `<sdk>/system-images/<platform>/<tag>/<abi>`.
    struct SystemImage: Equatable {
        let identifier: String
        let name: String
        let version: String
        let apiLevel: String
        let tag: String

        static func installed(in sdk: URL) -> [SystemImage] {
            #if arch(arm64)
            let abi = "arm64-v8a"
            #else
            let abi = "x86_64"
            #endif
            let root = sdk.appendingPathComponent("system-images")
            func folders(_ url: URL) -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] }
            let images = folders(root).flatMap { platform in
                folders(root.appendingPathComponent(platform)).compactMap { tag in
                    SystemImage(folder: root.appendingPathComponent("\(platform)/\(tag)/\(abi)"), path: [platform, tag, abi])
                }
            }
            let preferred = ["google_apis_playstore", "google_apis"]
            return images.sorted {
                let order = $0.apiLevel.compare($1.apiLevel, options: .numeric)
                guard order == .orderedSame else { return order == .orderedDescending }
                let ranks = [$0, $1].map { preferred.firstIndex(of: $0.tag) ?? preferred.count }
                return (ranks[0], $0.tag) < (ranks[1], $1.tag)
            }
        }

        private init?(folder: URL, path: [String]) {
            guard let source = try? String(contentsOf: folder.appendingPathComponent("source.properties"), encoding: .utf8) else { return nil }
            let properties = AVDConfig(source)
            let build = AVDConfig((try? String(contentsOf: folder.appendingPathComponent("build.prop"), encoding: .utf8)) ?? "")
            apiLevel = properties["AndroidVersion.ApiLevel"] ?? path[0].replacingOccurrences(of: "android-", with: "")
            tag = path[1]
            version = build["ro.build.version.release"] ?? build["ro.system.build.version.release"] ?? apiLevel
            let kind = properties["SystemImage.TagDisplay"]?.split(separator: ",").first.map(String.init) ?? tag
            name = "Android \(version) (API \(apiLevel)) · \(kind)"
            identifier = runtimePrefix + path.joined(separator: ";")
        }

        /// Watches, TVs and cars have images of their own; the others run on phones and tablets.
        func models(from models: [Model]) -> [Model] {
            let own = models.filter { $0.tag == tag }
            return own.isEmpty ? models.filter { $0.tag == nil } : own
        }
    }

    struct SDKTools {
        let root: URL

        static func find() async throws -> SDKTools {
            let adb = try? await DeviceHub.shared.androidADBPath()
            guard let emulator = AndroidEmulators.emulatorPath(adb: adb) else {
                throw DeviceHubError.serviceFailed(L("The Android SDK and its emulator were not found on this Mac. Install Android Studio, then try again."))
            }
            return SDKTools(root: URL(fileURLWithPath: emulator).deletingLastPathComponent().deletingLastPathComponent())
        }

        func avdmanager(_ arguments: [String]) async throws -> Data {
            guard let tool = Self.avdmanager(in: root) else {
                throw DeviceHubError.serviceFailed(L("Creating an Android emulator needs the Android SDK Command-line Tools. In Android Studio, open Settings › Languages & Frameworks › Android SDK › SDK Tools and install them."))
            }
            guard let java = await Self.javaHome() else {
                throw DeviceHubError.serviceFailed(L("Creating an Android emulator needs Java 17 or later. Android Studio includes it."))
            }
            do {
                return try await AndroidEmulators.run(tool, arguments, environment: ["JAVA_HOME": java], timeout: .seconds(60))
            } catch DeviceHubError.serviceFailed(let output) {
                throw DeviceHubError.serviceFailed(Self.message(output))
            }
        }

        /// `latest`, or else the newest of the versions installed side by side.
        static func avdmanager(in root: URL) -> String? {
            let tools = root.appendingPathComponent("cmdline-tools")
            let versions = ((try? FileManager.default.contentsOfDirectory(atPath: tools.path)) ?? [])
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            return (["latest"] + versions).map { tools.appendingPathComponent("\($0)/bin/avdmanager").path }
                .first(where: FileManager.default.isExecutableFile(atPath:))
        }

        /// An app opened from Finder has no `JAVA_HOME`. Android Studio's own Java always suits its SDK.
        private static func javaHome() async -> String? {
            let applications = ["/Applications", NSHomeDirectory() + "/Applications"].flatMap { folder in
                ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                    .filter { $0.hasPrefix("Android Studio") }.sorted().map { "\(folder)/\($0)/Contents/jbr/Contents/Home" }
            }
            let registered = try? await AndroidEmulators.run("/usr/libexec/java_home", ["-v", "17+"], timeout: .seconds(5))
            let candidates = applications + [ProcessInfo.processInfo.environment["JAVA_HOME"],
                                             registered.flatMap { AndroidEmulators.lines($0).first },
                                             "/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home"].compactMap { $0 }
            return candidates.first { FileManager.default.isExecutableFile(atPath: $0 + "/bin/java") }
        }

        /// The tool's own explanation, without the progress bar it draws around it.
        static func message(_ output: String) -> String {
            guard let error = output.range(of: "Error: ") else { return output }
            return output[error.upperBound...].split(whereSeparator: \.isNewline).filter { $0 != "null" }.joined(separator: "\n")
        }
    }
}
