import PhoneUseRemote
import SwiftUI

/// The Mac's simulators and emulators: start a shut down or hibernated one, or open a running one.
struct SimulatorSheet: View {
    enum Platform: String, CaseIterable, Identifiable {
        case all, ios, android
        var id: Self { self }

        var title: String {
            switch self {
            case .all: L("All")
            case .ios: "iOS"
            case .android: "Android"
            }
        }
    }

    @ObservedObject var connection: MacConnection
    /// Opens a running device once the sheet is gone.
    let open: (RemoteDevice) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MacConnection.opensStartedDevicesKey) private var opensStartedDevices = true
    @State private var query = ""
    @State private var platform = Platform.all

    private var virtualDevices: [RemoteDevice] {
        connection.devices.filter { device in
            guard device.isVirtual else { return false }
            switch platform {
            case .all: break
            case .ios: guard device.platform == .ios else { return false }
            case .android: guard device.platform == .android else { return false }
            }
            let query = query.trimmingCharacters(in: .whitespaces)
            return query.isEmpty || device.name.localizedCaseInsensitiveContains(query)
                || (device.osVersion ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(L("Platform"), selection: $platform) {
                        ForEach(Platform.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    Toggle(L("Open automatically when ready"), isOn: $opensStartedDevices)
                } footer: {
                    Text(L("Goes straight to remote control once a simulator has started on the Mac."))
                }
                content
            }
            .mobileListStyle()
            // The search field already separates the list from the title; keep the filter close to it.
            .contentMargins(.top, 8, for: .scrollContent)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: L("Search Simulators"))
            .navigationTitle(L("Simulators"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .animation(.default, value: connection.starting)
        }
    }

    @ViewBuilder
    private var content: some View {
        let devices = virtualDevices
        let running = devices.filter(\.isReady)
        let startable = devices.filter { !$0.isReady && $0.canStart }
        let unavailable = devices.filter { !$0.isReady && !$0.canStart }
        if devices.isEmpty {
            Section {
                ContentUnavailableView(query.isEmpty ? L("No Simulators") : L("No Results for “\(query)”"),
                                       systemImage: "iphone.slash",
                                       description: Text(query.isEmpty ? L("Simulators appear here after you create them on the Mac with Xcode or Android Studio.") : L("Try another search.")))
                    .listRowBackground(Color.clear)
            }
        }
        if !running.isEmpty {
            Section(L("Running")) {
                ForEach(running) { device in
                    SimulatorRow(device: device) {
                        Button(L("Open")) { open(device) }
                            .buttonStyle(.borderedProminent)
                            .foregroundStyle(MobileTheme.ink)
                    }
                }
            }
        }
        if !startable.isEmpty {
            Section(L("Ready to Start")) {
                ForEach(startable) { device in
                    SimulatorRow(device: device) {
                        if connection.starting.contains(device.id) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(L("Starting")).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        } else {
                            Button {
                                connection.start(device)
                            } label: {
                                // A Label in a list row takes the row's wide icon column.
                                HStack(spacing: 4) {
                                    Image(systemName: "play.fill").font(.footnote)
                                    Text(L("Start"))
                                }
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel(L("Start \(device.name)"))
                        }
                    }
                }
            }
        }
        if !unavailable.isEmpty {
            Section {
                ForEach(unavailable) { device in
                    SimulatorRow(device: device) { EmptyView() }
                }
            } header: {
                Text(L("Start on the Mac"))
            } footer: {
                Text(L("These simulators cannot be started from this \(ThisDevice.name) right now. Earlier versions of PhoneUse on the Mac cannot start Android emulators; update PhoneUse on the Mac, or start them there first."))
            }
        }
    }
}

private struct SimulatorRow<Accessory: View>: View {
    let device: RemoteDevice
    @ViewBuilder let accessory: () -> Accessory
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                DeviceIcon(device: device)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(device.name)
                    .font(.headline)
                    .lineLimit(2)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Otherwise the separator starts under the button's title.
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            accessory()
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        let system = device.platform == .android ? "Android" : (device.productType?.hasPrefix("iPad") == true ? "iPadOS" : "iOS")
        let version = device.osVersion.map { "\(system) \($0)" } ?? system
        return device.connection == "snapshot" ? L("\(version) · Hibernated") : version
    }
}
