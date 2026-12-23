import AppKit
import PhoneUseMCP
import PhoneUseUI
import SwiftUI

/// Finds the MCP clients installed on this Mac and whether each already points at this
/// `phone-use-mcp`.
@MainActor
final class MCPClientInstaller: ObservableObject {
    typealias Client = MCPClientSetup.Client

    enum Status: Equatable {
        case checking
        case notAdded
        case added
        /// Configured under the same name, but for another copy of PhoneUse (or an old path).
        case addedElsewhere
        case working
    }

    struct State: Equatable {
        var status: Status = .checking
        var message: String?
        var failed = false
    }

    let setup: MCPClientSetup?
    /// Installed clients; nil until the first detection finishes.
    @Published private(set) var clients: [Client]?
    @Published private(set) var states: [Client: State] = [:]
    private(set) var applications: [Client: URL] = [:]
    private let home: URL
    private let applicationURL: (Client) -> URL?
    private let searchPath: () async -> [String]
    private let open: (URL) -> Bool
    private var path: [String] = []

    init(setup: MCPClientSetup? = MCPClientSetup.serverURL().map { MCPClientSetup(serverPath: $0.path) },
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         searchPath: @escaping () async -> [String] = { await CommandLineTools.searchPath() },
         applicationURL: @escaping (Client) -> URL? = { $0.applicationURL },
         open: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.setup = setup
        self.home = home
        self.searchPath = searchPath
        self.applicationURL = applicationURL
        self.open = open
    }

    func state(_ client: Client) -> State {
        states[client] ?? State()
    }

    func configurationURL(_ client: Client) -> URL? {
        client.configurationPath.map { home.appendingPathComponent($0) }
    }

    func refresh() async {
        guard setup != nil else { return }
        path = await searchPath()
        detect()
        await check(clients ?? [])
    }

    /// Catches up with what happened in other apps, such as confirming the installation in
    /// Cursor. Known command-line clients are left alone: asking them takes seconds.
    func refreshAfterActivation() async {
        guard setup != nil, let known = clients else { return }
        detect()
        await check((clients ?? []).filter { $0.integration != .commandLine || !known.contains($0) })
    }

    /// Adds the server, replacing an entry of the same name so an old path gets updated.
    func add(_ client: Client) async {
        guard let setup, state(client).status != .working else { return }
        switch client.integration {
        case .commandLine:
            guard let tool = tool(client) else {
                return report(L("Cannot find the \(client.executableName ?? client.title) command."), for: client, failed: true)
            }
            states[client] = State(status: .working)
            _ = await CommandLineTools.run(tool, setup.removeArguments(client), path: path)
            let result = await CommandLineTools.run(tool, setup.addArguments(client), path: path)
            await check([client])
            if result.succeeded {
                report(L("Start a new session to use the phone-use tools."), for: client)
            } else {
                let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                report(L("Could not add: \(detail.isEmpty ? L("exit code \(String(result.status))") : detail)"), for: client, failed: true)
            }
        case .configurationFile(let path):
            do {
                try setup.install(client, in: home.appendingPathComponent(path))
                await check([client])
                report(client == .antigravity
                       ? L("Start a new session to use it. If the phone-use tools do not appear, restart Antigravity.")
                       : L("Confirm in \(client.title) that phone-use is enabled."), for: client)
            } catch {
                report(L("Could not write: \(error.localizedDescription) Use the JSON below to set it up yourself."), for: client, failed: true)
            }
        case .installLink(let path):
            if let link = setup.cursorInstallURL, open(link) {
                report(L("Confirm the installation in \(client.title)."), for: client)
            } else {
                report(L("Cannot open \(client.title). Merge the JSON below into ~/\(path)."), for: client, failed: true)
            }
        }
    }

    private func report(_ message: String, for client: Client, failed: Bool = false) {
        states[client] = State(status: state(client).status, message: message, failed: failed)
    }

    private func detect() {
        var found: [Client: URL] = [:]
        for client in Client.allCases { found[client] = applicationURL(client) }
        applications = found
        clients = Client.allCases.filter { found[$0] != nil || tool($0) != nil }
    }

    private func check(_ clients: [Client]) async {
        await withTaskGroup(of: Void.self) { group in
            for client in clients {
                group.addTask { await self.check(client) }
            }
        }
    }

    private func check(_ client: Client) async {
        guard let setup else { return }
        let registration: MCPClientSetup.Registration
        if let url = configurationURL(client) {
            registration = setup.registration(in: url)
        } else if let tool = tool(client) {
            registration = setup.registration(from: await CommandLineTools.run(tool, setup.getArguments(client), path: path))
        } else {
            registration = .missing
        }
        let status: Status = switch registration {
        case .missing: .notAdded
        case .thisServer: .added
        case .elsewhere: .addedElsewhere
        }
        // A message such as "confirm in Cursor" stays until something changes.
        if state(client).status != status { states[client] = State(status: status) }
    }

