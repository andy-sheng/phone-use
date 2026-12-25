import PhoneUseKit
import SwiftUI

/// Several devices shown together, kept in the sidebar under a name of its own, apart from the
/// devices themselves. It only refers to them: changing or deleting a group leaves its devices alone.
struct DeviceGroup: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var deviceIDs: [DeviceSummary.ID]
    /// Where the user put each device; empty while the group keeps itself tidy.
    var placements: [DeviceSummary.ID: StagePlacement] = [:]

    /// The first "Group N" no other group has.
    static func defaultName(among groups: [DeviceGroup]) -> String {
        let names = Set(groups.map(\.name))
        return (1...).lazy.map { L("Group \($0)") }.first { !names.contains($0) }!
    }
}

/// Keeps the groups between launches.
struct DeviceGroupStore {
    static let key = "sidebar.deviceGroups"
    var defaults: UserDefaults = .standard

    func load() -> [DeviceGroup] {
        defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([DeviceGroup].self, from: $0) } ?? []
    }

    func save(_ groups: [DeviceGroup]) {
        guard let data = try? JSONEncoder().encode(groups) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

// MARK: Sidebar

/// A row the sidebar can select: a device, or a group of them.
enum SidebarItem: Hashable {
    case device(DeviceSummary.ID)
    case group(DeviceGroup.ID)
}

/// What a click in the sidebar asks for. One row shows what it stands for; several devices are
/// only picked, to be made into a group, and leave the window showing what it did.
enum SidebarChoice: Equatable {
    case show(SidebarItem)
    case pick(Set<DeviceSummary.ID>)
    case nothing

    init(_ items: Set<SidebarItem>, replacing current: Set<SidebarItem>) {
        // A group cannot be picked together with other rows, so clicking one shows it.
        if let group = items.subtracting(current).first(where: \.isGroup) ?? (items.count == 1 ? items.first : nil) {
            self = .show(group)
            return
        }
        let devices = Set(items.compactMap { item in
            if case .device(let id) = item { id } else { nil }
        })
        switch devices.count {
        case 0: self = .nothing
        case 1: self = .show(.device(devices.first!))
        default: self = .pick(devices)
        }
    }
}

private extension SidebarItem {
    var isGroup: Bool {
        if case .group = self { true } else { false }
    }
}

/// A group in the sidebar. Its square icon and the names under its own set it apart from a device.
struct DeviceGroupRow: View {
    let group: DeviceGroup
    /// The group's devices that discovery lists.
    let devices: [DeviceSummary]

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "ipad.and.iphone")
                .font(.system(size: 15))
                .frame(width: 32, height: 32)
                .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(group.name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(L("\(group.deviceIDs.count)"))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .help(subtitle)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Group \(group.name), \(subtitle)"))
        .tag(SidebarItem.group(group.id))
    }

    private var subtitle: String {
        guard !group.deviceIDs.isEmpty else { return L("No devices yet") }
        let missing = group.deviceIDs.count - devices.count
        return (devices.map(\.name) + (missing > 0 ? [L("\(missing) not found")] : [])).joined(separator: L(", "))
    }
}

// MARK: Editor

struct DeviceGroupEditorRequest: Identifiable {
    let id = UUID()
    /// Nil makes a new group.
    var group: DeviceGroup?
    var deviceIDs: [DeviceSummary.ID] = []
}

/// Names a group and picks its devices.
struct DeviceGroupEditor: View {
    /// A picture of several screens needs at least two.
    static let minimumDevices = 2

    @EnvironmentObject private var model: DeviceListModel
    @Environment(\.dismiss) private var dismiss
    private let group: DeviceGroup?
    @State private var name: String
    @State private var deviceIDs: [DeviceSummary.ID]

    init(_ request: DeviceGroupEditorRequest) {
        group = request.group
        _name = State(initialValue: request.group?.name ?? "")
        _deviceIDs = State(initialValue: request.group?.deviceIDs ?? request.deviceIDs)
    }

    private var defaultName: String { group?.name ?? DeviceGroup.defaultName(among: model.groups) }

    /// Devices of the group that discovery no longer lists, such as an unplugged phone.
    private var missing: [DeviceSummary.ID] {
        (group?.deviceIDs ?? []).filter { id in !model.devices.contains { $0.id == id } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(group == nil ? L("New Group") : L("Edit Group")).font(.headline)
            TextField(L("Name"), text: $name, prompt: Text(defaultName))
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("group.name")
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Choose devices to show together")).font(.callout).foregroundStyle(.secondary)
                List {
                    ForEach(model.availableDevices + model.hibernatedDevices + model.unavailableDevices) { device in
                        row(device.id) {
                            SidebarDeviceIcon(device: device, androidStatus: nil)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name)
                                Text([device.osDescription ?? device.platformName,
                                      device.isAvailable || device.isSimulator ? device.connectionDescription : L("Not connected")]
                                    .joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                        }
                    }
                    ForEach(missing, id: \.self) { id in
                        row(id) {
                            Image(systemName: "questionmark.circle")
                                .font(.system(size: 20, weight: .light))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(L("Device not found"))
                                Text(id).font(.caption).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                        }
                    }
                }
                .listStyle(.bordered)
                .frame(height: 300)
            }
            HStack {
                Text(deviceIDs.count < Self.minimumDevices ? L("Choose at least \(Self.minimumDevices) devices") : L("\(deviceIDs.count) selected"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(group == nil ? L("Create") : L("Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(deviceIDs.count < Self.minimumDevices)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func row<Label: View>(_ id: DeviceSummary.ID, @ViewBuilder label: () -> Label) -> some View {
        Toggle(isOn: Binding(get: { deviceIDs.contains(id) }, set: { isOn in
            deviceIDs.removeAll { $0 == id }
            if isOn { deviceIDs.append(id) }
        })) {
            HStack(spacing: 8) {
                label()
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 1)
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? defaultName : trimmed
        if let group {
            model.updateGroup(group.id, name: name, deviceIDs: deviceIDs)
        } else {
            model.createGroup(name: name, deviceIDs: deviceIDs)
        }
        dismiss()
    }
}
