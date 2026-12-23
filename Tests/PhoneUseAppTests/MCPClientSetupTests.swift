import Foundation
import XCTest
@testable import PhoneUseApp

@MainActor
final class MCPClientSetupTests: XCTestCase {
    private let serverPath = "/Applications/phone use.app/Contents/Helpers/phone-use-mcp"
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testCommandsMatchEachClientsCLI() {
        let setup = MCPClientSetup(serverPath: serverPath)
        XCTAssertEqual(setup.addArguments(.claudeCode), ["mcp", "add", "-s", "user", "phone-use", "--", serverPath])
        XCTAssertEqual(setup.removeArguments(.claudeCode), ["mcp", "remove", "-s", "user", "phone-use"])
        XCTAssertEqual(setup.addArguments(.codex), ["mcp", "add", "phone-use", "--", serverPath])
        XCTAssertEqual(setup.removeArguments(.codex), ["mcp", "remove", "phone-use"])
        XCTAssertEqual(setup.getArguments(.codex), ["mcp", "get", "phone-use"])
        XCTAssertEqual(setup.addArguments(.codeBuddyCode), ["mcp", "add", "--scope", "user", "phone-use", "--", serverPath])
        XCTAssertEqual(setup.removeArguments(.codeBuddyCode), ["mcp", "remove", "phone-use", "--scope", "user"])
        XCTAssertEqual(setup.shellCommand(.codex),
                       "codex mcp add phone-use -- '/Applications/phone use.app/Contents/Helpers/phone-use-mcp'")
        for client in MCPClientSetup.Client.allCases where client.integration != .commandLine {
            XCTAssertNil(setup.shellCommand(client), client.title)
        }
    }

