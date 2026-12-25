import PhoneUseKit
import Foundation
import UniformTypeIdentifiers

let usage = """
usage: phone-use [--device <name|udid|android:serial|simulator:udid>] <command>
  list
  list-simulator-options           list runtime ID, device type ID and model
                                   of iOS simulators and Android emulators
  create-simulator <runtime-id> <device-type-id> [name]
  start-simulator <simulator:udid|avd:name>
                                   wait until it has booted and print its identifier
  delete-simulator <simulator:udid|avd:name>
  hibernate-simulator <simulator:udid> [snapshot-name]
                                   save the simulator as a snapshot, then delete it
  resume-simulator <snapshot:id>   create and boot a simulator from a snapshot
  delete-simulator-snapshot <snapshot:id>
  simulator-status-bar <screenshot|clear>
  simulator-open-url <url>
  simulator-push <bundle-id> <file.apns>
  pair                             show the Trust prompt on the device
  reveal-developer-mode            make the Developer Mode switch appear in Settings
  mount                            mount the Developer Disk Image
  remote-address [<host[:port]>|--clear]
                                   show or set where to reach an iOS device beyond
                                   the local network, such as its Tailscale name
  tap <x> <y>                      normalized 0...1 coordinates
  swipe <x1> <y1> <x2> <y2> [ms]
  longpress <x> <y> [ms]
  press <button>[+<button>...] [ms]
                                   hold buttons together with +, as in lock+volume_up:
                                   \(HardwareButton.allCases.map(\.rawValue).joined(separator: ", "))
  screenshot <file.png>
  read-clipboard [folder]          print the device clipboard's text, leaving it unchanged,
                                   and save its images to the folder
  write-clipboard [image-file...]  replace the device clipboard with the images, or with
                                   the text on standard input
  install <package-path|http(s)-url>
  launch <bundle-id|package-name>
  bench                            screenshot polling rate
  serve [port]                     local web video preview (default: 8765)

Needs a running phone-use (or a daemon at $PHONEUSE_SOCKET).
"""

var arguments = Array(CommandLine.arguments.dropFirst())
var deviceQuery: String?
if let index = arguments.firstIndex(of: "--device"), index + 1 < arguments.count {
    deviceQuery = arguments[index + 1]
    arguments.removeSubrange(index...index + 1)
}

@MainActor
func number(_ index: Int) -> Double {
    guard index < arguments.count, let value = Double(arguments[index]) else {
        print(usage)
        exit(2)
    }
    return value
}

@MainActor
func argument(_ index: Int) -> String {
    guard index < arguments.count else {
        print(usage)
        exit(2)
    }
    return arguments[index]
}

@MainActor
func udid(_ hub: DeviceHub) async throws -> String {
    let devices = try await hub.devices()
    if let deviceQuery {
        let needle = deviceQuery.lowercased()
        if let match = devices.first(where: { $0.udid.lowercased() == needle || $0.name.lowercased().contains(needle) }) {
            return match.udid
        }
        throw DeviceHubError.deviceNotFound(deviceQuery)
    }
    guard let first = devices.first(where: \.isAttached) else { throw DeviceHubError.deviceNotFound("<any>") }
    return first.udid
}

