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
        .navigationTitle(L("Devices"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selecting)
        .toolbar {
            if selecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allSelected ? L("Deselect All") : L("Select All")) {
                        selection = allSelected ? [] : selection + readyIDs.filter { !selection.contains($0) }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Cancel")) { setSelecting(false) }
                }
            } else if canSelectSeveral {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Select")) { setSelecting(true) }
                        .accessibilityHint(L("Choose several devices to show together"))
                }
            }
            if !selecting, connection.layout == .windows, connection.showsSeveral {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section(L("Show Together on Stage")) {
                            ForEach([RemoteLayoutChoice.primary, .grid]) { choice in
                                Button(choice.title, systemImage: choice.symbol) { connection.setLayout(choice) }
                            }
                        }
                    } label: {
                        Label(L("Stage"), systemImage: connection.stageStyle == .primary ? RemoteLayoutChoice.primary.symbol
                                                                                      : RemoteLayoutChoice.grid.symbol)
                    }
                    .accessibilityHint(L("Shows the devices in the floating window together"))
                }
            }
            if !selecting, connection.state == .connected, connection.devices.contains(where: \.isVirtual) {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingSimulators = true
                    } label: {
                        Label(L("Simulators"), systemImage: "play.rectangle.on.rectangle")
                    }
                    .accessibilityHint(L("Starts or opens simulators on the Mac"))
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
        let title = chosen.isEmpty ? L("Choose Devices to Show")
            : !connection.isShowing ? L("Open \(chosen.count) Devices")
            : added > 0 ? L("Add to Stage (\(added) New)") : L("Show Stage")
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
                    Label(L("Open in New Window"), systemImage: "macwindow.badge.plus")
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
                        Text(L("Connecting…"))
                    case .connected:
                        Image(systemName: connection.overUSB ? "cable.connector" : "network")
                            .accessibilityHidden(true)
                        Text(connection.overUSB ? L("Connected over USB") : L("Connected over the network"))
                    case .failed:
                        Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                        Text(L("Connection failed"))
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
                        Text(L("Continue Controlling"))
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
            .accessibilityLabel(L("Continue controlling \(device.name)"))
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
            Text(L("No Devices Yet")).font(.title3.bold())
            Text(L("Connect a phone or tablet to the Mac, or start a simulator on it. Devices appear here automatically."))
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
                Label(L("Reconnect"), systemImage: "arrow.clockwise")
            }
            Button(action: repair) {
                Label(L("Pair Again"), systemImage: "link")
            }
        } footer: {
            Text(L("Check that the Mac has remote access turned on. If the Mac removed this device, pair again."))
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
                            .accessibilityHint(shown ? L("Enlarges the screen in the floating window") : L("Opens the remote screen"))
                            .contextMenu {
                                Button(shown ? L("Enlarge") : L("Open"), systemImage: "play.rectangle") { open(device) }
                                if !shown && connection.isShowing && connection.canShowSeveral {
                                    Button(L("Add to Floating Window"), systemImage: "rectangle.stack.badge.plus") {
                                        connection.addToWindows(device)
                                    }
                                }
                                if shown {
                                    Button(L("Close Screen"), systemImage: "xmark.rectangle") { connection.stopShowing(device.id) }
                                }
                                if supportsMultipleWindows {
                                    Button(L("Open in New Window"), systemImage: "macwindow.badge.plus") { openInWindow([device.id]) }
                                }
                                if canSelectSeveral {
                                    Button(L("Select Several Devices…"), systemImage: "checkmark.circle") {
                                        setSelecting(true)
                                        selection = [device.id]
                                    }
                                }
                            }
                    }
                }
            } header: {
                Text(selecting ? L("Choose devices to show together") : L("Ready to Control (\(ready.count))"))
            }
        }
        if !startable.isEmpty && !selecting {
            Section {
                Button { showingSimulators = true } label: {
                    HStack(spacing: 12) {
                        HardwareIcon(symbol: "play.rectangle.on.rectangle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Start a Simulator")).font(.headline).foregroundStyle(Color(.label))
                            Text(connection.starting.isEmpty ? L("\(startable.count) simulators on the Mac are not running")
                                                             : L("Starting \(connection.starting.count) simulators…"))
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
            Section(L("Not Ready (\(others.count))")) {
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
                Text(L("Reading devices…"))
            }
            if delayed {
                Text(L("The Mac has not sent its device list yet. Check that PhoneUse on the Mac can see the devices."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button(L("Reconnect"), action: retry)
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
                Text(L("In Floating Window"))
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
        let parts = [systemVersion, connectionName, ThisDevice.isThis(device) ? L("This \(ThisDevice.name)") : "", screenSummary]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The device's own screen, as the Mac reads it while this client is connected.
    private var screenSummary: String {
        guard device.isReady else { return "" }
        if device.screenOff == true { return L("Screen off") }
        return device.locked == true ? L("Locked") : ""
    }

    private var connectionName: String {
        switch device.connection {
        case "usb": "USB"
        case "network": "Wi-Fi"
        case "simulator", "emulator": L("Simulator")
        case "snapshot": L("Hibernated simulator")
        default: device.connection
        }
    }

    private var guidance: String {
        switch device.state {
        case "probing":
            (device.error ?? "").isEmpty ? L("Identifying the device…") : L("The device could not be identified. See the details.")
        case "untrusted", "unauthorized":
            device.platform == .android ? L("Unlock the device and allow USB debugging.") : L("Unlock the device and tap Trust when it asks whether to trust this computer.")
        case "developerModeOff":
            L("On the device, turn on Developer Mode in Settings › Privacy & Security.")
        case "developerImageMissing":
            L("Check on the Mac how installing the developer disk image is going.")
        case "wirelessPairingExpired":
            L("Wi-Fi pairing has expired. Connect once with a USB cable to renew it.")
        case "offline" where device.platform == .android:
            L("The device is offline. Reconnect it and check USB debugging.")
        case "disconnected" where device.connection == "simulator" || device.connection == "emulator":
            L("Start the simulator on the Mac.")
        case "offline", "disconnected":
            L("The device is disconnected. Reconnect it to the Mac.")
        default:
            L("Check the device's status on the Mac.")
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
