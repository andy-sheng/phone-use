import PhoneUseRemote
import SwiftUI

/// Beneath the device list: the paired iPhones connected now, then buttons for remote access
/// and Settings, so neither hides behind the menu bar.
struct SidebarFooter: View {
    let remote: RemoteAccessHost

    var body: some View {
        VStack(spacing: 0) {
            RemoteClientsStatus(host: remote)
            SidebarBottomBar(remote: remote)
        }
    }
}

private struct SidebarBottomBar: View {
    @ObservedObject var remote: RemoteAccessHost
    @Environment(\.openSettings) private var openSettings
    @AppStorage(PhoneUseSettings.tabKey) private var settingsTab = PhoneUseSettings.Tab.assistant

    var body: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 0)
            if let server = remote.server {
                ServingRemoteButton(server: server) { openRemoteSettings() }
            } else {
                RemoteAccessButton(status: .off) { openRemoteSettings() }
            }
            Button(L("Settings"), systemImage: "gearshape") { openSettings() }
                .help(L("Settings"))
        }
        .labelStyle(.iconOnly)
        .buttonStyle(SidebarIconButtonStyle())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func openRemoteSettings() {
        settingsTab = .remote
        openSettings()
    }
}

/// Follows the running server, for whether an iPhone or iPad is connected now.
private struct ServingRemoteButton: View {
    @ObservedObject var server: RemoteServer
    let action: () -> Void

    var body: some View {
        let connected = server.clients.filter { server.connectedClients[$0.id] != nil }.count
        RemoteAccessButton(status: connected > 0 ? .connected(connected) : .waiting, action: action)
    }
}

/// Opens the iPhone and iPad settings; green while one is connected.
struct RemoteAccessButton: View {
    enum Status {
        case off, waiting, connected(Int)

        var help: String {
            switch self {
            case .off: L("iPhone and iPad: remote access is off")
            case .waiting: L("iPhone and iPad: remote access is on, waiting for a connection")
            case .connected(let count): L("iPhone and iPad: \(count) connected")
            }
        }
    }

    let status: Status
    let action: () -> Void

    var body: some View {
        Button(L("iPhone and iPad"), systemImage: "iphone.radiowaves.left.and.right", action: action)
            .foregroundStyle(status.isConnected ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
            .help(status.help)
            .accessibilityValue(status.help)
    }
}

private extension RemoteAccessButton.Status {
    var isConnected: Bool {
        if case .connected = self { true } else { false }
    }
}

/// A plain icon, as in Finder's and Xcode's sidebar bars, highlighted under the pointer.
private struct SidebarIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        IconButton(configuration: configuration)
    }

    private struct IconButton: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 15))
                .frame(width: 30, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : isHovering && isEnabled ? 0.07 : 0))
                }
                .onHover { isHovering = $0 }
                .opacity(isEnabled ? 1 : 0.5)
        }
    }
}