@MainActor
func run() async throws {
    guard let command = arguments.first else {
        print(usage)
        exit(2)
    }
    let hub = DeviceHub.shared
    switch command {
    case "list-simulator-options":
        let options = await SimulatorCreation.options()
        for problem in options.problems {
            FileHandle.standardError.write(Data("\(problem.platform): \(problem.reason)\n".utf8))
        }
        if options.runtimes.isEmpty, !options.problems.isEmpty { exit(1) }
        for runtime in options.runtimes {
            for model in runtime.supportedDeviceTypes {
                print([runtime.id, model.id, model.name].joined(separator: "\t"))
            }
        }
    case "create-simulator":
        guard (3...4).contains(arguments.count) else { print(usage); exit(2) }
        let id = try await SimulatorCreation.create(name: arguments.count == 4 ? arguments[3] : nil,
                                                    deviceType: arguments[2], runtime: arguments[1])
        print(id)
    case "start-simulator", "delete-simulator":
        guard arguments.count == 2, deviceQuery == nil else { print(usage); exit(2) }
        let id = arguments[1]
        guard let device = try await hub.devices().first(where: {
            ($0.isSimulator && $0.id.caseInsensitiveCompare(id) == .orderedSame) || ($0.avd != nil && $0.hasIdentifier(id))
        }) else {
            throw DeviceHubError.deviceNotFound(id)
        }
        switch (command, device.isAndroid) {
        case ("start-simulator", true):
            let booted = try await AndroidEmulators.start(device)
            try await hub.waitUntilReady(booted)
            print(booted)
        case ("start-simulator", false):
            try await SimulatorLifecycle.start(device)
            try await hub.waitUntilReady(device.id)
            print(device.id)
        case (_, true): try await AndroidEmulatorLifecycle.remove(device)
        case (_, false): try await SimulatorLifecycle.remove(device)
        }
    case "delete-simulator-snapshot":
        guard arguments.count == 2, deviceQuery == nil else { print(usage); exit(2) }
        // A snapshot a running simulator was resumed from is listed as that simulator, not as a device.
        guard let snapshot = SimulatorSnapshots.list().first(where: {
            $0.deviceID.caseInsensitiveCompare(arguments[1]) == .orderedSame
        }) else {
            throw DeviceHubError.deviceNotFound(arguments[1])
        }
        try await SimulatorSnapshots.delete(snapshot)
    case "hibernate-simulator", "resume-simulator":
        let hibernating = command == "hibernate-simulator"
        guard arguments.count == 2 || (hibernating && arguments.count == 3), deviceQuery == nil else { print(usage); exit(2) }
        let id = arguments[1]
        guard let device = try await hub.devices().first(where: {
            (hibernating ? $0.isSimulator : $0.isHibernated) && $0.id.caseInsensitiveCompare(id) == .orderedSame
        }) else {
            throw DeviceHubError.deviceNotFound(id)
        }
        await hub.closeSession(for: device.id)
        switch command {
        case "hibernate-simulator":
            let result = try await SimulatorSnapshots.hibernate(device, name: arguments.count == 3 ? arguments[2] : nil)
            print([result.snapshot.deviceID, result.snapshot.directory.path,
                   ByteCountFormatter.string(fromByteCount: result.snapshot.totalBytes, countStyle: .file),
                   "stored " + ByteCountFormatter.string(fromByteCount: result.storedBytes, countStyle: .file),
                   "freed " + ByteCountFormatter.string(fromByteCount: result.freedBytes, countStyle: .file)].joined(separator: "\t"))
            for path in result.skipped { FileHandle.standardError.write(Data("skipped unreadable \(path)\n".utf8)) }
        default:
            print(try await SimulatorSnapshots.resume(device).device)
        }
    case "simulator-status-bar", "simulator-open-url", "simulator-push":
        let action: SimulatorDeveloperAction
        switch command {
        case "simulator-status-bar":
            guard arguments.count == 2 else { print(usage); exit(2) }
            switch arguments[1] {
            case "screenshot": action = .screenshotStatusBar
            case "clear": action = .clearStatusBar
            default: print(usage); exit(2)
            }
        case "simulator-open-url":
            guard arguments.count == 2 else { print(usage); exit(2) }
            action = .openURL(arguments[1])
        default:
            guard arguments.count == 3 else { print(usage); exit(2) }
            let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: arguments[2]))
            defer { try? file.close() }
            let data = try file.read(upToCount: 4097) ?? Data()
            guard let payload = String(data: data, encoding: .utf8) else {
                throw DeviceHubError.serviceFailed("Use a UTF-8 APNs JSON file of at most 4096 bytes.")
            }
            action = .push(bundleID: arguments[1], payload: payload)
        }
        try action.validate()
        let target = try await hub.device(for: deviceQuery, requireUnique: true)
        try await action.run(on: target)
    case "serve":
        let value = arguments.count > 1 ? arguments[1] : "8765"
        guard let port = UInt16(value), port > 0, arguments.count <= 2 else {
            throw DeviceHubError.serviceFailed("Usage: phone-use [--device <device>] serve [1...65535]")
        }
        try await serveWebPreview(deviceQuery: deviceQuery, port: port)
    case "list":
        for device in try await hub.devices() {
            print([device.name, device.state.rawValue, device.productType ?? "", device.osDescription ?? "",
                   device.connection, device.udid].joined(separator: "\t"))
        }
    case "pair":
        try await hub.pair(try await udid(hub))
    case "reveal-developer-mode":
        try await hub.revealDeveloperMode(try await udid(hub))
    case "mount":
        try await hub.mountDeveloperImage(try await udid(hub))
    case "remote-address":
        guard arguments.count <= 2 else { print(usage); exit(2) }
        // A paired device that is away already is not listed, so a full UDID is taken as given.
        let target: String
        do {
            target = try await udid(hub)
        } catch DeviceHubError.deviceNotFound(_) where deviceQuery.map({ $0.count >= 24 }) == true {
            target = deviceQuery!
        }
        if arguments.count == 2 {
            try await hub.setRemoteAddress(target, address: arguments[1] == "--clear" ? nil : arguments[1])
        } else {
            let device = try await hub.devices().first { $0.udid == target }
            print(device?.remoteAddress ?? "")
        }
    case "tap":
        try await hub.session(for: deviceQuery).tap(x: number(1), y: number(2))
    case "swipe":
        let ms = arguments.count > 5 ? Int(number(5)) : 300
        try await hub.session(for: deviceQuery).swipe(
            fromX: number(1), fromY: number(2), toX: number(3), toY: number(4), duration: .milliseconds(ms))
    case "longpress":
        let ms = arguments.count > 3 ? Int(number(3)) : 800
        try await hub.session(for: deviceQuery).longPress(x: number(1), y: number(2), duration: .milliseconds(ms))
    case "press":
        let names = argument(1).split(separator: "+", omittingEmptySubsequences: false)
        let buttons = names.compactMap { HardwareButton(rawValue: String($0)) }
        guard buttons.count == names.count else {
            print(usage)
            exit(2)
        }
        let hold: Duration? = arguments.count > 2 ? .milliseconds(Int(number(2))) : nil
        try await hub.session(for: deviceQuery).press(buttons, duration: hold)
    case "screenshot":
        let path = argument(1)
        let session = try await hub.session(for: deviceQuery)
        let start = Date()
        let image = try await session.screenshot()
        let elapsed = Date().timeIntervalSince(start)
        guard let png = ImageEncoding.png(image) else { throw DeviceHubError.serviceFailed("PNG encoding failed") }
        try png.write(to: URL(fileURLWithPath: path))
        print("saved \(image.width)x\(image.height) in \(String(format: "%.0f", elapsed * 1000)) ms")
    case "read-clipboard":
        guard arguments.count <= 2 else { print(usage); exit(2) }
        let folder = arguments.count == 2 ? URL(fileURLWithPath: arguments[1], isDirectory: true) : nil
        let clipboard = try await hub.session(for: deviceQuery).clipboard()
        // Only the text goes to stdout, so it can be piped.
        func note(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }
        if clipboard.items.isEmpty { note("The clipboard has no text") }
        for (index, item) in clipboard.items.enumerated() {
            if !item.text.isEmpty { print(item.text) }
            if let image = item.image {
                if let folder, let data = image.data {
                    let name = "clipboard-\(index + 1).\(UTType(image.type)?.preferredFilenameExtension ?? "image")"
                    let file = folder.appendingPathComponent(name)
                    try data.write(to: file, options: .withoutOverwriting)
                    note("Item \(index + 1): saved \(file.path)")
                } else {
                    note("Item \(index + 1): image, \(image.type)\(image.bytes.map { ", \($0) bytes" } ?? "")\(image.data == nil ? ", too large to read" : "")")
                }
            } else if item.text.isEmpty {
                note("Item \(index + 1): no text or image. It holds \(item.types.joined(separator: ", "))")
            }
        }
    case "write-clipboard":
        let files = arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        let items: [DeviceClipboard.Item]
        if files.isEmpty {
            guard let text = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) else {
                throw DeviceHubError.serviceFailed("Standard input is not UTF-8 text")
            }
            items = [.init(text: text)]
        } else {
            items = try files.map { file in
                guard let image = DeviceClipboard.Image(file: try Data(contentsOf: file)) else {
                    throw DeviceHubError.serviceFailed("\(file.path) is not a readable image file")
                }
                return .init(text: "", image: image)
            }
        }
        let session = try await hub.session(for: deviceQuery)
        for (index, item) in try await session.setClipboard(DeviceClipboard(items: items)).items.enumerated() {
            let size = item.image?.pixelSize.map { "\($0.width)x\($0.height), " } ?? ""
            print(item.image.map { "Item \(index + 1): image, \($0.type), \(size)\($0.bytes ?? 0) bytes\($0 == items[index].image ? "" : ", compressed")" }
                ?? "Copied \(item.text.count) characters")
        }
    case "bench":
        let session = try await hub.session(for: deviceQuery)
        let start = Date()
        var frames = 0
        while Date().timeIntervalSince(start) < 5 {
            _ = try await session.screenshot()
            frames += 1
        }
        print("screenshots: \(String(format: "%.1f", Double(frames) / Date().timeIntervalSince(start))) fps")
    case "install":
        guard arguments.count == 2 else { print(usage); exit(2) }
        let target = try await hub.device(for: deviceQuery, requireUnique: true)
        let input = arguments[1]
        let file = input.contains("://") && !input.hasPrefix("/")
            ? try AppPackageDownload.url(input) : URL(fileURLWithPath: input)
        try await hub.installApp(from: file, on: target)
        print("Installed \(file.lastPathComponent) on \(target.name)")
    case "launch":
        try await hub.session(for: deviceQuery).launchApp(bundleID: argument(1))
    default:
        print(usage)
        exit(2)
    }
}

do {
    try await run()
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
