import PhoneUseRemote
import SwiftUI

/// Settings for the PhoneUse iPhone app: turning remote access on, pairing with a code and
/// managing paired iPhones.
struct RemoteAccessSettingsView: View {
    @ObservedObject var host: RemoteAccessHost

    var body: some View {
        Form {
            Section {
                Toggle("允许已配对的 iPhone 和 iPad 查看和控制这台 Mac 上的设备", isOn: Binding(
                    get: { host.isEnabled }, set: { host.setEnabled($0) }))
            } footer: {
                Text("iPhone 和 iPad 上的 PhoneUse 通过 USB 数据线、局域网或 Tailscale 等 VPN 连接这台 Mac，可以查看画面、触控、按键、输入文字、旋转和截图。开启期间，关闭窗口后 PhoneUse 会继续在后台运行；用 ⌘Q 退出后 iPhone 和 iPad 无法连接。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            PortSection(host: host)
            if let server = host.server {
                RemoteServerSections(server: server, host: host)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .frame(minHeight: 420)
    }
}

private struct RemoteServerSections: View {
    @ObservedObject var server: RemoteServer
    @ObservedObject var host: RemoteAccessHost
    @State private var pairingError: String?
    @State private var pairedName: String?

    var body: some View {
        Section("状态") {
            if let error = host.startError {
                Label("无法开始监听：\(error)", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if let port = server.port {
                LabeledContent("监听端口") { Text(String(port)).monospacedDigit().textSelection(.enabled) }
                let addresses = RemoteServer.localAddresses()
                if !addresses.isEmpty {
                    LabeledContent("连接地址") {
                        Text(addresses.map { RemoteAddress.format(host: $0, port: port) }.joined(separator: "\n"))
                            .font(.callout.monospaced())
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
                if server.localNetworkDenied {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("macOS 未允许 PhoneUse 访问本地网络，同一局域网的 iPhone 和 iPad 找不到这台 Mac。USB 和 VPN 连接不受影响。",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("打开本地网络设置") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Button("重试") { Task { await server.retryLocalNetwork() } }
                        }
                    }
                }
                LabeledContent("USB") {
                    Text(server.usbDevices.isEmpty ? "用数据线连接 iPhone 或 iPad 并打开 PhoneUse"
                         : "\(server.usbDevices.count) 台 iPhone 或 iPad 可通过数据线连接")
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在启动…").foregroundStyle(.secondary)
                }
            }
        }

        Section {
            if let pairing = server.pairing {
                PairingCodeView(pairing: pairing) { server.closePairingWindow() }
            } else {
                HStack {
                    if let pairedName {
                        Label("已与 \(pairedName) 配对", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button("配对新的 iPhone 或 iPad…") {
                        pairedName = nil
                        pairingError = nil
                        Task {
                            do { _ = try await host.openPairing() }
                            catch { pairingError = String(describing: error) }
                        }
                    }
                    .disabled(server.port == nil)
                }
            }
            if let pairingError {
                Text(pairingError).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("配对")
        } footer: {
            Text("在 iPhone 或 iPad 上打开 PhoneUse，选择这台 Mac 并输入 4 位配对码。用数据线连接这台 Mac 时无需同一网络。找不到这台 Mac 时（例如不在同一网段），用数据线连接，或点“输入 IP 地址配对…”，填写上面任一连接地址。配对码 3 分钟内有效，只能使用一次，连续输错 10 次后作废。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: server.lastPaired) { _, paired in
            if let paired { pairedName = paired.name.isEmpty ? "新的 iPhone 或 iPad" : paired.name }
        }

        Section("已配对的 iPhone 和 iPad") {
            if server.clients.isEmpty {
                Text("还没有配对的 iPhone 或 iPad。").foregroundStyle(.secondary)
            } else {
                ForEach(server.clients) { client in
                    ClientRow(client: client, connected: server.connectedClients[client.id] != nil,
                              overUSB: server.usbConnectedClients[client.id] != nil,
                              showing: host.activity.first { $0.clientID == client.id }
                                  .flatMap { $0.deviceIDs.isEmpty ? nil : RemoteConnection.summary(of: $0.deviceIDs) }) {
                        server.removeClient(client.id)
                    }
                }
            }
        }
    }
}

private struct PortSection: View {
    @ObservedObject var host: RemoteAccessHost
    @State private var text = ""
    @State private var error: String?
    @State private var applying = false

    private var savedText: String { host.fixedPort.map(String.init) ?? "" }
    private var entered: String { text.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        Section {
            LabeledContent("端口") {
                HStack(spacing: 8) {
                    TextField("端口", text: $text, prompt: Text("自动"))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 90)
                        .onSubmit(apply)
                    if applying {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("应用", action: apply).disabled(entered == savedText)
                    }
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } footer: {
            Text("留空时自动选择端口，之后一直沿用。需要在防火墙或路由器上放行时，可以填写 \(RemoteServer.portRange.lowerBound)–\(RemoteServer.portRange.upperBound) 之间的固定端口。修改后，同一局域网的 iPhone 和 iPad 会自动找到新端口；只通过 Tailscale 等 VPN 连接的需要先在局域网连接一次，或重新配对。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { text = savedText }
        .onChange(of: host.fixedPort) { _, _ in text = savedText }
    }

    private func apply() {
        guard !applying, entered != savedText else { return }
        let port: UInt16?
        if entered.isEmpty {
            port = nil
        } else if let value = UInt16(entered), RemoteServer.portRange.contains(value) {
            port = value
        } else {
            error = "请输入 \(RemoteServer.portRange.lowerBound)–\(RemoteServer.portRange.upperBound) 之间的数字，留空表示自动"
            return
        }
        error = nil
        applying = true
        Task {
            defer { applying = false }
            do {
                try await host.setFixedPort(port)
                text = savedText
            } catch {
                self.error = String(describing: error)
            }
        }
    }
}

private struct PairingCodeView: View {
    let pairing: RemoteServer.PairingWindow
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(pairing.code)
                .font(.system(size: 44, weight: .semibold, design: .rounded).monospacedDigit())
                .tracking(12)
                .textSelection(.enabled)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, Int(pairing.expires.timeIntervalSince(context.date).rounded(.up)))
                Text("\(remaining / 60):\(String(format: "%02d", remaining % 60)) 后失效")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if pairing.failures > 0 {
                Text("已输错 \(pairing.failures) 次").font(.caption).foregroundStyle(.orange)
            }
            Button("取消配对", action: cancel)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }
}

private struct ClientRow: View {
    let client: RemoteClientRecord
    let connected: Bool
    let overUSB: Bool
    let showing: String?
    let remove: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(connected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(client.name.isEmpty ? "iPhone" : client.name)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("移除", role: .destructive) { confirming = true }
        }
        .confirmationDialog("移除“\(client.name)”？", isPresented: $confirming) {
            Button("移除", role: .destructive, action: remove)
        } message: {
            Text("它会立即断开，需要重新配对才能再连接。")
        }
    }

    private var detail: String {
        var parts = ["配对于 \(client.pairedAt.formatted(date: .abbreviated, time: .shortened))"]
        if connected {
            parts.append(showing.map { "正在查看 \($0)" } ?? "已连接")
            if overUSB { parts.append("USB") }
        } else if let lastSeen = client.lastSeen {
            parts.append("上次连接 \(lastSeen.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }
}
