import PhoneUseRemote
import SwiftUI
import UIKit

/// What a device window shows: devices of one paired Mac, in order. The window is restored with
/// it when the app relaunches.
struct DeviceWindowValue: Codable, Hashable {
    var hostID: String
    var deviceIDs: [String]
}

/// Devices of one Mac in a window of their own, which Split View and Stage Manager can place
/// beside other apps and beside other devices. Each window keeps its own session with the Mac,
/// as the Mac serves several sessions from one paired iPad.
struct DeviceWindow: View {
    @Binding var value: DeviceWindowValue?
    @EnvironmentObject private var store: HostStore
    @StateObject private var scene = WindowScene()

    var body: some View {
        Group {
            if let value, let host = store.host(id: value.hostID) {
                DeviceWindowScreen(host: host, store: store, deviceIDs: value.deviceIDs, scene: scene) { shown in
                    self.value?.deviceIDs = shown
                }
                // A new pairing replaces the session even when the Mac's ID is unchanged.
                .id(host.pairedAt)
            } else {
                ContentUnavailableView {
                    Label(L("Mac Not Found"), systemImage: "desktopcomputer")
                } description: {
                    Text(L("This Mac was removed from PhoneUse. Pair it again, then open the devices from the device list."))
                } actions: {
                    Button(L("Close Window"), action: scene.close)
                }
            }
        }
        .background(WindowSceneReader(scene: scene))
        // Only this window may have been restored: find the Mac over USB and Bonjour.
        .onAppear { store.startBrowsing() }
    }
}

private struct DeviceWindowScreen: View {
    @StateObject private var connection: MacConnection
    let deviceIDs: [String]
    @ObservedObject var scene: WindowScene
    /// Records the devices shown now, so the restored window shows them again.
    let shown: ([String]) -> Void
    @State private var requested = false

    init(host: RemoteHost, store: HostStore, deviceIDs: [String], scene: WindowScene, shown: @escaping ([String]) -> Void) {
        _connection = StateObject(wrappedValue: {
            let connection = MacConnection(host: host, store: store)
            // No device list to shrink into small windows over: closing the large device brings up the next.
            connection.allowsWindows = false
            return connection
        }())
        self.deviceIDs = deviceIDs
        self.scene = scene
        self.shown = shown
    }

    var body: some View {
        RemoteScreenView(connection: connection, closeWindow: scene.close)
            .background(WindowSceneReader(scene: scene, title: title))
            .onAppear { connection.connectIfNeeded() }
            // Whether the Mac can show several devices is known once connected.
            .onChange(of: connection.state, initial: true) { _, state in
                guard state == .connected, !requested else { return }
                requested = true
                connection.showOnStage(deviceIDs)
            }
            .onChange(of: connection.screens.map(\.deviceID)) { _, ids in
                if !ids.isEmpty {
                    shown(ids)
                } else if requested {
                    // The last device was closed: so is its window.
                    scene.close()
                }
            }
            .onDisappear { connection.disconnect() }
    }

    private var title: String {
        let names = connection.screens.map(\.name)
        return names.isEmpty ? connection.hostName : names.joined(separator: L(", "))
    }
}

/// The window scene a view is in, to title its window and close it.
@MainActor
final class WindowScene: ObservableObject {
    fileprivate weak var scene: UIWindowScene?

    /// Closes the window with the system's animation; the app keeps its other windows.
    func close() {
        guard let scene else { return }
        let options = UIWindowSceneDestructionRequestOptions()
        options.windowDismissalAnimation = .standard
        UIApplication.shared.requestSceneSessionDestruction(scene.session, options: options)
    }
}

/// Finds the view's window scene and names the window in the app switcher and Stage Manager.
struct WindowSceneReader: UIViewRepresentable {
    let scene: WindowScene
    var title: String?

    func makeUIView(context: Context) -> SceneProbe {
        let probe = SceneProbe()
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ probe: SceneProbe, context: Context) {
        let scene = scene, title = title
        probe.found = { windowScene in
            scene.scene = windowScene
            if let title, windowScene.title != title { windowScene.title = title }
        }
        probe.report()
    }

    final class SceneProbe: UIView {
        var found: ((UIWindowScene) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            if let windowScene = window?.windowScene { found?(windowScene) }
        }
    }
}

/// Keeps the screen awake while any window shows a device.
@MainActor
enum ScreenWakeLock {
    private static var holders = 0

    static func acquire() {
        holders += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    static func release() {
        holders = max(0, holders - 1)
        if holders == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}
