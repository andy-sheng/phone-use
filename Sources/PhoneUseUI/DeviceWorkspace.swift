import PhoneUseKit
import SwiftUI
import UniformTypeIdentifiers

/// One tab of the workspace's side panel. Each app supplies its own tabs and their content.
public struct WorkspaceTab: Identifiable, Hashable, Sendable {
    public enum Placement: Sendable {
        case trailing
        /// Beside a portrait device and beneath a landscape one, where the stage has room to spare,
        /// so a wide panel such as a web inspector leaves the device as large as possible.
        case besideDevice
        /// Shown in its own window; choosing the tab brings that window forward.
        case window
    }

    public let placement: Placement
    public let id: String
    public let title: String
    public let systemImage: String

    public init(id: String, title: String, systemImage: String, placement: Placement = .trailing) {
        self.placement = placement
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

/// The shared device window: device sidebar, live screen with its controls, compact mode, and a
/// side panel whose tabs the app provides. Expects a `DeviceListModel` in the environment.
enum PlatformFilter: String {
    case all, apple, android
}

private let zoomSteps: [CGFloat] = [0.25, 0.33, 0.5, 0.67, 0.75, 1, 1.25, 1.5, 2, 3]

/// Closes the compact window's side panel, for a close button inside the panel.
public struct CompactPanelDismissAction {
    let action: @MainActor () -> Void

    @MainActor public func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry public var dismissCompactPanel = CompactPanelDismissAction(action: {})
    @Entry var deviceSidebarFooter: AnyView? = nil
}

extension View {
    /// Pins `content` beneath the workspace's device list, for status the app adds such as its
    /// remote connections. Content that draws nothing takes no room.
    public func deviceSidebarFooter(@ViewBuilder _ content: () -> some View) -> some View {
        environment(\.deviceSidebarFooter, AnyView(content()))
    }
}

public struct DeviceWorkspace<Panel: View, CompactPanel: View>: View {
    @EnvironmentObject private var model: DeviceListModel
    /// One screen per device on the stage; the selected device's drives the toolbar, controls
    /// and side panel.
    @StateObject private var screens = StageScreens()
    /// Where each group's devices sit on the stage.
    @StateObject private var canvases = StageCanvases()
    private let content: (ScreenModel, StageScreens, StageCanvas) -> DeviceWorkspaceContent<Panel, CompactPanel>

    /// - Parameters:
    ///   - title: the window title while no device is selected.
    ///   - allowsInput: false while something else drives the selected device, such as a task.
    ///   - badgedTabs: tab IDs that show an activity dot, as does the toolbar button of a hidden panel.
    ///   - panel: the side panel's content for the selected tab.
    ///   - compactPanel: the content of a translucent panel the compact window can show beside
    ///     the device. A close button in it can use `dismissCompactPanel` from the environment.
    public init(title: String, tabs: [WorkspaceTab], selectedTab: Binding<String>, showsPanel: Binding<Bool>,
                showPanelWindow: @escaping () -> Void = {}, allowsInput: Bool = true, badgedTabs: Set<String> = [],
                devicesWithPasscode: Set<String> = [], configurePasscode: ((DeviceSummary) -> Void)? = nil,
                unlockDevice: ((DeviceSummary) async throws -> DeviceUnlockResult)? = nil,
                browseSandbox: ((DeviceSummary) -> Void)? = nil,
                @ViewBuilder panel: @escaping (WorkspaceTab, ScreenModel) -> Panel,
                @ViewBuilder compactPanel: @escaping (ScreenModel) -> CompactPanel) {
        self.init(title: title, tabs: tabs, selectedTab: selectedTab, showsPanel: showsPanel,
                  showPanelWindow: showPanelWindow, allowsInput: allowsInput, badgedTabs: badgedTabs,
                  devicesWithPasscode: devicesWithPasscode, configurePasscode: configurePasscode,
                  unlockDevice: unlockDevice, browseSandbox: browseSandbox, panel: panel,
                  optionalCompactPanel: compactPanel)
    }

    fileprivate init(title: String, tabs: [WorkspaceTab], selectedTab: Binding<String>, showsPanel: Binding<Bool>,
                     showPanelWindow: @escaping () -> Void, allowsInput: Bool, badgedTabs: Set<String>,
                     devicesWithPasscode: Set<String>, configurePasscode: ((DeviceSummary) -> Void)?,
                     unlockDevice: ((DeviceSummary) async throws -> DeviceUnlockResult)?,
                     browseSandbox: ((DeviceSummary) -> Void)?,
                     panel: @escaping (WorkspaceTab, ScreenModel) -> Panel,
                     optionalCompactPanel compactPanel: ((ScreenModel) -> CompactPanel)?) {
        content = { screen, screens, canvas in
            DeviceWorkspaceContent(screen: screen, screens: screens, canvas: canvas, title: title, tabs: tabs,
                                   selectedTab: selectedTab, showsPanel: showsPanel,
                                   showPanelWindow: showPanelWindow, allowsInput: allowsInput,
                                   badgedTabs: badgedTabs, devicesWithPasscode: devicesWithPasscode,
                                   configurePasscode: configurePasscode, unlockDevice: unlockDevice,
                                   browseSandbox: browseSandbox, panel: panel, compactPanel: compactPanel)
        }
    }

    public var body: some View {
        content(screens.model(for: model.selection), screens, canvases.canvas(for: model.shownGroup, in: model))
    }
}

struct DeviceWorkspaceContent<Panel: View, CompactPanel: View>: View {
    @EnvironmentObject private var model: DeviceListModel
    /// The device in control: the toolbar, controls and side panel act on it.
    @ObservedObject private var screen: ScreenModel
    private let screens: StageScreens
    /// Shows the device in control by itself while a group is on the stage.
    @State private var showsAlone = false
    /// Where each of the shown group's devices sits on the stage.
    @ObservedObject private var canvas: StageCanvas
    /// Several devices ⌘-clicked in the sidebar, to be made into a group.
    @State private var picked: Set<DeviceSummary.ID> = []
    /// Briefly true once a click beside the rows cleared the list's selection, to restore it.
    @State private var lostHighlight = false
    @State private var groupEditor: DeviceGroupEditorRequest?
    @State private var deletingGroup: DeviceGroup?
    @State private var search = ""
    @AppStorage("sidebar.platformFilter") private var platformFilter: PlatformFilter = .all
    @AppStorage("sidebar.showsUnavailable") private var showsUnavailable = true
    @AppStorage("sidebar.showsHibernated") private var showsHibernated = true
    @State private var newSimulatorFamily: SimulatorCreationSheet.Family?
    @State private var showingPairing = false
    /// Screen points per view point, or nil to fit the window.
    @State private var zoom: CGFloat?
    @State private var fitScale: CGFloat = 1
    @State private var installation: AppInstallationRequest?
    @State private var showingLaunch = false
    @State private var bundleID = ""
    @State private var managementAvailability: (key: String, simulator: Bool, physical: Set<IOSDeviceManagement.Action>)?
    @State private var managementPrompt: DeviceManagementRequest?
    @State private var managingDevice: DeviceManagementRequest?
    @State private var managementError: String?
    @State private var managementTask: Task<Void, Never>?
    /// The last failed resumption of each hibernated simulator, shown on its stage.
    @State private var resumeErrors: [String: String] = [:]
    /// Shows only the device screen in a window fitted to it.
    @StateObject private var compactWindow = CompactWindowController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.deviceSidebarFooter) private var sidebarFooter
    private var isCompact: Bool { compactWindow.isCompact }

    private let showPanelWindow: () -> Void
    private let title: String
    private let tabs: [WorkspaceTab]
    @Binding private var selectedTab: String
    @Binding private var showsPanel: Bool
    private let allowsInput: Bool
    private let badgedTabs: Set<String>
    private let devicesWithPasscode: Set<String>
    private let configurePasscode: ((DeviceSummary) -> Void)?
    private let unlockDevice: ((DeviceSummary) async throws -> DeviceUnlockResult)?
    private let browseSandbox: ((DeviceSummary) -> Void)?
    private let panel: (WorkspaceTab, ScreenModel) -> Panel
    private let compactPanel: ((ScreenModel) -> CompactPanel)?

    fileprivate init(screen: ScreenModel, screens: StageScreens, canvas: StageCanvas, title: String, tabs: [WorkspaceTab],
                     selectedTab: Binding<String>, showsPanel: Binding<Bool>,
                     showPanelWindow: @escaping () -> Void, allowsInput: Bool, badgedTabs: Set<String>,
                     devicesWithPasscode: Set<String>, configurePasscode: ((DeviceSummary) -> Void)?,
                     unlockDevice: ((DeviceSummary) async throws -> DeviceUnlockResult)?,
                     browseSandbox: ((DeviceSummary) -> Void)?,
                     panel: @escaping (WorkspaceTab, ScreenModel) -> Panel,
                     compactPanel: ((ScreenModel) -> CompactPanel)?) {
        _screen = ObservedObject(wrappedValue: screen)
        self.screens = screens
        _canvas = ObservedObject(wrappedValue: canvas)
        self.showPanelWindow = showPanelWindow
        self.title = title
        self.tabs = tabs
        _selectedTab = selectedTab
        _showsPanel = showsPanel
        self.allowsInput = allowsInput
        self.badgedTabs = badgedTabs
        self.devicesWithPasscode = devicesWithPasscode
        self.configurePasscode = configurePasscode
        self.unlockDevice = unlockDevice
        self.browseSandbox = browseSandbox
        self.panel = panel
        self.compactPanel = compactPanel
    }

    private var liveStream: (any ScreenStream)? {
        guard let device = model.selectedDevice, device.isReady, screen.requestedDeviceID == device.id,
              screen.isShowingDevice(device.id) else { return nil }
        return screen.stream
    }

    private var showsDeviceFrame: Bool {
        guard let device = model.selectedDevice, !device.isHibernated else { return false }
        if liveStream != nil { return true }
        if isManagingSelection && managingDevice?.action.interruptsPreview == true { return false }
        return (device.isReady || device.canStartSimulator) && model.snapshotStage(for: device) == nil
    }

    private var canControl: Bool { liveStream != nil && allowsInput && !screen.isChangingGeometry && !isManagingSelection }
    private var isManagingSelection: Bool {
        model.selectedDevice.map(isManaging) ?? false
    }

    /// An emulator's identifier changes when it shuts down, also in the middle of an action.
    private func isManaging(_ device: DeviceSummary) -> Bool {
        managingDevice?.device.isSameDevice(as: device) == true
    }

    private var managementKey: String {
        guard let device = model.selectedDevice else { return "" }
        return "\(device.id)|\(device.connection)|\(device.state)|\(device.paired == true)"
    }

    /// The group's name while its devices show together, otherwise the device's.
    private var windowTitle: String {
        if showsGroup, let group = model.shownGroup { return group.name }
        return model.selectedDevice?.name ?? title
    }

    /// Which device of a group is in control, or the system, how the device is connected and,
    /// while the screen streams, its frame rate.
    private var windowSubtitle: String {
        if showsGroup, let group = model.shownGroup {
            return [L("\(group.deviceIDs.count) devices"), model.selectedDevice.map { L("Controlling \($0.name)") }]
                .compactMap { $0 }.joined(separator: " · ")
        }
        guard let device = model.selectedDevice else { return "" }
        let frameRate = liveStream == nil ? nil : screen.framesPerSecond.map { String(format: "%.0f fps", $0) }
        return [device.osDescription, device.connectionDescription, frameRate, model.shownGroup?.name]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var isFiltering: Bool { platformFilter != .all || !showsUnavailable || !showsHibernated }

    private func matching(_ devices: [DeviceSummary]) -> [DeviceSummary] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        return devices.filter { device in
            switch platformFilter {
            case .all: break
            case .apple: if device.isAndroid { return false }
            case .android: if !device.isAndroid { return false }
            }
            guard !needle.isEmpty else { return true }
            return device.name.lowercased().contains(needle)
                || (device.modelName?.lowercased().contains(needle) ?? false)
                || device.platformName.lowercased().contains(needle)
                || device.deviceIdentifier.lowercased().contains(needle)
        }
    }

    private var selectedPanel: WorkspaceTab? { tabs.first { $0.id == selectedTab } ?? tabs.first }
    /// A tab in a window of its own leaves nothing to show beside the device.
    private var isPanelShown: Bool { showsPanel && selectedPanel?.placement != .window }
    private var isPanelAtBottom: Bool { selectedPanel?.placement == .besideDevice && frameAspectRatio > 1 }

    private var frameAspectRatio: CGFloat {
        screen.frameAspectRatio(for: model.selectedDevice, live: liveStream != nil)
    }

    private var stagedDevices: [DeviceSummary] { model.stagedDevices }

    private enum StageMode {
        /// The device in control by itself.
        case single
        /// A group's devices placed freely in the full window.
        case canvas
        /// A group's devices side by side in the compact window.
        case row
    }

    /// Whether the group's devices show together, rather than one device by itself.
    private var showsGroup: Bool { model.shownGroup != nil && !showsAlone }
    private var showsRow: Bool { showsGroup && !stagedDevices.isEmpty }

    private var stageMode: StageMode {
        if isCompact { return showsRow ? .row : .single }
        return showsGroup ? .canvas : .single
    }

    /// Each staged device with its frame in its own points, so all show at one scale.
    private var stageTiles: [StageCanvasTile] {
        stagedDevices.map { device in
            let tileScreen = screens.model(for: device.id)
            let frame = screens.frameSizes[device.id]
                ?? tileScreen.naturalFrameSize(for: device, live: tileScreen.liveStream(for: device) != nil)
            return StageCanvasTile(id: device.id, frame: frame)
        }
    }

    /// The same devices in the compact window's row, laid out as the full window shows them.
    private var rowTiles: [StageCanvasTile] { canvas.row(stageTiles) }

    /// What the compact window fits around: the device in control, or the row of devices.
    private var compactFit: CompactFit {
        CompactFit(isRow: showsRow,
                   frameAspectRatio: showsRow ? StageRow<EmptyView>.aspectRatio(of: rowTiles.map(\.frame)) : frameAspectRatio)
    }

    private struct CompactFit: Equatable {
        var isRow: Bool
        var frameAspectRatio: CGFloat
    }

    private func frameStyle(for device: DeviceSummary?) -> DeviceFrameStyle {
        DeviceFrameStyle(device, showsInnerPanel: screen.showsInnerPanel, showsResizableScene: screen.showsResizableScene)
    }

    public var body: some View {
        DeviceWorkspaceView(isCompact: isCompact, isResizingWindow: compactWindow.isResizing,
                            compactSidePanelWidth: compactWindow.sidePanel.width,
                            showsPanel: isPanelShown && !isCompact,
                            panelAtBottom: isPanelAtBottom,
                            panelToggle: AnyView(panelToggle)) {
            sidebar
        } detail: {
            if isCompact { compactDetail } else { detail }
        } panel: {
            inspector
        }
        // The toolbar belongs to the whole split view, including while the sidebar collapses.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .toolbar(removing: isCompact ? .sidebarToggle : nil)
        .onChange(of: compactFit) { _, fit in
            compactWindow.showsRow = fit.isRow
            compactWindow.fit(frameAspectRatio: fit.frameAspectRatio, reduceMotion: reduceMotion)
        }
        .onAppear { compactWindow.supportsSidePanel = compactPanel != nil }
        .background {
            ForEach(stagedDevices) { device in
                StageScreenRunner(device: device, screen: screens.model(for: device.id),
                                  isActive: device.id == model.selection, screens: screens)
            }
        }
        .task {
            model.visibleScreens = screens
            defer { if model.visibleScreens === screens { model.visibleScreens = nil } }
            await model.run()
        }
        .onChange(of: tabs) { previous, current in
            if isCompact, previous.contains(where: { $0.placement == .window && $0.id == selectedTab }),
               current.contains(where: { $0.id == selectedTab && $0.placement != .window }) {
                setCompact(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: DeviceSession.didUnlockNotification)) { notification in
            if let id = notification.object as? String { screens.existingModel(for: id)?.didUnlock(deviceID: id) }
        }
        .task(id: managementKey) { await readManagementAvailability() }
        .onChange(of: model.selection) { _, _ in
            zoom = nil
        }
        .onChange(of: model.stage) { _, staged in
            // Adding a device shows it without connecting; its screen opens when asked, as with one device.
            screens.endPreviews(except: Set(staged))
            showsAlone = false
            picked = []
        }
        .onChange(of: model.shownGroupID) {
            showsAlone = false
            picked = []
        }
        .onChange(of: model.previewRequest, initial: true) { _, _ in
            if let device = model.consumePreviewRequest() {
                requestPreview(device)
            }
        }
        .sheet(isPresented: $showingPairing) { WirelessPairingSheet() }
        .sheet(item: $newSimulatorFamily) { family in
            SimulatorCreationSheet(family: family) { id in
                if platformFilter != .all { platformFilter = family == .android ? .android : .apple }
                search = ""
                model.selection = id
            }
        }
        .sheet(item: $groupEditor) { DeviceGroupEditor($0) }
        .confirmationDialog(L("Delete the group “\(deletingGroup?.name ?? "")”?"),
                            isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }),
                            presenting: deletingGroup) { group in
            Button(L("Delete Group"), role: .destructive) { model.deleteGroup(group.id) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L("This deletes only the group and its layout. The devices in it are not affected."))
        }
        .sheet(item: $installation) { AppInstallationSheet(request: $0) }
        .sheet(item: $managementPrompt) { request in
            DeviceManagementPrompt(request, snapshot: model.snapshot(for: request.device)) { performManagement(request, name: $0) }
        }
        .alert(L("Device Action Failed"), isPresented: Binding(get: { managementError != nil }, set: { if !$0 { managementError = nil } })) {
            Button(L("OK")) { managementError = nil }
        } message: {
            Text(managementError ?? "")
        }
        .onChange(of: allowsInput) { _, enabled in
            if !enabled { showingLaunch = false }
        }
    }

