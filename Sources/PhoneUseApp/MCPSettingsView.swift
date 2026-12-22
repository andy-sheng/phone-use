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
                return report("找不到 \(client.executableName ?? client.title) 命令。", for: client, failed: true)
            }
            states[client] = State(status: .working)
            _ = await CommandLineTools.run(tool, setup.removeArguments(client), path: path)
            let result = await CommandLineTools.run(tool, setup.addArguments(client), path: path)
            await check([client])
            if result.succeeded {
                report("新开会话后即可使用 phone-use 工具。", for: client)
            } else {
                let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                report("添加失败：\(detail.isEmpty ? "退出码 \(result.status)" : detail)", for: client, failed: true)
            }
        case .configurationFile(let path):
            do {
                try setup.install(client, in: home.appendingPathComponent(path))
                await check([client])
                report(client == .antigravity
                       ? "新开会话后即可使用。如果看不到 phone-use 工具，请重启 Antigravity。"
                       : "请在 \(client.title) 中确认启用 phone-use。", for: client)
            } catch {
                report("写入失败：\(error.localizedDescription) 可使用下方 JSON 手动配置。", for: client, failed: true)
            }
        case .installLink(let path):
            if let link = setup.cursorInstallURL, open(link) {
                report("请在 \(client.title) 中确认安装。", for: client)
            } else {
                report("无法打开 \(client.title)。可将下方 JSON 合并到 ~/\(path)。", for: client, failed: true)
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
                            Text("没有检测到支持一键添加的 AI 助手，可使用下方配置手动添加。")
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
                            Text("正在检测已安装的 AI 助手…").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("本机的 AI 助手")
                } footer: {
                    SectionFooter("添加后，助手可以通过 MCP 查看和操作已连接的设备。助手第一次调用工具时，PhoneUse 会在后台自动启动；新设备需要先在主窗口完成配对等准备。")
                }

                Section {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("MCP 服务")
                            Text(setup.serverPath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        CopyButton("复制路径", value: setup.serverPath)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("JSON 配置")
                            Spacer()
                            CopyButton("复制 JSON 配置", value: setup.jsonConfiguration)
                        }
                        Text(setup.jsonConfiguration)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("手动配置")
                } footer: {
                    SectionFooter("其他支持 MCP 的客户端，可将 JSON 合并到它的 MCP 配置中，或把服务路径设为启动命令。")
                }
            } else {
                Label("找不到 phone-use-mcp，请重新安装 PhoneUse。", systemImage: "exclamationmark.triangle.fill")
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
                    Button("重新添加", action: add)
                }
                if let command {
                    Button("复制终端命令") { NSPasteboard.general.copy(command) }
                }
                if let configuration {
                    Button("在 Finder 中显示配置文件") {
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
            .accessibilityLabel("\(client.title) 的更多操作")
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
            Text("已添加，但指向其他位置的 PhoneUse").foregroundStyle(.orange)
        } else {
            Text(client.configurationPath.map { "~/\($0)" } ?? "命令行工具").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        switch state.status {
        case .checking, .working:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(state.status == .working ? "正在添加" : "正在检查")
        case .notAdded:
            Button("添加", action: add)
                .accessibilityLabel("添加到 \(client.title)")
        case .addedElsewhere:
            Button("更新", action: add)
                .accessibilityLabel("更新 \(client.title) 的配置")
        case .added:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("已添加").foregroundStyle(.secondary)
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
        .accessibilityLabel(copied ? "已复制" : title)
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
            Button("连接 AI 助手…") { openSettings() }
        }
    }
}
