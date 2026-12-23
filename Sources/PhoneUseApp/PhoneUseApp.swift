import AppKit
import AppUpdates
import PhoneUseKit
import PhoneUseMCP
import PhoneUseUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Owned here rather than by a view, so MCP clients can use the daemon before any window opens.
    let model = DeviceListModel()
    let mcp = MCPHost()
    let webInspector = WebInspectorWindow()
    /// Paired iPhones show and control devices through this app; off unless turned on in Settings.
    lazy var remote = RemoteAccessHost { [model] in try await model.launcher.start() }
    private var mcpOccupants: [String: DeviceOccupant] = [:]
    private var remoteOccupants: [String: DeviceOccupant] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launched as a bare SwiftPM executable, so opt into a Dock icon and focus explicitly.
        NSApp.setActivationPolicy(.regular)
        if !MCPHost.launchedInBackground { NSApp.activate() }
        mcp.onOccupantsChange = { [weak self] in
            self?.mcpOccupants = $0
            self?.remote.setAgentOccupants($0)
            self?.publishOccupants()
        }
        remote.onOccupantsChange = { [weak self] in
            self?.remoteOccupants = $0
            self?.publishOccupants()
        }
        model.releaseOccupant = { [weak self] deviceID in
            guard let self else { return }
            if mcpOccupants[deviceID] != nil { mcp.claims.release(deviceID) } else { remote.closeDevice(deviceID) }
        }
        mcp.keepsRunning = { [weak self] in self?.remote.keepsAppRunning ?? false }
        remote.startIfEnabled()
        mcp.start(workspace: MCPWorkspaceAccess(
            selectedDevice: { [model] in await model.selection },
            select: { [model] device in await model.selectDevice(device) },
            connect: { [model] device in try await model.connectDevice(device) },
            unlock: { try await DeviceUnlockController.shared.unlock($0) },
            endPreview: { [model] device in await model.endPreview(for: device) },
            changeGeometry: { [model] device, change in try await model.changeGeometry(for: device, change: change) }
        )) { [model] in try await model.launcher.start() }
        // A hibernation or resumption that an earlier exit interrupted leaves files or a half-made simulator.
        Task.detached(priority: .utility) { await SimulatorSnapshots.recoverInterruptedOperations() }
    }

    /// An agent's claim wins over a remote viewer's when both use the same device.
    private func publishOccupants() {
        model.setOccupants(remoteOccupants.merging(mcpOccupants) { _, agent in agent })
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let finish = MCPServer.finishRecordingsBeforeTermination() else { return .terminateNow }
        Task {
            await finish.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Diagnostics.record("process.stop")
        mcp.stop()
        remote.stop()
        model.stop()
    }

    /// SwiftUI does not reopen a `Window` scene that launched suppressed or was closed while MCP
    /// kept the app alive, so clicking the Dock icon or opening the app again does it here.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showMainWindow() }
        return true
    }

    /// Opens the main window through its Window menu item (`MainWindowCommands`).
    private func showMainWindow() {
        guard let menu = NSApp.windowsMenu,
              let index = menu.items.firstIndex(where: { $0.title == PhoneUseMacApp.mainWindowTitle }) else { return }
        menu.performActionForItem(at: index)
    }

    /// Closing the last window quits, unless an MCP client still uses the app or iPhones may connect.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        guard mcp.connectionCount == 0, !remote.keepsAppRunning else {
            mcp.windowsClosed()
            return false
        }
        return true
    }
}

@main
struct PhoneUseMacApp: App {
    static let mainWindowTitle = "PhoneUse"
    static let mainWindowID = "device-main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var updater = AppUpdater()

    init() {
        PhoneUseConfiguration.current = .phoneUse
        Diagnostics.startup()
    }

    var body: some Scene {
        Window(Self.mainWindowTitle, id: Self.mainWindowID) {
            PhoneUseWindow(webInspector: appDelegate.webInspector, remote: appDelegate.remote)
                .environmentObject(appDelegate.model)
                .environmentObject(appDelegate.mcp.activity)
        }
        .defaultSize(width: 1280, height: 920)
        // Started by phone-use-mcp: serve without a window until the user opens one. Restoring
        // the window an earlier run left open would show it anyway.
        .defaultLaunchBehavior(MCPHost.launchedInBackground ? .suppressed : .automatic)
        .restorationBehavior(MCPHost.launchedInBackground ? .disabled : .automatic)
        .commands {
            MainWindowCommands()
            DiagnosticCommands()
            MCPSetupCommands()
            CommandGroup(after: .appInfo) {
                Button(L("Check for Updates…"), action: updater.checkForUpdates)
                    .disabled(!updater.canCheckForUpdates)
            }
        }

        Settings {
            PhoneUseSettings(remote: appDelegate.remote)
        }
    }
}

/// The Settings window, reopening on the tab used last.
struct PhoneUseSettings: View {
    static let tabKey = "settings.tab"

    enum Tab: String {
        case assistant, snapshots, remote
    }

    let remote: RemoteAccessHost
    @AppStorage(Self.tabKey) private var tab = Tab.assistant

    var body: some View {
        TabView(selection: $tab) {
            MCPSettingsView()
                .tabItem { Label(L("AI Assistants"), systemImage: "sparkles") }
                .tag(Tab.assistant)
            SimulatorSnapshotSettingsView()
                .tabItem { Label(L("Simulator Snapshots"), systemImage: "moon.zzz") }
                .tag(Tab.snapshots)
            RemoteAccessSettingsView(host: remote)
                .tabItem { Label(L("iPhone and iPad"), systemImage: "iphone.radiowaves.left.and.right") }
                .tag(Tab.remote)
        }
    }
}

/// Lists the main window in the Window menu even while it is closed. SwiftUI leaves the item out
/// when the window launched suppressed, which would leave no way back to it.
struct MainWindowCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .singleWindowList) {
            Button(PhoneUseMacApp.mainWindowTitle) { openWindow(id: PhoneUseMacApp.mainWindowID) }
        }
    }
}