    // MARK: Sidebar

    /// A click shows one device or one group. ⌘- or ⇧-clicking devices only picks them, to make a group.
    private var sidebarSelection: Binding<Set<SidebarItem>> {
        Binding(get: {
            if lostHighlight { return [] }
            if picked.count > 1 { return Set(picked.map(SidebarItem.device)) }
            if let group = model.shownGroupID { return [.group(group)] }
            return Set(model.selection.map { [.device($0)] } ?? [])
        }, set: { items in
            switch SidebarChoice(items, replacing: sidebarSelection.wrappedValue) {
            case .show(let item):
                picked = []
                switch item {
                case .device(let id): model.showDevice(id)
                case .group(let id): model.showGroup(id)
                }
            case .pick(let devices): picked = devices
            case .nothing:
                // The window still shows the same, so its row is highlighted again.
                picked = []
                lostHighlight = true
            }
        })
    }

    /// The picked devices in the order the sidebar lists them.
    private var pickedInOrder: [DeviceSummary.ID] { model.devices.map(\.id).filter(picked.contains) }

    private var matchingGroups: [DeviceGroup] {
        let needle = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return model.groups }
        return model.groups.filter { group in
            group.name.lowercased().contains(needle)
                || model.listedDevices(group.deviceIDs).contains { $0.name.lowercased().contains(needle) }
        }
    }

    @ViewBuilder
    private var groupSection: some View {
        let groups = matchingGroups
        if !groups.isEmpty || search.isEmpty {
            Section {
                ForEach(groups) { group in
                    DeviceGroupRow(group: group, devices: model.listedDevices(group.deviceIDs))
                        .contextMenu {
                            Button(L("Edit Group…"), systemImage: "pencil") { groupEditor = DeviceGroupEditorRequest(group: group) }
                            Divider()
                            Button(L("Delete Group…"), systemImage: "trash", role: .destructive) { deletingGroup = group }
                        }
                }
                if groups.isEmpty {
                    Button { groupEditor = DeviceGroupEditorRequest() } label: {
                        Label(L("New Group…"), systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help(L("Put the screens of several devices in one view"))
                }
            } header: {
                HStack {
                    Text(L("Groups"))
                    Spacer()
                    if !groups.isEmpty {
                        Button { groupEditor = DeviceGroupEditorRequest() } label: {
                            Label(L("New Group"), systemImage: "plus").labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                        .help(L("New Group"))
                        // In line with the rows' trailing text.
                        .padding(.trailing, 12)
                    }
                }
            }
        }
    }

    /// Offers to make a group of the devices picked with ⌘-click.
    private var pickedBar: some View {
        HStack {
            Text(L("\(picked.count) devices selected"))
                .font(.callout.weight(.semibold))
            Spacer(minLength: 8)
            Button(L("New Group")) { model.createGroup(deviceIDs: pickedInOrder) }
                .help(L("Put the selected devices in one view"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            groupSection
            let available = matching(model.availableDevices)
            let unavailable = showsUnavailable ? matching(model.unavailableDevices) : []
            Section(L("Available")) {
                ForEach(available) { deviceRow($0) }
                if available.isEmpty {
                    Text(isFiltering || !search.isEmpty
                         ? L("No matching devices")
                         : L("Connect a device with USB, or use + to pair a nearby iPhone / iPad"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            let hibernated = showsHibernated ? matching(model.hibernatedDevices) : []
            if !hibernated.isEmpty {
                Section(L("Hibernated Simulators")) {
                    ForEach(hibernated) { deviceRow($0) }
                }
            }
            if !unavailable.isEmpty {
                Section(L("Unavailable")) {
                    ForEach(unavailable) { deviceRow($0) }
                }
            }
        }
        .onChange(of: lostHighlight) { lostHighlight = false }
        .searchable(text: $search, placement: .sidebar, prompt: L("Search"))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if picked.count > 1 { pickedBar }
                if let sidebarFooter { sidebarFooter }
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Button(L("Pair Nearby Device…")) { showingPairing = true }
                    Button(L("New Group…")) { groupEditor = DeviceGroupEditorRequest(deviceIDs: pickedInOrder) }
                    Section(L("Simulator")) {
                        ForEach(SimulatorCreationSheet.Family.allCases) { family in
                            Button(family.rawValue + "…", systemImage: family.icon) { newSimulatorFamily = family }
                                .disabled(!allowsInput)
                        }
                    }
                } label: {
                    Label(L("Add"), systemImage: "plus")
                }
                .menuIndicator(.hidden)
                .help(L("Pair a nearby device, make a group or create a simulator"))
                Menu {
                    Picker(L("Platform"), selection: $platformFilter) {
                        Text(L("All Devices")).tag(PlatformFilter.all)
                        Text(L("iPhone and iPad")).tag(PlatformFilter.apple)
                        Text("Android").tag(PlatformFilter.android)
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Toggle(L("Show Unavailable Devices"), isOn: $showsUnavailable)
                    if SimulatorSnapshots.isEnabled {
                        Toggle(L("Show Hibernated Simulators"), isOn: $showsHibernated)
                    }
                } label: {
                    Label(L("Filter"), systemImage: isFiltering
                          ? "line.3.horizontal.decrease.circle.fill"
                          : "line.3.horizontal.decrease.circle")
                }
                .menuIndicator(.hidden)
                .help(L("Filter devices"))
            }
        }
    }

    private func deviceRow(_ device: DeviceSummary) -> some View {
        let rowScreen = screens.existingModel(for: device.id)
        let previewRequested = rowScreen.map { $0.requestedDeviceID == device.id && $0.isShowingDevice(device.id) } ?? false
        let androidStatus = device.isAndroid ? AndroidSidebarStatus(
            device: device, connecting: previewRequested && (rowScreen?.isConnecting == true || rowScreen?.isReconnecting == true),
            failed: previewRequested && rowScreen?.connectionError != nil
        ) : nil
        let occupant = model.occupants[device.id]
        return DeviceRow(device: device, hasPasscode: devicesWithPasscode.contains(device.id), androidStatus: androidStatus,
                         snapshot: model.snapshot(for: device), occupant: occupant)
            .contextMenu {
                groupMenu(device)
                Divider()
                if occupant != nil, let release = model.releaseOccupant {
                    Button(L("Clear Activity Notice"), systemImage: "person.crop.circle.badge.xmark") { release(device.id) }
                    Divider()
                }
                if device.isHibernated {
                    snapshotMenu(device)
                } else {
                    if let configurePasscode {
                        Button(L("Set Unlock Passcode…"), systemImage: "key") { configurePasscode(device) }
                            .disabled(device.isAndroid && !device.isReady)
                    }
                    if canHibernate(device) {
                        managementItem(.hibernate, device: device, prompts: true)
                    }
                    if canRemoveSimulator(device) {
                        managementItem(.remove, device: device, prompts: true, destructive: true)
                    }
                }
            }
    }

    /// Puts the device, or every picked device when it is one of them, in a group.
    private func groupMenu(_ device: DeviceSummary) -> some View {
        let isPicked = picked.count > 1 && picked.contains(device.id)
        let ids = isPicked ? pickedInOrder : [device.id]
        return Menu(isPicked ? L("Add \(ids.count) Selected Devices to Group") : L("Add to Group"), systemImage: "ipad.and.iphone") {
            ForEach(model.groups) { group in
                Button(group.name) { model.addDevices(ids, toGroup: group.id) }
                    .disabled(ids.allSatisfy(group.deviceIDs.contains))
            }
            if !model.groups.isEmpty { Divider() }
            if isPicked {
                Button(L("New Group")) { model.createGroup(deviceIDs: ids) }
            } else {
                Button(L("New Group…")) { groupEditor = DeviceGroupEditorRequest(deviceIDs: ids) }
            }
        }
    }

    // MARK: Detail

    private var compactDetail: some View {
        let occupant = model.selectedDevice.flatMap { model.occupants[$0.id] }
        return CompactDeviceWorkspace(title: windowTitle, subtitle: windowSubtitle,
                                      occupant: occupant, sidePanelPlacement: compactWindow.sidePanel) {
            compactToggle
            pinToggle
            sidePanelToggle
            moreMenu.fixedSize()
        } stage: {
            measuredDeviceStage
        } controls: {
            if showsDeviceFrame {
                previewControls
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                    .padding(.bottom, CompactLayout.controlsBottomMargin)
            }
        } sidePanel: {
            if let compactPanel {
                compactPanel(screen)
                    .environment(\.dismissCompactPanel, CompactPanelDismissAction { [compactWindow, reduceMotion] in
                        compactWindow.setSidePanelVisible(false, reduceMotion: reduceMotion)
                    })
            }
        }
    }

    /// Shows or hides the translucent panel beside the device in the compact window.
    @ViewBuilder
    private var sidePanelToggle: some View {
        if compactPanel != nil {
            let placement = compactWindow.sidePanel
            Button {
                compactWindow.setSidePanelVisible(!placement.isVisible, reduceMotion: reduceMotion)
            } label: {
                Label(placement.isVisible ? L("Hide Side Panel") : L("Show Side Panel"),
                      systemImage: placement.isVisible && placement.edge == .leading ? "sidebar.left" : "sidebar.right")
            }
            .help(placement.isVisible ? L("Hide side panel (⌥⌘0)") : L("Show side panel (⌥⌘0)"))
            .keyboardShortcut("0", modifiers: [.command, .option])
        }
    }

    @ViewBuilder
    private var previewControls: some View {
        if liveStream != nil {
            controlBar
        } else {
            controlBar.hidden()
        }
    }

    private var measuredDeviceStage: some View {
        stageContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WindowStageReader { compactWindow.stage = $0 })
    }

    private var detail: some View {
        ZStack {
            Color.deviceStage
                .extendedUnderSidebar()
                .ignoresSafeArea()
            measuredDeviceStage
        }
        .background { stageShortcuts }
        // An inset rather than an overlay, so the banner never covers the device frame. Cards
        // on the equal-size stage show their own.
        .safeAreaInset(edge: .top, spacing: 0) {
            if stageMode == .single, let device = model.selectedDevice, let occupant = model.occupants[device.id] {
                OccupantBanner(occupant: occupant, release: model.releaseOccupant.map { release in { release(device.id) } })
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: model.selectedDevice.flatMap { model.occupants[$0.id]?.holderID })
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsDeviceFrame {
                previewControls
                    .padding(.top, 8)
                    .padding(.bottom, 16)
            }
        }
        .animation(.smooth(duration: 0.25), value: liveStream != nil)
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .toolbar { detailToolbar }
    }

    @ViewBuilder
    private var stageContent: some View {
        switch stageMode {
        case .single: deviceStage
        case .canvas: canvasStage
        case .row: rowStage
        }
    }

    /// A group's devices placed freely: tidy at one scale until the user drags or scales one.
    @ViewBuilder
    private var canvasStage: some View {
        if stagedDevices.isEmpty { emptyGroup } else { groupCanvas }
    }

    private var emptyGroup: some View {
        ContentUnavailableView {
            Label(model.stage.isEmpty ? L("No devices in this group yet") : L("The devices in this group were not found"), systemImage: "ipad.and.iphone")
        } description: {
            Text(model.stage.isEmpty ? L("Choose a few devices to put their screens in one view.") : L("They appear automatically once connected."))
        } actions: {
            Button(L("Edit Group…")) { groupEditor = DeviceGroupEditorRequest(group: model.shownGroup) }
                .glassButton()
        }
    }

    private var groupCanvas: some View {
        StageCanvasView(canvas: canvas, tiles: stageTiles, selection: model.selection,
                        activate: { model.selection = $0 }) { id, drag in
            if let device = stagedDevices.first(where: { $0.id == id }) {
                stageTile(device, style: .card, drag: drag)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
        .padding(.bottom, 4)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.stage)
        // Another group is another stage; its devices do not slide over from this one's places.
        .id(model.shownGroupID)
    }

    /// Several devices side by side in the compact window.
    private var rowStage: some View {
        StageRow(tiles: rowTiles, compactWindow: compactWindow) { id in
            if let device = stagedDevices.first(where: { $0.id == id }) {
                stageTile(device, style: .bare)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: model.stage)
    }

    private func stageTile(_ device: DeviceSummary, style: StageTile.Style, drag: StageCardDrag? = nil) -> some View {
        let tileScreen = screens.model(for: device.id)
        return StageTile(device: device, screen: tileScreen, style: style, isActive: device.id == model.selection,
                         allowsInput: allowsInput, occupant: model.occupants[device.id],
                         status: tileStatus(device, screen: tileScreen),
                         actions: StageTileActions(
                            activate: { model.selection = device.id },
                            enlarge: { showAlone(device) },
                            remove: { if let group = model.shownGroupID { model.removeDevice(device.id, fromGroup: group) } },
                            connect: { requestPreview(device) },
                            cancel: { tileScreen.cancelConnection() }),
                         drag: drag)
    }

    private func showAlone(_ device: DeviceSummary) {
        model.selection = device.id
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { showsAlone = true }
    }

    private func tidyStage() {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { canvas.tidy() }
    }

    /// What a tile shows instead of the device's frame, as the single stage does in full.
    private func tileStatus(_ device: DeviceSummary, screen tileScreen: ScreenModel) -> StageTileStatus? {
        if tileScreen.liveStream(for: device) != nil { return nil }
        if let stage = model.snapshotStage(for: device) { return .progress(stage.title) }
        if let request = managingDevice, isManaging(device),
           request.action.interruptsPreview || request.action == .resume {
            return .progress(request.action.title + "…")
        }
        if device.isHibernated {
            return StageTileStatus(systemImage: "moon.zzz", title: L("Hibernated"), detail: resumeErrors[device.id],
                                   action: (L("Resume"), { performManagement(DeviceManagementRequest(action: .resume, device: device)) }))
        }
        if device.isReady || device.canStartSimulator { return nil }
        return StageTileStatus(systemImage: "exclamationmark.circle", title: L("Device not ready"),
                               action: (L("View"), { showAlone(device) }))
    }

    /// Moves control among several devices, or which one shows alone.
    private var stageShortcuts: some View {
        ZStack {
            Button(L("Control Next Device")) { model.cycleControl(by: 1) }
                .keyboardShortcut(.tab, modifiers: .control)
            Button(L("Control Previous Device")) { model.cycleControl(by: -1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
        }
        .disabled(stagedDevices.count < 2)
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var deviceStage: some View {
        if let device = model.selectedDevice {
            if device.isHibernated {
                SnapshotStandbyView(device: device, snapshot: model.snapshot(for: device),
                                    stage: model.snapshotStage(for: device),
                                    isResuming: managingDevice?.device.id == device.id && managingDevice?.action == .resume,
                                    error: resumeErrors[device.id], allowsInput: allowsInput && managingDevice == nil,
                                    resume: { performManagement(DeviceManagementRequest(action: .resume, device: device)) },
                                    cancel: { managementTask?.cancel() })
            } else if showsDeviceFrame {
                DeviceScreenView(screen: screen, stream: liveStream, allowsInput: allowsInput,
                                 frameStyle: frameStyle(for: device), buttons: device.buttons, zoom: zoom,
                                 onFitScale: { fitScale = $0 }, isCompact: isCompact,
                                 compactWindow: isCompact ? compactWindow : nil) {
                    DeviceStandbyView(device: device,
                                      isConnecting: screen.isShowingDevice(device.id) && screen.isConnecting,
                                      status: screen.isShowingDevice(device.id) ? screen.status : nil,
                                      error: screen.isShowingDevice(device.id) ? screen.connectionError : nil,
                                      connect: { requestPreview(device) },
                                      cancel: { screen.cancelConnection() })
                }
            } else if let stage = model.snapshotStage(for: device) {
                // Hibernating, possibly at an MCP client's request.
                ProgressView(stage.title)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let request = managingDevice, isManaging(device), request.action.interruptsPreview {
                ProgressView(request.action.title)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DeviceSetupView(device: device, pairWirelessly: { showingPairing = true })
                    .padding(isCompact ? 16 : 24)
            }
        } else {
            placeholder
        }
    }

    @ToolbarContentBuilder
    private var detailToolbar: some ToolbarContent {
        if !isCompact && model.shownGroup != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                if showsAlone {
                    Button {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) { showsAlone = false }
                    } label: {
                        Label(L("Show All \(stagedDevices.count)"), systemImage: "rectangle.grid.2x2")
                            .labelStyle(.titleAndIcon)
                    }
                    .help(L("Back to all \(stagedDevices.count) devices (Esc)"))
                    .keyboardShortcut(.escape, modifiers: [])
                } else {
                    if !unconnectedDevices.isEmpty {
                        Button { unconnectedDevices.forEach(requestPreview) } label: {
                            Label(L("Connect All"), systemImage: "play.fill")
                                .labelStyle(.titleAndIcon)
                        }
                        .help(L("Connect every ready device in the group and load its screen"))
                    }
                    Button { groupEditor = DeviceGroupEditorRequest(group: model.shownGroup) } label: {
                        Label(L("Edit Group"), systemImage: "pencil")
                    }
                    .help(L("Change the group's name and devices"))
                    Button(action: tidyStage) {
                        Label(L("Tidy Layout"), systemImage: "rectangle.3.group")
                            .labelStyle(.titleAndIcon)
                    }
                    .help(L("Rearrange for the number of devices, all at one scale (⌘0)"))
                }
            }

            groupSpacer
        }

        if !isCompact {
            ToolbarItemGroup(placement: .primaryAction) {
                let onCanvas = stageMode == .canvas
                Group {
                    Button(action: zoomOut) { Label(L("Zoom Out"), systemImage: "minus.magnifyingglass") }
                        .help(onCanvas ? L("Zoom out the controlled device (⌘-)") : L("Zoom out (⌘-)"))
                        .keyboardShortcut("-", modifiers: .command)
                    Button(action: fitToWindow) {
                        Label(onCanvas ? L("Tidy Layout") : L("Fit Window"), systemImage: "arrow.up.left.and.down.right.magnifyingglass")
                    }
                    .help(onCanvas ? L("Tidy layout (⌘0)") : L("Fit window (⌘0)"))
                    .keyboardShortcut("0", modifiers: .command)
                    Button(action: showActualSize) { Label(L("Actual Size"), systemImage: "1.magnifyingglass") }
                        .help(onCanvas ? L("Show the controlled device at actual size (⌘1)") : L("Actual size (⌘1)"))
                        .keyboardShortcut("1", modifiers: .command)
                    Button(action: zoomIn) { Label(L("Zoom In"), systemImage: "plus.magnifyingglass") }
                        .help(onCanvas ? L("Zoom in the controlled device (⌘+)") : L("Zoom in (⌘+)"))
                        .keyboardShortcut("=", modifiers: .command)
                }
                .disabled(!onCanvas && liveStream == nil)
            }

            groupSpacer
        }

        ToolbarItem(placement: .primaryAction) { moreMenu }

        groupSpacer

        ToolbarItemGroup(placement: .primaryAction) {
            compactToggle
            pinToggle
        }
    }

    private var compactToggle: some View {
        Button { setCompact(!isCompact) } label: {
            if isCompact {
                Label(L("Show Full Window"), systemImage: "arrow.up.left.and.arrow.down.right")
            } else {
                Label(L("Show Screen Only"), systemImage: "arrow.down.right.and.arrow.up.left")
            }
        }
        .help(isCompact ? L("Show the full window (⇧⌘M)") : L("Show only the device screen (⇧⌘M)"))
        .keyboardShortcut("m", modifiers: [.command, .shift])
        .disabled(!isCompact && model.selectedDevice == nil)
    }

    /// Keeps the window in front of other apps' windows. It is separate from the compact window:
    /// pinning neither shrinks the window nor leaves it when the window expands.
    private var pinToggle: some View {
        Button {
            compactWindow.togglePin()
        } label: {
            Label(compactWindow.isPinned ? L("Unpin Window") : L("Pin Window on Top"),
                  systemImage: compactWindow.isPinned ? "pin.fill" : "pin")
        }
        .help(compactWindow.isPinned ? L("Unpin Window") : L("Keep the window in front of other windows"))
    }

    /// Less frequent device actions, shared by the full and compact toolbars.
    private var moreMenu: some View {
        Menu {
            if let device = model.selectedDevice, device.isHibernated {
                snapshotMenu(device)
            } else if let device = model.selectedDevice {
                Menu(L("Install App"), systemImage: "square.and.arrow.down") {
                    Button(L("Install from File…")) { choosePackage(for: device) }
                    Button(L("Install from Link…")) { installation = AppInstallationRequest(device: device, file: nil) }
                }
                .disabled(!device.isReady || !allowsInput || isManagingSelection)
                Divider()
                if device.isAndroid {
                    androidMenu(device)
                    launchMenuItem
                    Divider()
                    Button(L("Reconnect Screen")) { Task { await screen.reconnect() } }
                        .disabled(!canControl || screen.isReconnecting)
                    Button(L("Disconnect")) { screen.cancelConnection() }.disabled(liveStream == nil)
                } else if device.isSimulator {
                    simulatorMenu(device)
                    Divider()
                    launchMenuItem
                } else {
                    physicalDeviceMenu(device)
                    Divider()
                    launchMenuItem
                }
            }
        } label: {
            Label(L("More"), systemImage: "ellipsis")
        }
        .menuIndicator(.hidden)
        .help(L("More device actions"))
        .disabled(model.selectedDevice == nil)
        .popover(isPresented: $showingLaunch, arrowEdge: .bottom) { launchPopover }
    }

    private func choosePackage(for device: DeviceSummary) {
        let panel = NSOpenPanel()
        panel.prompt = L("Install")
        panel.message = L("Install on \(device.name) · \(device.appPackageDescription)")
        panel.allowedContentTypes = [device.isSimulator ? .applicationBundle : UTType(filenameExtension: device.appPackageExtension)!]
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let file = panel.url {
            installation = AppInstallationRequest(device: device, file: file)
        }
    }

    private var launchMenuItem: some View {
        Button(L("Launch App…")) { showingLaunch = true }.disabled(!canControl)
    }

    @ViewBuilder
    private func simulatorMenu(_ device: DeviceSummary) -> some View {
        if managementAvailability?.key == managementKey && managementAvailability?.simulator == true {
            if device.canStartSimulator {
                previewMenuItem(device, title: L("Start Simulator"))
            } else if device.isReady {
                managementItem(.shutDown, device: device)
                Divider()
                managementItem(.restart, device: device)
            }
            if canRemoveSimulator(device) {
                Divider()
                managementItem(.showInFinder, device: device)
                managementItem(.rename, device: device, prompts: true)
                if canHibernate(device) {
                    Divider()
                    managementItem(.hibernate, device: device, prompts: true)
                }
                Divider()
                managementItem(.erase, device: device, prompts: true, destructive: true)
                Divider()
                managementItem(.remove, device: device, prompts: true, destructive: true)
            }
        }
        if device.isReady {
            Divider()
            previewMenuItem(device)
        }
    }

    /// The counterparts of the simulator and Xcode device actions, through adb.
    @ViewBuilder
    private func androidMenu(_ device: DeviceSummary) -> some View {
        let actions = AndroidDeviceManagement.availableActions(for: device)
        if actions.contains(.start) { previewMenuItem(device, title: L("Start Simulator")) }
        if actions.contains(.shutDown) { managementItem(.shutDown, device: device) }
        if actions.contains(.restart) { managementItem(.restart, device: device, prompts: true) }
        if !actions.isEmpty { Divider() }
        if actions.contains(.showInFinder) { managementItem(.showInFinder, device: device) }
        if actions.contains(.rename) { managementItem(.rename, device: device, prompts: true) }
        if let browseSandbox {
            Button(L("App Sandbox…"), systemImage: "folder") { browseSandbox(device) }
                .disabled(!device.isReady)
        }
        if actions.contains(.collectBugReport) {
            Divider()
            managementItem(.collectBugReport, device: device, ellipsis: true)
        }
        if actions.contains(.erase) {
            Divider()
            managementItem(.erase, device: device, prompts: true, destructive: true)
        }
        if actions.contains(.remove) {
            Divider()
            managementItem(.remove, device: device, prompts: true, destructive: true)
        }
        Divider()
    }

    @ViewBuilder
    private func physicalDeviceMenu(_ device: DeviceSummary) -> some View {
        let actions = managementAvailability?.key == managementKey ? managementAvailability?.physical ?? [] : []
        let carPlay = device.isReady && device.isWired && !device.isPad && carPlayURL != nil
        if device.isReady { previewMenuItem(device) }
        if actions.contains(.restart) {
            Divider()
            managementItem(.restart, device: device, prompts: true)
        }
        if !actions.isDisjoint(with: [.showInFinder, .rename]) || (actions.contains(.browseSandbox) && browseSandbox != nil) {
            Divider()
            if actions.contains(.showInFinder) { managementItem(.showInFinder, device: device) }
            if actions.contains(.rename) { managementItem(.rename, device: device, prompts: true) }
            if actions.contains(.browseSandbox), let browseSandbox {
                Button(L("App Sandbox…"), systemImage: "folder") { browseSandbox(device) }
                    .disabled(isManagingSelection)
            }
        }
        if carPlay || actions.contains(.collectSysdiagnose) {
            Divider()
            if carPlay { managementItem(.carPlay, device: device) }
            if actions.contains(.collectSysdiagnose) { managementItem(.collectSysdiagnose, device: device, ellipsis: true) }
        }
        if actions.contains(.unpair) {
            Divider()
            managementItem(.unpair, device: device, prompts: true, destructive: true)
        }
    }

    private func previewMenuItem(_ device: DeviceSummary, title: String = L("View Screen")) -> some View {
        let isRequested = screen.requestedDeviceID == device.id && (liveStream != nil || screen.isConnecting)
        return Button(isRequested ? L("Stop Screen Sharing") : title) {
            if isRequested { screen.cancelConnection() } else { requestPreview(device) }
        }
        .disabled(isManagingSelection)
    }

    /// The group's devices that could show their screen but wait to be connected.
    private var unconnectedDevices: [DeviceSummary] {
        stagedDevices.filter { $0.isReady && !screens.requested.contains($0.id) }
    }

    private func requestPreview(_ device: DeviceSummary) {
        guard !isManaging(device) else { return }
        screens.model(for: device.id).requestConnection(to: device)
    }

    private func canRemoveSimulator(_ device: DeviceSummary) -> Bool {
        device.isAndroid ? AndroidDeviceManagement.availableActions(for: device).contains(.remove)
            : device.isSimulator && ["Booted", "Shutdown"].contains(device.simulatorState)
    }

    private func canHibernate(_ device: DeviceSummary) -> Bool {
        SimulatorSnapshots.isEnabled && device.isSimulator && canRemoveSimulator(device)
    }

    /// Actions on a hibernated simulator, shared by its row and the toolbar.
    @ViewBuilder
    private func snapshotMenu(_ device: DeviceSummary) -> some View {
        managementItem(.resume, device: device)
        Divider()
        managementItem(.showInFinder, device: device)
        managementItem(.rename, device: device, prompts: true)
        Divider()
        managementItem(.deleteSnapshot, device: device, prompts: true, destructive: true)
    }

    private func managementItem(_ action: DeviceManagementAction, device: DeviceSummary,
                                prompts: Bool = false, destructive: Bool = false, ellipsis: Bool = false) -> some View {
        Button(action.title + (prompts || ellipsis ? "…" : ""), role: destructive ? .destructive : nil) {
            let request = DeviceManagementRequest(action: action, device: device)
            if prompts { managementPrompt = request } else { performManagement(request) }
        }
        .disabled(!allowsInput || managingDevice != nil || screen.isConnecting
                  || model.snapshotStage(for: device) != nil || model.snapshot(for: device)?.isBusy == true)
    }

    private func readManagementAvailability() async {
        guard let device = model.selectedDevice, !device.isAndroid, !device.isHibernated else { return }
        let key = managementKey
        let simulator = device.isSimulator ? await SimulatorLifecycle.isAvailable(for: device) : false
        let physical = device.isSimulator ? [] : await IOSDeviceManagement.availableActions(for: device)
        guard !Task.isCancelled else { return }
        managementAvailability = (key, simulator, physical)
    }

    private var carPlayURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.CarPlaySimulator")
    }

    private func performManagement(_ request: DeviceManagementRequest, name: String = "") {
        guard allowsInput, managingDevice == nil,
              let device = model.devices.first(where: { $0.isSameDevice(as: request.device) }) else { return }
        // A sidebar context menu can target a row without changing the current selection.
        if request.action == .remove {
            guard canRemoveSimulator(device) else { return }
        } else if request.action == .hibernate {
            guard canHibernate(device) else { return }
        } else if !device.isHibernated && device.id != model.selection { return }
        managingDevice = request
        if request.action == .resume { resumeErrors[device.id] = nil }
        managementTask = Task {
            defer {
                managingDevice = nil
                managementTask = nil
            }
            if request.action.interruptsPreview {
                if let deviceScreen = screens.existingModel(for: device.id), deviceScreen.requestedDeviceID == device.id {
                    deviceScreen.cancelConnection()
                }
                await ScreenFeedCenter.shared.terminate(deviceID: device.id)
                await DeviceHub.shared.closeSession(for: device.id)
            }
            do {
                switch request.action {
                case .shutDown:
                    if device.isAndroid { try await AndroidDeviceManagement.shutDown(device) }
                    else { try await SimulatorLifecycle.shutDown(device) }
                case .restart:
                    if device.isAndroid { try await AndroidDeviceManagement.restart(device) }
                    else if device.isSimulator { try await SimulatorLifecycle.restart(device) }
                    else { try await IOSDeviceManagement.restart(device) }
                case .showInFinder:
                    let folder: URL
                    if device.isHibernated {
                        guard let snapshot = SimulatorSnapshots.snapshot(for: device) else { throw DeviceHubError.deviceNotFound(device.udid) }
                        folder = snapshot.directory
                    } else if device.isAndroid {
                        folder = try await AndroidDeviceManagement.directory(for: device)
                    } else {
                        folder = try await device.isSimulator ? SimulatorLifecycle.directory(for: device)
                            : IOSDeviceManagement.directory(for: device)
                    }
                    guard NSWorkspace.shared.open(folder) else {
                        throw DeviceHubError.serviceFailed(L("Cannot open the device folder in Finder."))
                    }
                case .rename:
                    if device.isHibernated { try await SimulatorSnapshots.rename(device, to: name) }
                    else if device.isAndroid { try await AndroidEmulatorLifecycle.rename(device, to: name) }
                    else if device.isSimulator { try await SimulatorLifecycle.rename(device, to: name) }
                    else { try await IOSDeviceManagement.rename(device, to: name) }
                case .erase:
                    if device.isAndroid { try await AndroidEmulatorLifecycle.erase(device) }
                    else { try await SimulatorLifecycle.erase(device) }
                case .hibernate:
                    let result = try await SimulatorSnapshots.hibernate(device, name: name)
                    model.didRemoveSimulator(device.id, replacement: result.snapshot.deviceID)
                case .resume:
                    let wasStaged = model.stage.contains(device.id)
                    let result = try await SimulatorSnapshots.resume(device)
                    model.refreshSnapshots()
                    model.replaceDevice(device.id, with: result.device)
                    if wasStaged || model.selection == nil {
                        if let resumed = await model.select(result.device) { requestPreview(resumed) }
                    }
                case .deleteSnapshot:
                    try await SimulatorSnapshots.delete(device)
                    model.didRemoveSimulator(device.id)
                case .remove:
                    if device.isAndroid { try await AndroidEmulatorLifecycle.remove(device) }
                    else { try await SimulatorLifecycle.remove(device) }
                    model.didRemoveSimulator((model.devices.first { $0.isSameDevice(as: device) } ?? device).id)
                case .unpair:
                    try await IOSDeviceManagement.unpairFromXcode(device)
                    await readManagementAvailability()
                case .collectSysdiagnose:
                    let panel = NSOpenPanel()
                    panel.title = L("Choose where to save the sysdiagnose")
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if await panel.begin() == .OK, let folder = panel.url {
                        try await IOSDeviceManagement.collectSysdiagnose(device, in: folder)
                        NSWorkspace.shared.open(folder)
                    }
                case .collectBugReport:
                    let panel = NSOpenPanel()
                    panel.title = L("Choose where to save the bug report")
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if await panel.begin() == .OK, let folder = panel.url {
                        let report = try await AndroidDeviceManagement.collectBugReport(device, in: folder)
                        NSWorkspace.shared.activateFileViewerSelecting([report])
                    }
                case .carPlay:
                    guard let carPlayURL else { throw DeviceHubError.capabilityUnavailable(L("CarPlay Simulator")) }
                    _ = try await NSWorkspace.shared.openApplication(at: carPlayURL, configuration: .init())
                }
            } catch is CancellationError {
                model.refreshSnapshots()
            } catch {
                model.refreshSnapshots()
                if request.action == .resume { resumeErrors[device.id] = "\(error)" }
                else { managementError = "\(request.action.title) · \(device.name)\n\(error)" }
            }
        }
    }

    private func setCompact(_ compact: Bool) {
        showingLaunch = false
        let fit = compactFit
        compactWindow.showsRow = compact && fit.isRow
        compactWindow.setCompact(compact, frameAspectRatio: compact ? fit.frameAspectRatio : frameAspectRatio,
                                 reduceMotion: reduceMotion)
    }

    /// Keep each group of related controls together when the window gets narrow.
    private var controlBar: some View {
        let isAndroid = model.selectedDevice?.isAndroid ?? false
        return DeviceControlBarLayout(spacing: isCompact ? 6 : 10) {
            if stageMode == .canvas {
                controlTargetMenu
            }
            HStack(spacing: 2) {
                Group {
                    if isAndroid {
                        ControlBarButton(L("Back"), systemImage: "chevron.backward") { screen.press(.back) }
                    }
                    ControlBarButton(L("Home (⇧⌘H)"), systemImage: isAndroid ? "circle" : "circle.grid.3x3.fill") {
                        screen.press(.home)
                    }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    if isAndroid {
                        ControlBarButton(L("Recent apps"), systemImage: "square.on.square") { screen.press(.appSwitch) }
                    }
                }
                .disabled(!canControl)
                ControlBarButton(L("Save screenshot to the Desktop (⌘S)"), systemImage: "camera.viewfinder") { screen.saveScreenshot() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(liveStream == nil || screen.isChangingGeometry)
                ControlBarButton(recordingHelp, systemImage: screen.isRecording ? "stop.circle.fill" : "record.circle") {
                    screen.toggleRecording()
                }
                .foregroundStyle(screen.isRecording ? Color.red : Color.primary)
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(screen.isChangingGeometry || (!screen.isRecording && (liveStream == nil || !screen.canRecord)))
            }
            .padding(4)
            .glassCapsule()
            Group {
                if let device = model.selectedDevice, PreviewLockButton(screen.observedLockState(for: device.id)) == .lock {
                    // Unlocking is offered only for a screen known to be locked.
                    hardwareControls(L("Lock screen"), "lock", false) { screen.press(.lock) }
                } else if let unlockDevice, let device = model.selectedDevice {
                    PreviewUnlockControl(unlock: { try await unlockDevice(device) },
                                         configure: configurePasscode.map { edit in { edit(device) } },
                                         showMessage: screen.show) { busy, action in
                        hardwareControls(L("Unlock"), "lock.open", busy, action)
                    }
                    .id(device.id)
                } else if unlockDevice != nil {
                    hardwareControls(L("Unlock"), "lock.open", true) {}
                } else {
                    hardwareControls(L("Lock screen"), "lock", false) { screen.press(.lock) }
                }
            }
            .disabled(!canControl)
            .padding(4)
            .glassCapsule()
            if screen.canTurnOffDisplay {
                // The phone's own panel goes dark while the preview and its input carry on.
                ControlBarButton(screen.isDisplayPanelOff ? L("Turn on the phone's screen") : L("Turn off the phone's screen (mirroring continues)"),
                                 systemImage: "iphone.slash") {
                    screen.setDisplayPanelOff(!screen.isDisplayPanelOff)
                }
                .foregroundStyle(screen.isDisplayPanelOff ? Color.accentColor : Color.primary)
                .accessibilityIdentifier("device.displayPanel")
                // A sleeping display has nothing to turn off; waking it lights the panel anyway.
                .disabled(!canControl || screen.isChangingDisplayPanel || screen.isScreenOff)
                .padding(4)
                .glassCapsule()
            }
            if screen.canRotate {
                ControlBarButton(screen.canFold ? L("Rotate right 90°") : L("Rotate left 90°"),
                                 assetImage: screen.canFold ? "DeviceRotateRight" : "DeviceRotateLeft") {
                    screen.rotate(primaryRotationDirection)
                }
                .accessibilityIdentifier("device.rotate.\(primaryRotationDirection.rawValue)")
                .contextMenu { rotationMenu }
                // A resizable scene has no device orientation of its own.
                .disabled(!canControl || screen.showsResizableScene)
                .padding(4)
                .glassCapsule()
            }
            if screen.canFold {
                HStack(spacing: 2) {
                    postureButton(.closed, title: L("Folded"), icon: "DuoClosed")
                    postureButton(.partiallyOpen, title: L("Half open"), icon: "DuoHalfOpen")
                    postureButton(.openFlat, title: L("Unfolded"), icon: "DuoOpen")
                }
                .disabled(!canControl || screen.showsResizableScene)
                .padding(4)
                .glassCapsule()
            }
            if screen.canResizeScreen {
                ScreenSizeControl(screen: screen, isAndroid: isAndroid)
                    .disabled(!canControl)
                    .padding(4)
                    .glassCapsule()
            }
        }
    }

    /// Names the device the controls act on among several, and moves control to another.
    private var controlTargetMenu: some View {
        Menu {
            ForEach(stagedDevices) { device in
                Toggle(device.name, isOn: Binding(get: { model.selection == device.id },
                                                  set: { if $0 { model.selection = device.id } }))
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                Text(model.selectedDevice?.name ?? "")
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 12)
        .frame(height: 40)
        .glassCapsule()
        .help(L("The control bar acts on this device; switch devices (⌃Tab)"))
    }

    private func hardwareControls(_ title: String, _ icon: String, _ busy: Bool,
                                  _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 2) {
            ControlBarButton(title, systemImage: icon, action: action)
                .disabled(busy)
            ControlBarButton(L("Volume down"), systemImage: "speaker.wave.1") { screen.press(.volumeDown) }
            ControlBarButton(L("Volume up"), systemImage: "speaker.wave.3") { screen.press(.volumeUp) }
            moreButtonsMenu
        }
    }

    /// The buttons that are pressed only now and then, as far as this model has them.
    @ViewBuilder
    private var moreButtonsMenu: some View {
        let items = (model.selectedDevice?.buttons ?? []).compactMap { button in button.menuSymbol.map { (button, $0) } }
        if !items.isEmpty {
            Menu {
                ForEach(items, id: \.0) { button, symbol in
                    Button(button.title, systemImage: symbol) { screen.press(button) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 36, height: 32)
                    .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L("More buttons"))
            .accessibilityLabel(L("More buttons"))
            .accessibilityIdentifier("device.moreButtons")
        }
    }

    // Match DeviceHub: Duo exposes Rotate Right, while other simulators expose Rotate Left.
    private var primaryRotationDirection: DeviceRotationDirection { screen.canFold ? .right : .left }

    private var rotationMenu: some View {
        let directions: [DeviceRotationDirection] = screen.canFold ? [.right, .left] : [.left, .right]
        return ForEach(directions, id: \.rawValue) { direction in
            Button {
                screen.rotate(direction)
            } label: {
                Label {
                    Text(direction == .right ? L("Rotate right 90°") : L("Rotate left 90°"))
                } icon: {
                    Image(direction == .right ? "DeviceRotateRight" : "DeviceRotateLeft", bundle: .module)
                }
            }
        }
    }

    private func postureButton(_ posture: SimulatorPosture, title: String, icon: String) -> some View {
        ControlBarButton(title, assetImage: icon) { screen.setPosture(posture) }
            .foregroundStyle(screen.posture == posture ? Color.accentColor : Color.primary)
            .accessibilityIdentifier("device.posture.\(posture.rawValue)")
    }

    private var recordingHelp: String {
        if screen.isRecording { return L("Stop recording and save to the Desktop (⇧⌘R)") }
        return screen.canRecord ? L("Record screen (⇧⌘R)") : L("This connection does not support recording")
    }

    /// Separates toolbar groups into their own glass capsules on macOS 26.
    @ToolbarContentBuilder
    private var groupSpacer: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
    }

    private var launchPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("Launch App")).font(.headline)
            TextField(screen.isAndroid ? L("Package name, e.g. com.android.settings") : L("Bundle identifier, e.g. com.apple.Preferences"), text: $bundleID)
                .textFieldStyle(.roundedBorder)
                .frame(width: 300)
                .onSubmit(launch)
            HStack {
                Spacer()
                Button(L("Launch"), action: launch)
                    .glassButton(prominent: true)
                    .disabled(bundleID.trimmingCharacters(in: .whitespaces).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func launch() {
        guard canControl else { return }
        screen.launchApp(bundleID: bundleID.trimmingCharacters(in: .whitespaces))
        showingLaunch = false
    }

    /// On a stage of several devices the zoom buttons scale the device in control.
    private func zoomIn() {
        if stageMode == .canvas {
            if let id = model.selection { withAnimation(.smooth(duration: 0.2)) { canvas.scale(id, by: 1.25) } }
            return
        }
        let current = zoom ?? fitScale
        zoom = zoomSteps.first { $0 > current * 1.01 } ?? zoomSteps.last
    }

    private func zoomOut() {
        if stageMode == .canvas {
            if let id = model.selection { withAnimation(.smooth(duration: 0.2)) { canvas.scale(id, by: 1 / 1.25) } }
            return
        }
        let current = zoom ?? fitScale
        zoom = zoomSteps.last { $0 < current * 0.99 } ?? zoomSteps.first
    }

    private func fitToWindow() {
        if stageMode == .canvas { tidyStage() } else { zoom = nil }
    }

    private func showActualSize() {
        if stageMode == .canvas {
            if let id = model.selection { withAnimation(.smooth(duration: 0.2)) { canvas.showActualSize(id) } }
        } else {
            zoom = 1
        }
    }

    private var placeholder: some View {
        VStack(spacing: 14) {
            if screen.status != nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "iphone")
                    .font(.system(size: 52, weight: .ultraLight))
                    .foregroundStyle(.tertiary)
            }
            Text(L("No Device"))
                .font(.title3.weight(.semibold))
            Text(screen.status ?? model.errorMessage ?? L("Connect a device with USB, or use + in the sidebar to pair an iPhone / iPad over Wi-Fi."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(32)
        .glassCard(cornerRadius: 28)
    }

    // MARK: Inspector

    private var inspector: some View {
        // Keep one panel child while switching tabs, so the panel does not animate in again
        // with each page's view identity.
        VStack(spacing: 0) {
            if let tab = selectedPanel {
                WorkspaceTabBar(tabs: tabs, selection: tab.id, badgedTabs: badgedTabs,
                                maxWidth: isPanelAtBottom ? 640 : .infinity, select: selectTab)
                // A page shorter than the panel must not draw the tabs away from the top.
                panel(tab, screen)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func selectTab(_ tab: WorkspaceTab) {
        if tab.placement == .window { return showPanelWindow() }
        selectedTab = tab.id
        withAnimation(.smooth(duration: 0.25)) { showsPanel = true }
    }

    /// Shows the panel on the tab used last, or hides it. The tabs themselves are in the panel.
    private var panelToggle: some View {
        TitlebarButton(title: isPanelShown ? L("Hide Side Panel") : L("Show Side Panel"), systemImage: "sidebar.right",
                       isBadged: !isPanelShown && !badgedTabs.isEmpty, action: togglePanel)
            .help(isPanelShown ? L("Hide side panel (⌥⌘0)") : L("Show side panel (⌥⌘0)"))
            .keyboardShortcut("0", modifiers: [.command, .option])
    }

    private func togglePanel() {
        if isPanelShown {
            withAnimation(.smooth(duration: 0.25)) { showsPanel = false }
        } else if let tab = selectedPanel?.placement == .window ? tabs.first(where: { $0.placement != .window }) : selectedPanel {
            selectTab(tab)
        }
    }
}

extension HardwareButton {
    /// What it does, for its tooltip or menu item.
    var title: String {
        switch self {
        case .home: L("Home")
        case .back: L("Back")
        case .appSwitch: L("Recent apps")
        case .lock: L("Lock screen")
        case .volumeUp: L("Volume up")
        case .volumeDown: L("Volume down")
        case .action: L("Action button")
        case .cameraControl: L("Camera Control")
        case .siri: "Siri"
        case .screenshot: L("Take a screenshot on the device")
        }
    }

    /// Its symbol in the control bar's menu, or nil for a button with a place of its own on the bar.
    fileprivate var menuSymbol: String? {
        switch self {
        case .home, .back, .appSwitch, .lock, .volumeUp, .volumeDown: nil
        case .action: "button.programmable"
        case .cameraControl: "camera"
        case .siri: "siri"
        case .screenshot: "photo.badge.arrow.down"
        }
    }
}

private struct ControlBarButton: View {
    let title: String
    let image: Image
    let action: () -> Void

    init(_ title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.image = Image(systemName: systemImage)
        self.action = action
    }

    init(_ title: String, assetImage: String, action: @escaping () -> Void) {
        self.title = title
        #if SWIFT_PACKAGE
        self.image = Image(assetImage, bundle: .module).renderingMode(.template)
        #else
        self.image = Image(assetImage).renderingMode(.template)
        #endif
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            image
                .font(.system(size: 15, weight: .medium))
                .frame(width: 36, height: 32)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct DeviceRow: View {
    let device: DeviceSummary
    let hasPasscode: Bool
    let androidStatus: AndroidSidebarStatus?
    var snapshot: SimulatorSnapshot?
    var occupant: DeviceOccupant?

    var body: some View {
        content.tag(SidebarItem.device(device.id))
    }

    private var content: some View {
        HStack(alignment: occupant == nil ? .center : .top, spacing: 10) {
            SidebarDeviceIcon(device: device, androidStatus: androidStatus)
                .overlay {
                    // The agent's color around the icon marks busy devices at a glance.
                    if let occupant { OccupantRing(occupant: occupant) }
                }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(device.name)
                        .fontWeight(device.isSimulator || device.isHibernated ? .semibold : .regular)
                        .lineLimit(1)
                    if !device.isSimulator && !device.isHibernated {
                        Image(device.isAndroid ? "PlatformAndroid" : "PlatformApple", bundle: platformIconBundle)
                            .resizable()
                            .renderingMode(.template)
                            .scaledToFit()
                            .frame(width: 14, height: 14)
                            .foregroundStyle(.secondary)
                            .help(device.platformName)
                            .accessibilityLabel(device.platformName)
                            .fixedSize()
                    }
                    if hasPasscode {
                        Image(systemName: "key.fill")
                            .font(.caption)
                            .fixedSize()
                            .foregroundStyle(.secondary)
                            .help(L("Unlock passcode saved"))
                            .accessibilityLabel(L("Unlock passcode saved"))
                    }
                    Spacer(minLength: 4)
                    Text(device.productVersion ?? "")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(needsAttention ? Color.orange : Color.secondary)
                    .lineLimit(1)
                if let occupant {
                    OccupantTag(occupant: occupant)
                        .padding(.top, 3)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var platformIconBundle: Bundle {
        #if SWIFT_PACKAGE
        .module
        #else
        .main
        #endif
    }

    private var needsAttention: Bool {
        androidStatus?.needsAttention ?? (!device.isReady && device.isAttached && !device.isHibernated)
    }

    private var subtitle: String {
        if let androidStatus { return androidStatus.subtitle(for: device) }
        if device.isHibernated {
            return [L("Hibernated"), snapshot.map { SnapshotFormat.size($0.totalBytes) }].compactMap { $0 }.joined(separator: " · ")
        }
        if device.isSimulator { return snapshot == nil ? L("Simulator") : L("Simulator · From snapshot") }
        return switch device.state {
        case .ready where !device.isWired:
            [device.modelName, device.connectionDescription].compactMap { $0 }.joined(separator: " · ")
        case .ready, .disconnected: device.modelName ?? device.connectionDescription
        case .probing: L("Checking…")
        case .untrusted: L("Not trusted")
        case .unauthorized: L("USB debugging not authorized")
        case .offline: L("Offline")
        case .developerModeOff: L("Developer Mode off")
        case .developerImageMissing: L("Preparing developer services")
        case .wirelessPairingExpired: L("Wi-Fi pairing expired")
        }
    }
}

extension DeviceOccupant {
    private static let neutral = Brand(background: 0x5E5E66)

    var fill: Color { (brand ?? Self.neutral).fill }
    var onFill: Color { (brand ?? Self.neutral).onFill }

    /// "just now", "8 sec ago", "3 min ago".
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<3: return L("just now")
        case ..<60: return L("\(seconds) sec ago")
        case ..<3600: return L("\(seconds / 60) min ago")
        default: return L("\(seconds / 3600) hr ago")
        }
    }

    /// The same as `ago`, for the holder's last operation.
    static func operated(_ date: Date, now: Date) -> String { L("Active \(ago(date, now: now))") }

    /// How long an idle claim lasts, in whole minutes; nil while a call still runs.
    var idleMinutes: Int? {
        expires.map { max(1, Int(($0.timeIntervalSince(lastActive) / 60).rounded())) }
    }

    var usageDescription: String {
        let started = since.formatted(date: .omitted, time: .shortened)
        let last = lastActive.formatted(date: .omitted, time: .standard)
        var lines = [L("\(name) has been using this device since \(started). Its last operation was at \(last).")]
        if let detail { lines.append(L("Working directory: \(detail)")) }
        if let expires { lines.append(L("Without new operations, this notice hides at \(expires.formatted(date: .omitted, time: .shortened)).")) }
        else { lines.append(L("An operation is in progress.")) }
        return lines.joined(separator: "\n")
    }
}

extension DeviceOccupant.Brand {
    /// The agent's brand color, following the window's light or dark appearance.
    var fill: Color { .adaptive(light: background, dark: darkBackground) }

    /// Text and symbols drawn on `fill`.
    var onFill: Color { .adaptive(light: foreground, dark: darkForeground) }
}

private extension Color {
    /// What the devices stand on. The system's grays would not do: in an inactive window the columns
    /// on both sides turn almost the same gray, and the three areas run together.
    static let deviceStage = adaptive(light: 0xDDE1E8, dark: 0x16191F)

    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        func color(_ rgb: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                    blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? color(dark) : color(light)
        })
    }
}

/// The agent's name on a solid label in its brand color.
struct AgentBadge: View {
    let occupant: DeviceOccupant
    /// Separates the label from a selected row's accent background.
    var outlined = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "sparkle")
                .font(.system(size: 8, weight: .bold))
            Text(occupant.name)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.1)
        }
        .lineLimit(1)
        .foregroundStyle(occupant.onFill)
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.vertical, 3)
        .background(occupant.fill, in: Capsule())
        // A faint top highlight gives the flat fill some depth.
        .overlay(Capsule().strokeBorder(
            LinearGradient(colors: [.white.opacity(outlined ? 0.7 : 0.22), .white.opacity(outlined ? 0.7 : 0)],
                           startPoint: .top, endPoint: .bottom), lineWidth: outlined ? 1 : 0.75))
        .fixedSize()
    }
}

private struct OccupantRing: View {
    let occupant: DeviceOccupant
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Circle()
            .stroke(prominence == .increased ? Color.white : occupant.fill, lineWidth: 1.5)
            .padding(-1.5)
    }
}

/// The sidebar row's third line: which agent uses the device, for which project, and how recently.
private struct OccupantTag: View {
    let occupant: DeviceOccupant
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        HStack(spacing: 6) {
            AgentBadge(occupant: occupant, outlined: prominence == .increased)
            if let detail = occupant.detail {
                Text(detail)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(DeviceOccupant.ago(occupant.lastActive, now: context.date))
            }
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
        }
        .font(.caption)
        .lineLimit(1)
        .help(occupant.usageDescription)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(occupant.usageDescription)
    }
}

/// Says which agent drives the selected device, so the person at the window knows before acting.
private struct OccupantBanner: View {
    let occupant: DeviceOccupant
    let release: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(occupant.onFill)
                .frame(width: 30, height: 30)
                .background(occupant.fill, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.75))
            VStack(alignment: .leading, spacing: 1) {
                Text(occupant.expires == nil ? L("In use by \(occupant.name)") : L("Recently used by \(occupant.name)"))
                    .font(.callout.weight(.semibold))
                status
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .lineLimit(1)
            if let release {
                Button(L("Clear Notice"), action: release)
                    .controlSize(.small)
                    .glassButton()
                    .help(L("Hides this activity notice. Operations on the device continue."))
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, release == nil ? 16 : 6)
        .padding(.vertical, 6)
        .glassCapsule(tint: occupant.fill.opacity(0.14))
        .help(occupant.usageDescription)
        .accessibilityElement(children: .combine)
    }

    /// "phone-use · Active 8 sec ago · Hides after 5 min idle"
    private var status: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let parts = [occupant.detail, DeviceOccupant.operated(occupant.lastActive, now: context.date),
                         occupant.idleMinutes.map { L("Hides after \($0) min idle") } ?? L("Operation in progress")]
            Text(parts.compactMap { $0 }.joined(separator: " · "))
        }
    }
}

extension DeviceWorkspace where CompactPanel == EmptyView {
    /// A workspace whose compact window shows only the device.
    public init(title: String, tabs: [WorkspaceTab], selectedTab: Binding<String>, showsPanel: Binding<Bool>,
                showPanelWindow: @escaping () -> Void = {}, allowsInput: Bool = true, badgedTabs: Set<String> = [],
                devicesWithPasscode: Set<String> = [], configurePasscode: ((DeviceSummary) -> Void)? = nil,
                unlockDevice: ((DeviceSummary) async throws -> DeviceUnlockResult)? = nil,
                browseSandbox: ((DeviceSummary) -> Void)? = nil,
                @ViewBuilder panel: @escaping (WorkspaceTab, ScreenModel) -> Panel) {
        self.init(title: title, tabs: tabs, selectedTab: selectedTab, showsPanel: showsPanel,
                  showPanelWindow: showPanelWindow, allowsInput: allowsInput, badgedTabs: badgedTabs,
                  devicesWithPasscode: devicesWithPasscode, configurePasscode: configurePasscode,
                  unlockDevice: unlockDevice, browseSandbox: browseSandbox, panel: panel,
                  optionalCompactPanel: nil)
    }
}
