import SwiftUI

/// PhoneUse for iPhone: a remote front end for the devices connected to a Mac running PhoneUse.
/// The Mac does all device work; this app pairs with it, shows the video and sends input.
@main
struct PhoneUseMobileApp: App {
    @StateObject private var store = HostStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(store)
        }
        .onChange(of: scenePhase) { previous, phase in
            // Macs may have restarted or come and gone while the app was in the background.
            if phase == .active, previous == .background { store.restartBrowsing() }
        }
    }
}
