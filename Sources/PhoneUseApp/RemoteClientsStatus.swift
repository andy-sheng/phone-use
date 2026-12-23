import PhoneUseKit
import PhoneUseRemote
import PhoneUseUI
import SwiftUI

/// A paired iPhone or iPad connected now, and the devices it shows.
struct RemoteConnection: Identifiable, Equatable {
    let id: String
    let name: String
    let overUSB: Bool
    let deviceNames: [String]

    /// Clients send only their name, which for an iPad says so.
    var symbolName: String { name.localizedCaseInsensitiveContains("iPad") ? "ipad" : "iphone" }

    var detail: String {
        let showing = deviceNames.isEmpty ? L("Connected") : L("Viewing \(Self.summary(of: deviceNames))")
        return [showing, overUSB ? "USB" : L("Network")].joined(separator: " · ")
    }

    /// Names up to three shown devices; an iPhone can show any number, so more are counted.
    static func summary(of devices: [String]) -> String {
        guard devices.count > 3 else { return devices.joined(separator: L(", ")) }
        return L("\(devices.prefix(2).joined(separator: L(", "))) and more, \(devices.count) devices in all")
    }

    /// The connected iPhones in pairing order. A device the Mac no longer lists shows its ID.
    static func current(clients: [RemoteClientRecord], connected: [String: Int], overUSB: [String: Int],
                        activity: [RemoteClientActivity], deviceName: (String) -> String?) -> [RemoteConnection] {
        clients.filter { connected[$0.id] != nil }.map { client in
            let shown = activity.first { $0.clientID == client.id }?.deviceIDs ?? []
            return RemoteConnection(id: client.id, name: client.name.isEmpty ? "iPhone" : client.name,
                                    overUSB: overUSB[client.id] != nil,
                                    deviceNames: shown.map { deviceName($0) ?? $0 })
        }
    }
}

/// The paired iPhones connected right now, beneath the device list. Draws nothing while none is.
struct RemoteClientsStatus: View {
    @ObservedObject var host: RemoteAccessHost

    var body: some View {
        if let server = host.server {
            ConnectedClientsStatus(server: server, host: host)
        }
    }
}

private struct ConnectedClientsStatus: View {
    @ObservedObject var server: RemoteServer
    @ObservedObject var host: RemoteAccessHost
    @EnvironmentObject private var model: DeviceListModel
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PhoneUseSettings.tabKey) private var settingsTab = PhoneUseSettings.Tab.assistant
    @State private var showsDetails = false

    private var connections: [RemoteConnection] {
        RemoteConnection.current(clients: server.clients, connected: server.connectedClients,
                                 overUSB: server.usbConnectedClients, activity: host.activity) { id in
            model.devices.first { $0.id == id }?.name
        }
    }

    var body: some View {
        let connections = connections
        // A stack rather than a bare `if`, so the row animates in and out of the sidebar.
        VStack(spacing: 0) {
            if !connections.isEmpty {
                Button { showsDetails.toggle() } label: { RemoteClientsSummary(connections: connections) }
                    .buttonStyle(.plain)
                    .help(L("Connected iPhones and iPads can view and control the devices on this Mac"))
                    .popover(isPresented: $showsDetails, arrowEdge: .trailing) { details(connections) }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: connections.isEmpty)
        .onChange(of: connections.isEmpty) { _, empty in
            if empty { showsDetails = false }
        }
    }

    private func details(_ connections: [RemoteConnection]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Connected iPhones and iPads")).font(.headline)
            ForEach(connections) { connection in
                HStack(spacing: 10) {
                    Image(systemName: connection.symbolName)
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(connection.name)
                        Text(connection.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button(L("Remote Access Settings…")) {
                    showsDetails = false
                    settingsTab = .remote
                    openSettings()
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// One iPhone's or iPad's name and what it shows, or how many are connected.
struct RemoteClientsSummary: View {
    let connections: [RemoteConnection]

    var body: some View {
        let single = connections.count == 1 ? connections.first : nil
        HStack(spacing: 10) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(.green)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(single?.name ?? L("\(connections.count) iPhones or iPads connected"))
                    .lineLimit(1)
                Text(single?.detail ?? connections.map(\.name).joined(separator: L(", ")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .glassSurface(in: RoundedRectangle(cornerRadius: 12, style: .continuous), interactive: true)
        .accessibilityElement(children: .combine)
        .accessibilityHint(L("Shows details about the connected iPhones and iPads"))
    }
}
