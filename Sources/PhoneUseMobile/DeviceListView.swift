import PhoneUseRemote
import SwiftUI

/// The devices available through one paired Mac.
struct DeviceListView: View {
    @StateObject private var connection: MacConnection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    @State private var showingSimulators = false
    /// Opened once the simulator sheet has gone, since one presentation must end before the next.
    @State private var deviceAfterSheet: RemoteDevice?
    /// Choosing devices to show at once, in the order chosen.
    @State private var selecting = false
    @State private var selection: [String] = []
    private let repair: () -> Void

    init(host: RemoteHost, store: HostStore, repair: @escaping () -> Void) {
        _connection = StateObject(wrappedValue: MacConnection(host: host, store: store))
        self.repair = repair
    }

    var body: some View {
        List {
            Section {
                hostSummary
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            switch connection.state {
            case .connecting:
                EmptyView()
            case .failed(let message):
                connectionFailure(message)
            case .connected:
                if !connection.hasDeviceList {
                    PendingDeviceList(retry: connection.connect)
                } else if connection.devices.isEmpty {
                    emptyDevices
                        .listRowBackground(Color.clear)
                } else {
                    if !selecting, let device = connection.continuableDevice {
                        continueSection(device)
                    }
                    deviceSections
                }
            }
        }
        .mobileListStyle()
        .navigationTitle("设备")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selecting)
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allSelected ? "取消全选" : "全选") {
                        selection = allSelected ? [] : selection + readyIDs.filter { !selection.contains($0) }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { setSelecting(false) }
                }
            } else if canSelectSeveral {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("选择") { setSelecting(true) }
                        .accessibilityHint("选择多台设备同时显示")
                }
            }
            if !selecting, connection.layout == .windows, connection.showsSeveral {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section("在舞台中一起显示") {
                            ForEach([RemoteLayoutChoice.primary, .grid]) { choice in
                                Button(choice.title, systemImage: choice.symbol) { connection.setLayout(choice) }
                            }
                        }
                    } label: {
                        Label("舞台", systemImage: connection.stageStyle == .primary ? RemoteLayoutChoice.primary.symbol
                                                                                      : RemoteLayoutChoice.grid.symbol)
                    }
                    .accessibilityHint("把小窗中的设备放在一起显示")
                }
            }
            if !selecting, connection.state == .connected, connection.devices.contains(where: \.isVirtual) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingSimulators = true
                    } label: {
                        Label("模拟器", systemImage: "play.rectangle.on.rectangle")
                    }
                    .accessibilityHint("启动或打开 Mac 上的模拟器")
                }
            }
        }
        .sheet(isPresented: $showingSimulators, onDismiss: openDeviceAfterSheet) {
            SimulatorSheet(connection: connection) { device in
                deviceAfterSheet = device
                showingSimulators = false
            }
        }
        .onChange(of: connection.readyToOpen) { _, device in
            guard let device else { return }
            connection.readyToOpen = nil
            if showingSimulators {
                deviceAfterSheet = device
                showingSimulators = false
            } else {
                connection.open(device)
            }
        }
        .refreshable { await connection.refreshDevices() }
        .onAppear { connection.connectIfNeeded() }
        .onDisappear { if !connection.isShowing { connection.disconnect() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { connection.resume() }
        }
        .fullScreenCover(isPresented: Binding(get: { connection.isExpanded },
                                              set: { if !$0 { connection.minimize() } })) {
            RemoteScreenView(connection: connection)
        }
        // Minimized devices float over the list, which stays usable to open or start more.
        // Choosing devices tucks them aside.
        .overlay {
            if connection.layout == .windows && connection.isShowing {
                FloatingWindowsLayer(connection: connection, collapsed: selecting)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                selectionBar
            } else if !connection.isExpanded {
                VStack(spacing: 0) {
                    if let notice = connection.notice { NoticeView(text: notice) }
                    // A recording goes on behind the small windows; it can stop here too.
                    if let startedAt = connection.recordingStartedAt {
                        RecordingIndicator(startedAt: startedAt) { connection.stopRecording() }
                            .padding(.bottom, 8)
                    }
                }
                .animation(.smooth, value: connection.recordingStartedAt)
            }
        }
        .focusedSceneValue(\.remoteScreen, windowCommands)
        .onChange(of: canSelectSeveral) { _, can in
            if !can { setSelecting(false) }
        }
    }

    /// The Device menu while the devices float in small windows over the list: bring one up or
    /// put them on the stage.
    private var windowCommands: RemoteScreenCommands? {
        guard connection.layout == .windows, connection.isShowing else { return nil }
        return RemoteScreenCommands(
            buttons: [], canRotate: false, isOpen: false, isRecording: connection.isRecording, keyboardShown: false,
            canPlaySound: false, soundPlaying: false, isFullScreen: false, canMinimize: false,
            layout: connection.showsSeveral ? .focused : nil, minimized: true,
            devices: connection.screens.map { .init(id: $0.deviceID, name: $0.name) },
            focusedID: connection.screen?.deviceID) { [connection] command in
                switch command {
                case .focus(let deviceID): connection.expand(deviceID)
                case .setLayout(let choice): connection.setLayout(choice)
                case .toggleStage: connection.toggleStage()
                case .toggleStageStyle: connection.toggleStageStyle()
                case .toggleRecording: connection.stopRecording()
                case .close: connection.closeScreen()
                default: break
                }
            }
    }

    /// Choosing several needs a Mac that can show them at once and at least two devices to show.
    private var canSelectSeveral: Bool {
        connection.state == .connected && connection.canShowSeveral && readyIDs.count >= 2
    }

    private var readyIDs: [String] { connection.devices.filter(\.isReady).map(\.id) }

    /// The chosen devices that are still ready, in the order chosen.
    private var chosen: [String] {
        let ready = Set(readyIDs)
        return selection.filter(ready.contains)
    }

    private var allSelected: Bool {
        let ready = readyIDs
        return !ready.isEmpty && ready.allSatisfy(selection.contains)
    }

    private func setSelecting(_ on: Bool) {
        selection = []
        selecting = on
    }

    private var selectionBar: some View {
        let chosen = chosen
        let added = chosen.filter { id in !connection.screens.contains { $0.deviceID == id } }.count
        let title = chosen.isEmpty ? "选择要显示的设备"
            : !connection.isShowing ? "打开 \(chosen.count) 台设备"
            : added > 0 ? "加入舞台（新增 \(added) 台）" : "显示舞台"
        return HStack(spacing: 10) {
            Button {
                if chosen.count == 1 && !connection.isShowing, let device = connection.devices.first(where: { $0.id == chosen[0] }) {
                    connection.open(device)
                } else {
                    connection.showOnStage(chosen)
                }
                setSelecting(false)
            } label: {
                Text(title)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(MobileTheme.ink)
            if supportsMultipleWindows {
                Button {
                    openInWindow(chosen)
                    setSelecting(false)
                } label: {
                    Label("在新窗口中打开", systemImage: "macwindow.badge.plus")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 30, minHeight: 30)
                }
                .buttonStyle(.bordered)
            }
        }
        .controlSize(.large)
        .disabled(chosen.isEmpty)
        .frame(maxWidth: 560)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// A window of their own, which Split View and Stage Manager can place beside other apps.
    private func openInWindow(_ deviceIDs: [String]) {
        guard !deviceIDs.isEmpty else { return }
        openWindow(value: DeviceWindowValue(hostID: connection.host.hostID, deviceIDs: deviceIDs))
    }

    private func toggleSelection(_ device: RemoteDevice) {
        if let index = selection.firstIndex(of: device.id) {
            selection.remove(at: index)
        } else {
            selection.append(device.id)
        }
    }

    private var hostSummary: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(connection.hostName)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    switch connection.state {
                    case .connecting:
                        ProgressView().controlSize(.small).tint(.white).accessibilityHidden(true)
                        Text("正在连接…")
                    case .connected:
                        Image(systemName: connection.overUSB ? "cable.connector" : "network")
                            .accessibilityHidden(true)
                        Text(connection.overUSB ? "已通过 USB 连接" : "已通过网络连接")
                    case .failed:
                        Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                        Text("连接失败")
                    }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(connection.state == .connected ? MobileTheme.mint : .white)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !dynamicTypeSize.isAccessibilitySize {
                MacIcon(kind: connection.macKind, size: 64, onDark: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(MobileTheme.headerGradient, in: RoundedRectangle(cornerRadius: 20))
        .accessibilityElement(children: .combine)
    }

    /// Opens a device, or brings up the one already shown in a small window.
    private func open(_ device: RemoteDevice) {
        if connection.screens.contains(where: { $0.deviceID == device.id }) {
            connection.expand(device.id)
        } else {
            connection.open(device)
        }
    }

    private func openDeviceAfterSheet() {
        guard let device = deviceAfterSheet else { return }
        deviceAfterSheet = nil
        connection.open(device)
    }

    private func continueSection(_ device: RemoteDevice) -> some View {
        Section {
            Button { connection.open(device) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(MobileTheme.ink)
                        .frame(width: HardwareIcon.defaultSize, height: HardwareIcon.defaultSize)
                        .background(MobileTheme.mint, in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("继续操控")
                            .font(.subheadline)
                            .foregroundStyle(Color(.secondaryLabel))
                        Text(device.name)
                            .font(.headline)
                            .foregroundStyle(Color(.label))
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("继续操控 \(device.name)")
        }
    }

    private var emptyDevices: some View {
        VStack(spacing: 12) {
            HStack(alignment: .bottom, spacing: 14) {
                Image(systemName: "iphone").font(.system(size: 40))
                Image(systemName: "ipad").font(.system(size: 58))
                Image(systemName: "smartphone").font(.system(size: 40))
            }
            .foregroundStyle(MobileTheme.accent)
            .padding(.bottom, 8)
            .accessibilityHidden(true)
            Text("还没有设备").font(.title3.bold())
            Text("将手机或平板连接到 Mac，或在 Mac 上启动模拟器。设备会自动出现在这里。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 330)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    private func connectionFailure(_ message: String) -> some View {
        Section {
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.vertical, 4)
            Button(action: connection.connect) {
                Label("重新连接", systemImage: "arrow.clockwise")
            }
            Button(action: repair) {
                Label("重新配对", systemImage: "link")
            }
        } footer: {
            Text("请确认 Mac 已开启远程访问。如果 Mac 移除了这台设备，请重新配对。")
        }
    }

    @ViewBuilder
    private var deviceSections: some View {
        let ready = connection.devices.filter(\.isReady)
        // Powered-off simulators are many and wait in the simulator sheet instead.
        let startable = connection.devices.filter { !$0.isReady && $0.canStart }
        let others = connection.devices.filter { !$0.isReady && !$0.canStart }
        if !ready.isEmpty {
            Section {
                ForEach(ready) { device in
                    if selecting {
                        let selected = selection.contains(device.id)
                        Button { toggleSelection(device) } label: { DeviceRow(device: device, selected: selected) }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                    } else {
                        let shown = connection.screens.contains { $0.deviceID == device.id }
                        Button { open(device) } label: { DeviceRow(device: device, shown: shown) }
                            .buttonStyle(.plain)
                            .accessibilityHint(shown ? "放大小窗中的设备画面" : "打开远程画面")
                            .contextMenu {
                                Button(shown ? "放大" : "打开", systemImage: "play.rectangle") { open(device) }
                                if !shown && connection.isShowing && connection.canShowSeveral {
                                    Button("加入小窗", systemImage: "rectangle.stack.badge.plus") {
                                        connection.addToWindows(device)
                                    }
                                }
                                if shown {
                                    Button("关闭画面", systemImage: "xmark.rectangle") { connection.stopShowing(device.id) }
                                }
                                if supportsMultipleWindows {
                                    Button("在新窗口中打开", systemImage: "macwindow.badge.plus") { openInWindow([device.id]) }
                                }
                                if canSelectSeveral {
                                    Button("选择多台设备…", systemImage: "checkmark.circle") {
                                        setSelecting(true)
                                        selection = [device.id]
                                    }
                                }
                            }
                    }
                }
            } header: {
                Text(selecting ? "选择要同时显示的设备" : "可控制的设备（\(ready.count)）")
            }
        }
        if !startable.isEmpty && !selecting {
            Section {
                Button { showingSimulators = true } label: {
                    HStack(spacing: 12) {
                        HardwareIcon(symbol: "play.rectangle.on.rectangle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("启动模拟器").font(.headline).foregroundStyle(Color(.label))
                            Text(connection.starting.isEmpty ? "Mac 上有 \(startable.count) 台模拟器未运行"
                                                             : "正在启动 \(connection.starting.count) 台模拟器…")
                                .font(.subheadline)
                                .foregroundStyle(Color(.secondaryLabel))
                        }
                        Spacer(minLength: 0)
                        RowChevron()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
            }
        }
        if !others.isEmpty && !selecting {
            Section("未就绪（\(others.count)）") {
                ForEach(others) { device in
                    if let error = device.error, !error.isEmpty {
                        DisclosureGroup {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        } label: {
                            DeviceRow(device: device)
                        }
                    } else {
                        DeviceRow(device: device)
                    }
                }
            }
        }
    }
}

/// Discovery can still recover while the Mac is starting its device service.
private struct PendingDeviceList: View {
    let retry: () -> Void
    @State private var delayed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ProgressView().accessibilityHidden(true)
                Text("正在读取设备…")
            }
            if delayed {
                Text("Mac 还没有返回设备列表。请检查 Mac 上的 PhoneUse 是否能看到设备。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("重新连接", action: retry)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
        }
        .padding(.vertical, 8)
        .task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { delayed = true }
        }
    }
}

private struct DeviceRow: View {
    let device: RemoteDevice
    /// Set while choosing devices to show at once.
    var selected: Bool?
    /// Shown already, such as in a small window.
    var shown = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        HStack(spacing: 12) {
            if !dynamicTypeSize.isAccessibilitySize {
                DeviceIcon(device: device)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(device.name)
                    .font(.headline)
                    .foregroundStyle(Color(.label))
                HStack(spacing: 5) {
                    Image(device.platform == .android ? .platformAndroid : .platformApple)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                    Text(metadata)
                }
                .font(.subheadline)
                .foregroundStyle(Color(.secondaryLabel))
                if let occupant = device.occupant {
                    AgentTag(occupant: occupant)
                        .padding(.top, 2)
                }
                if !device.isReady {
                    Text(guidance)
                        .font(.footnote)
                        .foregroundStyle(Color(.label))
                        .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let selected {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(selected ? MobileTheme.accent : Color(.tertiaryLabel))
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
            } else if shown {
                Text("小窗中")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(MobileTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(MobileTheme.accent.opacity(0.12), in: Capsule())
            } else if device.isReady {
                RowChevron()
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var isIPad: Bool { device.productType?.hasPrefix("iPad") == true }

    private var metadata: String {
        let system = device.platform == .android ? "Android" : (isIPad ? "iPadOS" : "iOS")
        let version = device.osVersion ?? ""
        let systemVersion = version.isEmpty ? system : "\(system) \(version)"
        let parts = [systemVersion, connectionName, ThisDevice.isThis(device) ? "此 \(ThisDevice.name)" : "", screenSummary]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The device's own screen, as the Mac reads it while this client is connected.
    private var screenSummary: String {
        guard device.isReady else { return "" }
        if device.screenOff == true { return "屏幕已关闭" }
        return device.locked == true ? "已锁定" : ""
    }

    private var connectionName: String {
        switch device.connection {
        case "usb": "USB"
        case "network": "Wi-Fi"
        case "simulator", "emulator": "模拟器"
        case "snapshot": "已休眠的模拟器"
        default: device.connection
        }
    }

    private var guidance: String {
        switch device.state {
        case "probing":
            (device.error ?? "").isEmpty ? "正在识别设备…" : "识别设备时遇到问题，请查看详情。"
        case "untrusted", "unauthorized":
            device.platform == .android ? "解锁设备并允许 USB 调试。" : "解锁设备，在“信任此电脑”提示中轻点“信任”。"
        case "developerModeOff":
            "在设备的“设置 › 隐私与安全性”中开启开发者模式。"
        case "developerImageMissing":
            "请在 Mac 上检查开发者磁盘映像的安装进度。"
        case "wirelessPairingExpired":
            "无线配对已过期，用 USB 数据线连接一次即可恢复。"
        case "offline" where device.platform == .android:
            "设备离线，请重新连接并检查 USB 调试。"
        case "disconnected" where device.connection == "simulator" || device.connection == "emulator":
            "请在 Mac 上启动模拟器。"
        case "offline", "disconnected":
            "设备已断开，请重新连接到 Mac。"
        default:
            "请在 Mac 上检查设备状态。"
        }
    }
}

/// The trailing arrow of a row that opens something, the same on every row of the list.
private struct RowChevron: View {
    var body: some View {
        Image(systemName: "chevron.forward")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(MobileTheme.accent)
            .frame(width: 30, height: 30)
            .background(MobileTheme.accent.opacity(0.09), in: Circle())
            .accessibilityHidden(true)
    }
}

struct NoticeView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .frame(maxWidth: 500)
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
