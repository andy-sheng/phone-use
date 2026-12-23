import PhoneUseRemote
import SwiftUI

/// Devices to show with those on screen: ready ones join at once, where the layout puts new
/// devices; simulators and emulators start here and join once ready. Always reachable while
/// devices are shown, even when nothing can be added yet.
struct AddDevicesSheet: View {
    @ObservedObject var connection: MacConnection
    /// Back to the device list, from a screen that has one.
    var showList: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MacConnection.opensStartedDevicesKey) private var opensStartedDevices = true
    @State private var query = ""
    /// Devices waiting for the user to agree to end the recording.
    @State private var confirming: [RemoteDevice]?

    private func matches(_ device: RemoteDevice) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || device.name.localizedCaseInsensitiveContains(query)
    }

    private func isShown(_ device: RemoteDevice) -> Bool {
        connection.screens.contains { $0.deviceID == device.id }
    }

    var body: some View {
        let ready = connection.devices.filter { $0.isReady && !isShown($0) && matches($0) }
        let startable = connection.devices.filter { !$0.isReady && $0.canStart && matches($0) }
        let shown = connection.devices.filter { isShown($0) && matches($0) }
        NavigationStack {
            List {
                if ready.isEmpty && startable.isEmpty && query.isEmpty {
                    Section { empty.listRowBackground(Color.clear) }
                }
                if !ready.isEmpty {
                    Section {
                        if ready.count > 1 {
                            Button {
                                add(ready)
                            } label: {
                                Label(L("Add All (\(ready.count))"), systemImage: "plus.rectangle.on.rectangle")
                            }
                        }
                        ForEach(ready) { device in
                            Button { add([device]) } label: { AddDeviceRow(device: device, state: .add) }
                                .buttonStyle(.plain)
                        }
                    } header: {
                        Text(L("Available Devices"))
                    }
                }
                if !startable.isEmpty {
                    Section {
                        ForEach(startable) { device in
                            let starting = connection.starting.contains(device.id)
                            Button { connection.start(device) } label: {
                                AddDeviceRow(device: device, state: starting ? .starting : .start)
                            }
                            .buttonStyle(.plain)
                            .disabled(starting)
                        }
                        Toggle(L("Add automatically when ready"), isOn: $opensStartedDevices)
                    } header: {
                        Text(L("Start a Simulator"))
                    } footer: {
                        Text(opensStartedDevices ? L("It joins the current layout once it has started.") : L("Add it here once it has started."))
                    }
                }
                if !shown.isEmpty {
                    Section(L("Already Shown")) {
                        ForEach(shown) { AddDeviceRow(device: $0, state: .shown) }
                    }
                }
            }
            .mobileListStyle(centered: false)
            .searchable(text: $query, prompt: L("Search Devices"))
            .refreshable { await connection.refreshDevices() }
            .navigationTitle(L("Add Devices"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
            .confirmationDialog(L("Adding a device ends and saves the current recording"), isPresented: Binding(
                get: { confirming != nil }, set: { if !$0 { confirming = nil } }), titleVisibility: .visible) {
                Button(L("End Recording and Add")) {
                    if let devices = confirming { finishAdding(devices) }
                }
                Button(L("Cancel"), role: .cancel) { confirming = nil }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(L("No Other Devices to Add"), systemImage: "rectangle.on.rectangle.slash")
        } description: {
            Text(L("Connect a device to the Mac, or start a simulator on it, then refresh."))
        } actions: {
            Button(L("Refresh")) { Task { await connection.refreshDevices() } }
                .buttonStyle(.bordered)
            if let showList {
                Button(L("Back to Device List")) {
                    dismiss()
                    showList()
                }
            }
        }
    }

    private func add(_ devices: [RemoteDevice]) {
        if connection.isRecording {
            confirming = devices
        } else {
            finishAdding(devices)
        }
    }

    private func finishAdding(_ devices: [RemoteDevice]) {
        confirming = nil
        connection.add(devices)
        dismiss()
    }
}

private struct AddDeviceRow: View {
    enum State { case add, start, starting, shown }

    let device: RemoteDevice
    let state: State
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                DeviceIcon(device: device, size: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).font(.headline).foregroundStyle(Color(.label))
                if let version = device.osVersion, !version.isEmpty {
                    Text((device.platform == .android ? "Android " : "iOS ") + version)
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                }
            }
            Spacer(minLength: 0)
            switch state {
            case .add:
                Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(MobileTheme.accent)
                    .accessibilityLabel(L("Add"))
            case .start:
                Text(L("Start")).font(.subheadline.weight(.semibold)).foregroundStyle(MobileTheme.accent)
            case .starting:
                ProgressView().accessibilityLabel(L("Starting"))
            case .shown:
                Text(L("Shown")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