    func testShellQuotingKeepsPlainPathsReadable() {
        XCTAssertEqual(MCPClientSetup.shellQuoted("/Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp"),
                       "/Applications/PhoneUse.app/Contents/Helpers/phone-use-mcp")
        XCTAssertEqual(MCPClientSetup.shellQuoted("it's here"), #"'it'\''s here'"#)
        XCTAssertEqual(MCPClientSetup.shellQuoted(""), "''")
    }

    func testJSONConfigurationIsAnMCPServersEntry() throws {
        let json = MCPClientSetup(serverPath: serverPath).jsonConfiguration
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let server = (object?["mcpServers"] as? [String: Any])?["phone-use"] as? [String: Any]
        XCTAssertEqual(server?["command"] as? String, serverPath)
        XCTAssertFalse(json.contains(#"\/"#), "paths stay readable")
    }

    func testCursorInstallLinkCarriesTheServerCommand() throws {
        let path = "/Applications/测试 ~~~??? & #1.app/Contents/Helpers/phone-use-mcp"
        let url = try XCTUnwrap(MCPClientSetup(serverPath: path).cursorInstallURL)
        let link = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(link.scheme, "cursor")
        XCTAssertEqual(link.host, "anysphere.cursor-deeplink")
        XCTAssertEqual(link.path, "/mcp/install")
        XCTAssertEqual(link.queryItems?.first { $0.name == "name" }?.value, "phone-use")
        XCTAssertFalse(url.absoluteString.contains("+"), "Form-style query decoders treat a literal plus as a space")
        let config = try XCTUnwrap(link.queryItems?.first { $0.name == "config" }?.value)
        let data = try XCTUnwrap(Data(base64Encoded: config))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data), ["command": path])
    }

    func testServerIsFoundInTheBundleOrNextToASwiftPMBuild() throws {
        let app = directory.appendingPathComponent("PhoneUse.app")
        let helper = app.appendingPathComponent("Contents/Helpers/phone-use-mcp")
        try makeExecutable(helper, "#!/bin/sh\n")
        XCTAssertEqual(MCPClientSetup.serverURL(bundleURL: app, executableURL: app.appendingPathComponent("Contents/MacOS/PhoneUse")), helper)

        let build = directory.appendingPathComponent("debug")
        XCTAssertNil(MCPClientSetup.serverURL(bundleURL: build, executableURL: build.appendingPathComponent("PhoneUse.app")))
        let sibling = build.appendingPathComponent("phone-use-mcp")
        try makeExecutable(sibling, "#!/bin/sh\n")
        XCTAssertEqual(MCPClientSetup.serverURL(bundleURL: build, executableURL: build.appendingPathComponent("PhoneUse.app")), sibling)
    }

    func testLoginShellPathIgnoresWhatShellStartupPrints() {
        let output = "Welcome back!\n__PHONE_USE_PATH__/opt/homebrew/bin:/Users/me/.local/bin::/usr/bin__PHONE_USE_PATH__"
        XCTAssertEqual(CommandLineTools.parseLoginShellPath(output), ["/opt/homebrew/bin", "/Users/me/.local/bin", "/usr/bin"])
        XCTAssertNil(CommandLineTools.parseLoginShellPath("no markers"))
    }

    func testSearchPathComesFromTheLoginShellFirst() async throws {
        // Stands in for the user's shell: runs the script with a PATH only a login shell would set.
        let shell = directory.appendingPathComponent("fake-shell")
        try makeExecutable(shell, """
        #!/bin/sh
        echo "motd noise"
        PATH="/login/one:/login/two:/usr/bin:/bin" exec /bin/sh -c "$2"
        """)
        let previous = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", shell.path, 1)
        defer { if let previous { setenv("SHELL", previous, 1) } else { unsetenv("SHELL") } }

        let path = await CommandLineTools.searchPath()
        XCTAssertEqual(Array(path.prefix(2)), ["/login/one", "/login/two"])
        XCTAssertTrue(path.contains("/opt/homebrew/bin"), "common install locations are still searched")
    }

    func testMissingCLIIsReportedWithoutRunningAnything() async {
        let installer = makeInstaller()
        await installer.refresh()
        XCTAssertEqual(installer.clients, [])
        XCTAssertTrue(installer.states.isEmpty)
    }

    func testOnlyInstalledClientsAppearAndRemovalIsDetected() async throws {
        let tool = directory.appendingPathComponent("codebuddy")
        try makeExecutable(tool, "#!/bin/sh\nexit 1\n")
        // An executable directory is not a CLI.
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("codex"), withIntermediateDirectories: false)
        var apps: Set<MCPClientSetup.Client> = [.workBuddy, .codeBuddyIDE]
        let installer = makeInstaller(installed: { apps.contains($0) })
        XCTAssertNil(installer.clients, "nothing is known before the first detection")
        await installer.refresh()
        XCTAssertEqual(installer.clients, [.codeBuddyCode, .codeBuddyIDE, .workBuddy])

        try FileManager.default.removeItem(at: tool)
        apps = [.cursor]
        await installer.refresh()
        XCTAssertEqual(installer.clients, [.cursor])
    }

    func testAntigravityIsFoundByItsAppOrItsCLI() async throws {
        let app = makeInstaller(installed: { $0 == .antigravity })
        await app.refresh()
        XCTAssertEqual(app.clients, [.antigravity])
        XCTAssertNotNil(app.applications[.antigravity])

        try makeExecutable(directory.appendingPathComponent("agy"), "#!/bin/sh\nexit 1\n")
        let cli = makeInstaller()
        await cli.refresh()
        XCTAssertEqual(cli.clients, [.antigravity])
        XCTAssertNil(cli.applications[.antigravity])
        XCTAssertEqual(cli.state(.antigravity).status, .notAdded, "status comes from the file, not from running agy")
    }