    private func tool(_ client: Client) -> URL? {
        client.executableName.flatMap { CommandLineTools.locate($0, in: path) }
    }
}

/// Settings › AI 助手: how to connect MCP clients, one row per client installed on this Mac.
struct MCPSettingsView: View {
    @StateObject private var installer: MCPClientInstaller

    init() {
        _installer = StateObject(wrappedValue: MCPClientInstaller())
    }

    init(installer: MCPClientInstaller) {
        _installer = StateObject(wrappedValue: installer)
    }

    var body: some View {
        Form {
            if let setup = installer.setup {
                Section {
                    if let clients = installer.clients {
                        if clients.isEmpty {
                            Text(L("No AI assistant that can be added with one click was found. Use the configuration below to add yours."))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(clients) { client in
                            ClientRow(client: client, state: installer.state(client),
                                      application: installer.applications[client],
                                      configuration: installer.configurationURL(client),
                                      command: setup.shellCommand(client)) {
                                Task { await installer.add(client) }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(L("Looking for installed AI assistants…")).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(L("AI Assistants on This Mac"))
                } footer: {
                    SectionFooter(L("Once added, an assistant can view and control connected devices over MCP. PhoneUse starts in the background when the assistant first calls a tool. Pair and prepare new devices in the main window first."))
                }

                Section {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("MCP server"))
                            Text(setup.serverPath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        CopyButton(L("Copy path"), value: setup.serverPath)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("JSON configuration"))
                            Spacer()
                            CopyButton(L("Copy JSON configuration"), value: setup.jsonConfiguration)
                        }
                        Text(setup.jsonConfiguration)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text(L("Manual Setup"))
                } footer: {
                    SectionFooter(L("For other MCP clients, merge the JSON into their MCP configuration, or use the server path as the launch command."))
                }
            } else {
                Label(L("Cannot find phone-use-mcp. Reinstall PhoneUse."), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .frame(minHeight: 420, idealHeight: 640)
        .task { await installer.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await installer.refreshAfterActivation() }
        }
    }
}

private struct SectionFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ClientRow: View {
    let client: MCPClientSetup.Client
    let state: MCPClientInstaller.State
    let application: URL?
    let configuration: URL?
    let command: String?
    let add: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            icon.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(client.title).fontWeight(.medium)
                detail
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            status
            Menu {
                if state.status == .added {
                    Button(L("Add Again"), action: add)
                }
                if let command {
                    Button(L("Copy Terminal Command")) { NSPasteboard.general.copy(command) }
                }
                if let configuration {
                    Button(L("Show Configuration File in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([configuration.resolvingSymlinksInPath()])
                    }
                    .disabled(!FileManager.default.fileExists(atPath: configuration.path))
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(L("More actions for \(client.title)"))
        }
    }

    @ViewBuilder private var icon: some View {
        let size: CGFloat = 32
        if let application {
            Image(nsImage: NSWorkspace.shared.icon(forFile: application.path))
                .resizable()
                .frame(width: size, height: size)
        } else {
            AgentIcon(brand: MCPClient(name: client.title).brand, size: size)
        }
    }

    @ViewBuilder private var detail: some View {
        if let message = state.message {
            Text(message)
                .foregroundStyle(state.failed ? .orange : .secondary)
                .textSelection(.enabled)
        } else if state.status == .addedElsewhere {
            Text(L("Added, but points to PhoneUse in another location")).foregroundStyle(.orange)
        } else {
            Text(client.configurationPath.map { "~/\($0)" } ?? L("Command line tool")).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        switch state.status {
        case .checking, .working:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(state.status == .working ? L("Adding") : L("Checking"))
        case .notAdded:
            Button(L("Add"), action: add)
                .accessibilityLabel(L("Add to \(client.title)"))
        case .addedElsewhere:
            Button(L("Update"), action: add)
                .accessibilityLabel(L("Update the configuration of \(client.title)"))
        case .added:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(L("Added")).foregroundStyle(.secondary)
            }
            .font(.callout)
        }
    }
}

/// Copies `value`, confirming with a checkmark.
private struct CopyButton: View {
    let title: String
    let value: String
    @State private var copied = false

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        Button {
            NSPasteboard.general.copy(value)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 16, height: 16)
        }
        .buttonStyle(.borderless)
        .help(title)
        .accessibilityLabel(copied ? L("Copied") : title)
    }
}

private extension NSPasteboard {
    func copy(_ string: String) {
        clearContents()
        setString(string, forType: .string)
    }
}

/// App menu entry for the MCP settings, next to the standard Settings item.
struct MCPSetupCommands: Commands {
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button(L("Connect AI Assistants…")) { openSettings() }
        }
    }
}
