import AppKit

/// How MCP clients are told about `phone-use-mcp`: the commands and configuration the MCP
/// settings page shows, and the one-click setup through a client's own `mcp add`, its
/// configuration file or its install link.
struct MCPClientSetup {
    static let serverName = "phone-use"

    enum Client: String, CaseIterable, Identifiable {
        case claudeCode
        case codex
        case cursor
        case antigravity
        case codeBuddyCode
        case codeBuddyIDE
        case workBuddy

        /// How the server gets into the client.
        enum Integration: Equatable {
            /// The client's command-line tool manages its MCP servers.
            case commandLine
            /// The server is merged into this file, relative to the home directory.
            case configurationFile(String)
            /// The client asks for confirmation, then writes this file itself.
            case installLink(configuration: String)
        }

        var id: String { rawValue }

        var title: String {
            switch self {
            case .claudeCode: "Claude Code"
            case .codex: "Codex"
            case .cursor: "Cursor"
            case .antigravity: "Antigravity"
            case .codeBuddyCode: "CodeBuddy Code"
            case .codeBuddyIDE: "CodeBuddy IDE"
            case .workBuddy: "WorkBuddy"
            }
        }

        var integration: Integration {
            switch self {
            case .claudeCode, .codex, .codeBuddyCode: .commandLine
            case .cursor: .installLink(configuration: ".cursor/mcp.json")
            // Shared by the Antigravity app, Antigravity IDE and the agy CLI.
            case .antigravity: .configurationFile(".gemini/config/mcp_config.json")
            case .codeBuddyIDE: .configurationFile(".codebuddy/mcp.json")
            case .workBuddy: .configurationFile(".workbuddy/mcp.json")
            }
        }

        /// The configuration file relative to the home directory; nil when only the client's
        /// command-line tool knows it.
        var configurationPath: String? {
            switch integration {
            case .commandLine: nil
            case .configurationFile(let path), .installLink(let path): path
            }
        }

        /// The client's command-line tool. For Antigravity it only tells that the client is installed.
        var executableName: String? {
            switch self {
            case .claudeCode: "claude"
            case .codex: "codex"
            case .codeBuddyCode: "codebuddy"
            case .antigravity: "agy"
            case .cursor, .codeBuddyIDE, .workBuddy: nil
            }
        }

        private var bundleIdentifiers: [String] {
            switch self {
            case .claudeCode, .codex, .codeBuddyCode: []
            case .cursor: ["com.todesktop.230313mzl4w4u92"]
            case .antigravity: ["com.google.antigravity", "com.google.antigravity-ide"]
            case .codeBuddyIDE: ["com.tencent.codebuddycn", "com.tencent.codebuddy"]
            case .workBuddy: ["com.tencent.workbuddy.mac"]
            }
        }

        /// The installed app, for clients that are apps.
        var applicationURL: URL? {
            bundleIdentifiers.lazy
                .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }

        /// Antigravity documents a fixed set of keys per server, without `type`.
        fileprivate var declaresTransportType: Bool { self != .antigravity }
    }

    /// What a client's configuration says about the `phone-use` server.
    enum Registration: Equatable {
        case missing
        case thisServer
        /// Configured under the same name, but for another copy of PhoneUse (or an old path).
        case elsewhere
    }

    /// Absolute path of `phone-use-mcp`.
    let serverPath: String

    /// User scope for Claude Code, so the server is available in every project.
    func addArguments(_ client: Client) -> [String] {
        switch client {
        case .claudeCode: ["mcp", "add", "-s", "user", Self.serverName, "--", serverPath]
        case .codeBuddyCode: ["mcp", "add", "--scope", "user", Self.serverName, "--", serverPath]
        default: ["mcp", "add", Self.serverName, "--", serverPath]
        }
    }

    func removeArguments(_ client: Client) -> [String] {
        switch client {
        case .claudeCode: ["mcp", "remove", "-s", "user", Self.serverName]
        case .codeBuddyCode: ["mcp", "remove", Self.serverName, "--scope", "user"]
        default: ["mcp", "remove", Self.serverName]
        }
    }

    func getArguments(_ client: Client) -> [String] {
        ["mcp", "get", Self.serverName]
    }

    /// The add command as typed in a terminal, for clients set up through their command-line tool.
    func shellCommand(_ client: Client) -> String? {
        guard client.integration == .commandLine, let tool = client.executableName else { return nil }
        return ([tool] + addArguments(client)).map(Self.shellQuoted).joined(separator: " ")
    }

    private var serverConfiguration: [String: String] { ["command": serverPath] }