    func testConfigurationFilesKeepEverythingButThePhoneUseEntry() throws {
        XCTAssertEqual(MCPClientSetup.Client.codeBuddyIDE.configurationPath, ".codebuddy/mcp.json")
        XCTAssertEqual(MCPClientSetup.Client.workBuddy.configurationPath, ".workbuddy/mcp.json")
        XCTAssertEqual(MCPClientSetup.Client.antigravity.configurationPath, ".gemini/config/mcp_config.json")
        let setup = MCPClientSetup(serverPath: serverPath)
        for client in [MCPClientSetup.Client.codeBuddyIDE, .workBuddy, .antigravity] {
            let url = directory.appendingPathComponent(try XCTUnwrap(client.configurationPath))
            XCTAssertEqual(setup.registration(in: url), .missing)
            try setup.install(client, in: url)
            XCTAssertEqual(setup.registration(in: url), .thisServer)
            let original = try Data(contentsOf: url)
            try setup.install(client, in: url)
            XCTAssertEqual(try Data(contentsOf: url), original)
            try #"{"flag":true,"mcpServers":{"other":{"url":"https://example.com"},"phone-use":{"command":"old","disabled":true}}}"#
                .write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(setup.registration(in: url), .elsewhere)
            try setup.install(client, in: url)
            let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let servers = try XCTUnwrap(config["mcpServers"] as? [String: [String: Any]])
            XCTAssertEqual(config["flag"] as? Bool, true)
            XCTAssertEqual(servers["other"]?["url"] as? String, "https://example.com")
            XCTAssertEqual(servers["phone-use"]?["command"] as? String, serverPath)
            XCTAssertEqual(servers["phone-use"]?["disabled"] as? Bool, true)
            // `type` is not among the keys Antigravity documents.
            XCTAssertEqual(servers["phone-use"]?["type"] as? String, client == .antigravity ? nil : "stdio")
        }
    }

