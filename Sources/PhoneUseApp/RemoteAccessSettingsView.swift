import PhoneUseRemote
import SwiftUI

/// Settings for the PhoneUse iPhone app: turning remote access on, pairing with a code and
/// managing paired iPhones.
struct RemoteAccessSettingsView: View {
    @ObservedObject var host: RemoteAccessHost

    var body: some View {
        Form {
            Section {
                Toggle(L("Allow paired iPhones and iPads to view and control devices on this Mac"), isOn: Binding(
                    get: { host.isEnabled }, set: { host.setEnabled($0) }))
            } footer: {
                Text(L("PhoneUse on iPhone and iPad connects to this Mac over a USB cable, the local network or a VPN such as Tailscale. It can show screens, tap, press buttons, type, rotate and take screenshots. While this is on, PhoneUse keeps running in the background after you close its window; after you quit with ⌘Q, iPhone and iPad cannot connect."))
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
        Section(L("Status")) {
            if let error = host.startError {
                Label(L("Listening could not start: \(error)"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            } else if let port = server.port {
                LabeledContent(L("Listening port")) { Text(String(port)).monospacedDigit().textSelection(.enabled) }
                let addresses = RemoteServer.localAddresses()
                if !addresses.isEmpty {
                    LabeledContent(L("Addresses")) {
                        Text(addresses.map { RemoteAddress.format(host: $0, port: port) }.joined(separator: "\n"))
                            .font(.callout.monospaced())
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
                if server.localNetworkDenied {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(L("macOS does not allow PhoneUse to access the local network, so iPhones and iPads on the same network cannot find this Mac. USB and VPN connections are not affected."),
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(L("Open Local Network Settings")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            Button(L("Retry")) { Task { await server.retryLocalNetwork() } }
                        }
                    }
                }
                LabeledContent("USB") {
                    Text(server.usbDevices.isEmpty ? L("Connect an iPhone or iPad with a cable and open PhoneUse on it")
                         : L("\(server.usbDevices.count) iPhones or iPads can connect by cable"))
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("Starting…")).foregroundStyle(.secondary)
                }
            }
        }

        Section {
            if let pairing = server.pairing {
                PairingCodeView(pairing: pairing) { server.closePairingWindow() }
            } else {
                HStack {
                    if let pairedName {
                        Label(L("Paired with \(pairedName)"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    Spacer()
                    Button(L("Pair New iPhone or iPad…")) {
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
            Text(L("Pairing"))
        } footer: {
            Text(L("Open PhoneUse on the iPhone or iPad, choose this Mac and enter the 4-digit pairing code. With a cable to this Mac, no shared network is needed. If this Mac does not appear, for example on another subnet, use a cable, or tap Pair by IP Address… and enter one of the addresses above. The code is valid for 3 minutes and works once; 10 wrong attempts in a row invalidate it."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: server.lastPaired) { _, paired in
            if let paired { pairedName = paired.name.isEmpty ? L("New iPhone or iPad") : paired.name }
        }

        Section(L("Paired iPhones and iPads")) {
            if server.clients.isEmpty {
                Text(L("No paired iPhone or iPad yet.")).foregroundStyle(.secondary)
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
            LabeledContent(L("Port")) {
                HStack(spacing: 8) {
                    TextField(L("Port"), text: $text, prompt: Text(L("Automatic")))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 90)
                        .onSubmit(apply)
                    if applying {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(L("Apply"), action: apply).disabled(entered == savedText)
                    }
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        } footer: {
            Text(L("Leave empty to choose a port automatically and keep it. To allow it in a firewall or router, enter a fixed port between \(String(RemoteServer.portRange.lowerBound)) and \(String(RemoteServer.portRange.upperBound)). After a change, iPhones and iPads on the same local network find the new port on their own; those that connect only through a VPN such as Tailscale need to connect once on the local network, or pair again."))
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
            error = L("Enter a number between \(String(RemoteServer.portRange.lowerBound)) and \(String(RemoteServer.portRange.upperBound)), or leave it empty for automatic")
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
                Text(L("Expires in \(remaining / 60):\(String(format: "%02d", remaining % 60))"))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if pairing.failures > 0 {
                Text(L("\(pairing.failures) wrong attempts")).font(.caption).foregroundStyle(.orange)
            }
            Button(L("Cancel Pairing"), action: cancel)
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
            Button(L("Remove"), role: .destructive) { confirming = true }
        }
        .confirmationDialog(L("Remove “\(client.name)”?"), isPresented: $confirming) {
            Button(L("Remove"), role: .destructive, action: remove)
        } message: {
            Text(L("It disconnects immediately and must be paired again to connect."))
        }
    }

    private var detail: String {
        var parts = [L("Paired \(client.pairedAt.formatted(date: .abbreviated, time: .shortened))")]
        if connected {
            parts.append(showing.map { L("Viewing \($0)") } ?? L("Connected"))
            if overUSB { parts.append("USB") }
        } else if let lastSeen = client.lastSeen {
            parts.append(L("Last connected \(lastSeen.formatted(.relative(presentation: .named)))"))
        }
        return parts.joined(separator: " · ")
    }
}