    /// Reads `configurationURL` leniently: some clients accept comments and trailing commas.
    func registration(in configurationURL: URL) -> Registration {
        guard let data = try? Data(contentsOf: configurationURL),
              let config = try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any],
              let entry = (config["mcpServers"] as? [String: Any])?[Self.serverName] as? [String: Any]
        else { return .missing }
        return entry["command"] as? String == serverPath ? .thisServer : .elsewhere
    }

    /// Merges the server into the JSON file `client` reads, leaving everything else in it alone.
    /// A file that is not plain JSON is left untouched and reported as an error.
    func install(_ client: Client, in configurationURL: URL) throws {
        let url = configurationURL.resolvingSymlinksInPath()
        var config: [String: Any] = [:]
        do {
            let data = try Data(contentsOf: url)
            // Antigravity creates its configuration as an empty file.
            if !String(decoding: data, as: UTF8.self).allSatisfy(\.isWhitespace) {
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CocoaError(.propertyListReadCorrupt)
                }
                config = object
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var servers: [String: Any] = [:]
        if let existing = config["mcpServers"] {
            guard let entries = existing as? [String: Any] else { throw CocoaError(.propertyListReadCorrupt) }
            servers = entries
        }
        let existing = servers[Self.serverName] as? [String: Any]
        // Settings such as `disabled` stay, except when the entry was for a remote server.
        let isRemote = existing?["url"] != nil || existing?["serverUrl"] != nil
        var entry = isRemote ? [:] : existing ?? [:]
        if client.declaresTransportType { entry["type"] = "stdio" }
        entry["command"] = serverPath
        entry["args"] = [String]()
        if let existing, NSDictionary(dictionary: existing).isEqual(to: entry) { return }
        servers[Self.serverName] = entry
        config["mcpServers"] = servers
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    var cursorInstallURL: URL? {
        guard let data = try? JSONEncoder().encode(serverConfiguration),
              let config = data.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return nil }
        var link = URLComponents()
        link.scheme = "cursor"
        link.host = "anysphere.cursor-deeplink"
        link.path = "/mcp/install"
        link.percentEncodedQueryItems = [URLQueryItem(name: "name", value: Self.serverName),
                                         URLQueryItem(name: "config", value: config)]
        return link.url
    }

    /// The `mcpServers` entry JSON-configured clients (Claude Desktop, Cursor, …) take.
    var jsonConfiguration: String {
        let configuration = ["mcpServers": [Self.serverName: serverConfiguration]]
        let data = try? JSONSerialization.data(withJSONObject: configuration,
                                               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// What `mcp get` reported.
    func registration(from result: CommandLineTools.Result) -> Registration {
        guard result.succeeded else { return .missing }
        return result.output.contains(serverPath) ? .thisServer : .elsewhere
    }

    static func shellQuoted(_ argument: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@%+=:,./_-")
        if !argument.isEmpty, argument.unicodeScalars.allSatisfy(safe.contains) { return argument }
        return "'" + argument.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// `Contents/Helpers/phone-use-mcp` in the app bundle, or the `phone-use-mcp` next to the
    /// executable in a SwiftPM build.
    static func serverURL(bundleURL: URL = Bundle.main.bundleURL,
                          executableURL: URL? = Bundle.main.executableURL) -> URL? {
        let candidate = bundleURL.pathExtension == "app"
            ? bundleURL.appendingPathComponent("Contents/Helpers/phone-use-mcp")
            : executableURL?.deletingLastPathComponent().appendingPathComponent("phone-use-mcp")
        guard let candidate, FileManager.default.isExecutableFile(atPath: candidate.path) else { return nil }
        return candidate
    }
}

/// Finds and runs client command-line tools the way the user's terminal would.
///
/// Apps start with a minimal PATH, while `claude` and `codex` usually live in places only the
/// login shell adds (and npm installs also need `node` on PATH), so PATH comes from that shell.
enum CommandLineTools {
    struct Result {
        let status: Int32
        let output: String
        var succeeded: Bool { status == 0 }
    }

    private static let pathMarker = "__PHONE_USE_PATH__"

    /// Directories to search, the login shell's PATH first.
    static func searchPath() async -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let common = ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin",
                      "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/.volta/bin", "/usr/bin", "/bin"]
        var directories = (await loginShellPath()) ?? []
        for directory in common where !directories.contains(directory) { directories.append(directory) }
        return directories
    }

    static func locate(_ name: String, in directories: [String]) -> URL? {
        directories.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory)
                    && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: $0.path)
            }
    }

    /// Runs `executable` from the home directory with `PATH` set to `path`.
    static func run(_ executable: URL, _ arguments: [String], path: [String],
                    timeout: TimeInterval = 30) async -> Result {
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = path.joined(separator: ":")
        return await run(executable, arguments, environment: environment, timeout: timeout)
    }

    static func parseLoginShellPath(_ output: String) -> [String]? {
        let parts = output.components(separatedBy: pathMarker)
        guard parts.count >= 3 else { return nil }
        let directories = parts[parts.count - 2].split(separator: ":").map(String.init).filter { !$0.isEmpty }
        return directories.isEmpty ? nil : directories
    }

    private static func loginShellPath() async -> [String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // Interactive too, because many people extend PATH in .zshrc rather than .zprofile.
        // Braces matter: the marker's underscores would otherwise extend the variable name.
        let script = "printf '%s' \"\(pathMarker)${PATH}\(pathMarker)\""
        let result = await run(URL(fileURLWithPath: shell), ["-ilc", script],
                               environment: ProcessInfo.processInfo.environment, timeout: 5)
        return parseLoginShellPath(result.output)
    }

    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                            timeout: TimeInterval) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: runBlocking(executable, arguments, environment: environment, timeout: timeout))
            }
        }
    }

    private static func runBlocking(_ executable: URL, _ arguments: [String], environment: [String: String],
                                    timeout: TimeInterval) -> Result {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return Result(status: -1, output: "\(error)")
        }
        // This process's copy of the write end would otherwise keep the pipe from reaching EOF.
        try? pipe.fileHandleForWriting.close()

        let descriptor = pipe.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var exitedAt: Date?
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            if poll(&request, 1, 100) > 0 {
                let count = read(descriptor, &buffer, buffer.count)
                guard count > 0 else { break } // EOF
                output.append(buffer, count: count)
                continue
            }
            if process.isRunning {
                if Date() > deadline { process.terminate() }
            } else if let exitedAt {
                // A grandchild still holds the pipe open; stop waiting for it.
                if Date().timeIntervalSince(exitedAt) > 0.5 { break }
            } else {
                exitedAt = Date()
            }
        }
        // EOF can come before exit; a tool that closes its output and lingers still gets the timeout.
        if exited.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow)) == .timedOut {
            process.terminate()
            exited.wait()
        }
        try? pipe.fileHandleForReading.close()
        return Result(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
    }
}