    func testAntigravityConfigurationStartsAsAnEmptyFileBehindALink() throws {
        let setup = MCPClientSetup(serverPath: serverPath)
        let url = directory.appendingPathComponent("config/mcp_config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        let link = directory.appendingPathComponent("mcp_config.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        XCTAssertEqual(setup.registration(in: link), .missing)

        try setup.install(.antigravity, in: link)
        XCTAssertEqual(setup.registration(in: url), .thisServer)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), url.path, "the link stays a link")
    }

    func testRemoteEntryOfTheSameNameIsReplaced() throws {
        let setup = MCPClientSetup(serverPath: serverPath)
        let url = directory.appendingPathComponent("mcp_config.json")
        for key in ["url", "serverUrl"] {
            try #"{"mcpServers":{"phone-use":{"\#(key)":"https://example.com/mcp","headers":{"A":"b"}}}}"#
                .write(to: url, atomically: true, encoding: .utf8)
            XCTAssertEqual(setup.registration(in: url), .elsewhere)
            try setup.install(.antigravity, in: url)
            let config = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            let entry = try XCTUnwrap((config["mcpServers"] as? [String: [String: Any]])?["phone-use"])
            XCTAssertEqual(Set(entry.keys), ["command", "args"], "a server has one transport")
        }
    }

    func testUnreadableConfigurationsStayIntact() async throws {
        let url = directory.appendingPathComponent(".workbuddy/mcp.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let installer = makeInstaller(installed: { $0 == .workBuddy })
        for content in ["invalid", "[]", #"{"mcpServers":[]}"#, "{\n  // servers\n  \"mcpServers\": {}\n}"] {
            try content.write(to: url, atomically: true, encoding: .utf8)
            await installer.refresh()
            await installer.add(.workBuddy)
            XCTAssertEqual(installer.state(.workBuddy).status, .notAdded)
            XCTAssertTrue(installer.state(.workBuddy).failed)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), content)
        }
    }

    func testStatusIsReadFromConfigurationsWithComments() throws {
        let url = directory.appendingPathComponent("mcp.json")
        try """
        {
          // Added by hand
          "mcpServers": { "phone-use": { "command": "\(serverPath)" }, },
        }
        """.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(MCPClientSetup(serverPath: serverPath).registration(in: url), .thisServer)
    }

    func testCursorIsAddedOnceConfirmedInCursor() async throws {
        var opened: [URL] = []
        let installer = makeInstaller(installed: { $0 == .cursor }, open: { opened.append($0); return true })
        await installer.refresh()
        XCTAssertEqual(installer.state(.cursor).status, .notAdded)

        await installer.add(.cursor)
        XCTAssertEqual(opened.map(\.scheme), ["cursor"])
        let pending = installer.state(.cursor)
        XCTAssertEqual(pending.status, .notAdded)
        XCTAssertNotNil(pending.message)
        await installer.refreshAfterActivation()
        XCTAssertEqual(installer.state(.cursor), pending, "the hint stays until Cursor writes its configuration")

        // What Cursor does after the user confirms.
        let url = try XCTUnwrap(installer.configurationURL(.cursor))
        try MCPClientSetup(serverPath: serverPath).install(.cursor, in: url)
        await installer.refreshAfterActivation()
        XCTAssertEqual(installer.state(.cursor), .init(status: .added))
    }

    func testActivationOnlyAsksNewCommandLineTools() async throws {
        let log = directory.appendingPathComponent("calls.log")
        let script = "#!/bin/sh\necho \"$(basename \"$0\") $2\" >> '\(log.path)'\nexit 1\n"
        try makeExecutable(directory.appendingPathComponent("codex"), script)
        let installer = makeInstaller()
        await installer.refresh()
        try makeExecutable(directory.appendingPathComponent("claude"), script)
        await installer.refreshAfterActivation()
        XCTAssertEqual(installer.clients, [.claudeCode, .codex])
        XCTAssertEqual(installer.state(.claudeCode).status, .notAdded)
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "codex get\nclaude get\n")
    }

    func testAddReplacesAnOldEntryAndReportsItAdded() async throws {
        let log = directory.appendingPathComponent("calls.log")
        let config = directory.appendingPathComponent("configured")
        // A stand-in for `codex`: remembers the configured command like the real CLI does.
        try makeExecutable(directory.appendingPathComponent("codex"), """
        #!/bin/sh
        echo "$@" >> '\(log.path)'
        case "$2" in
          get) [ -f '\(config.path)' ] || { echo "Error: No MCP server named 'phone-use' found."; exit 1; }
               echo "phone-use"; echo "  command: $(cat '\(config.path)')" ;;
          remove) rm -f '\(config.path)'; echo "Removed" ;;
          add) printf '%s' "$5" > '\(config.path)'; echo "Added" ;;
        esac
        """)
        try "/Applications/DeviceHub.app/Contents/Helpers/devicehub-mcp".write(to: config, atomically: true, encoding: .utf8)
        let installer = makeInstaller()

        await installer.refresh()
        XCTAssertEqual(installer.state(.codex).status, .addedElsewhere)

        await installer.add(.codex)
        XCTAssertEqual(installer.state(.codex).status, .added)
        XCTAssertFalse(installer.state(.codex).failed)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), serverPath)
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(calls.suffix(3), ["mcp remove phone-use", "mcp add phone-use -- \(serverPath)", "mcp get phone-use"])
    }

    func testFailedAddShowsTheCLIOutput() async throws {
        try makeExecutable(directory.appendingPathComponent("claude"), """
        #!/bin/sh
        [ "$2" = add ] && { echo "Invalid scope: user" >&2; exit 2; }
        exit 1
        """)
        let installer = makeInstaller()
        await installer.refresh()
        XCTAssertEqual(installer.state(.claudeCode).status, .notAdded)

        await installer.add(.claudeCode)
        XCTAssertEqual(installer.state(.claudeCode).status, .notAdded)
        XCTAssertTrue(installer.state(.claudeCode).failed)
        XCTAssertEqual(installer.state(.claudeCode).message, "Could not add: Invalid scope: user")
    }

    /// Works in the temporary directory only: its home, its command-line tools, no real apps.
    private func makeInstaller(installed: @escaping (MCPClientSetup.Client) -> Bool = { _ in false },
                               open: @escaping (URL) -> Bool = { _ in false }) -> MCPClientInstaller {
        let directory = directory!
        return MCPClientInstaller(setup: MCPClientSetup(serverPath: serverPath), home: directory,
                                  searchPath: { [directory.path, "/usr/bin", "/bin"] },
                                  applicationURL: { installed($0) ? directory.appendingPathComponent("\($0.title).app") : nil },
                                  open: open)
    }

    private func makeExecutable(_ url: URL, _ contents: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
