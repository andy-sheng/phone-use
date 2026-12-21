import PhoneUseRemote
import SwiftUI

/// The Mac's simulators and emulators: start a shut down or hibernated one, or open a running one.
struct SimulatorSheet: View {
    enum Platform: String, CaseIterable, Identifiable {
        case all = "全部"
        case ios = "iOS"
        case android = "Android"
        var id: Self { self }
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
                    Picker("平台", selection: $platform) {
                        ForEach(Platform.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    Toggle("就绪后自动打开", isOn: $opensStartedDevices)
                } footer: {
                    Text("模拟器在 Mac 上启动完成后，直接进入远程控制。")
                }
                content
            }
            .mobileListStyle()
            // The search field already separates the list from the title; keep the filter close to it.
            .contentMargins(.top, 8, for: .scrollContent)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索模拟器")
            .navigationTitle("模拟器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
                ContentUnavailableView(query.isEmpty ? "没有模拟器" : "没有找到“\(query)”",
                                       systemImage: "iphone.slash",
                                       description: Text(query.isEmpty ? "在 Mac 上用 Xcode 或 Android Studio 创建模拟器后，它们会出现在这里。" : "换个关键词试试。"))
                    .listRowBackground(Color.clear)
            }
        }
        if !running.isEmpty {
            Section("运行中") {
                ForEach(running) { device in
                    SimulatorRow(device: device) {
                        Button("打开") { open(device) }
                            .buttonStyle(.borderedProminent)
                            .foregroundStyle(MobileTheme.ink)
                    }
                }
            }
        }
        if !startable.isEmpty {
            Section("可启动") {
                ForEach(startable) { device in
                    SimulatorRow(device: device) {
                        if connection.starting.contains(device.id) {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("正在启动").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        } else {
                            Button {
                                connection.start(device)
                            } label: {
                                // A Label in a list row takes the row's wide icon column.
                                HStack(spacing: 4) {
                                    Image(systemName: "play.fill").font(.footnote)
                                    Text("启动")
                                }
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("启动 \(device.name)")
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
                Text("需在 Mac 上启动")
            } footer: {
                Text("这些模拟器暂时无法从 \(ThisDevice.name) 启动。旧版 Mac 端 PhoneUse 不能启动 Android 模拟器，请更新 Mac 上的 PhoneUse，或在 Mac 上启动后再打开。")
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
        return device.connection == "snapshot" ? "\(version) · 已休眠" : version
    }
}
