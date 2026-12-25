import PhoneUseKit
import Foundation

@MainActor
public final class DeviceListModel: ObservableObject {
    @Published public private(set) var devices: [DeviceSummary] = []
    /// Hibernated simulators and those resumed from them, refreshed with discovery and on every change.
    @Published public private(set) var snapshots: [SimulatorSnapshot] = []
    /// Discovery's own list, before hibernated simulators are added.
    private var discovered: [DeviceSummary] = []
    private var snapshotObserver: NSObjectProtocol?
    /// The device in control, shared with MCP clients: input, the controls and the side panel act on it.
    @Published public var selection: DeviceSummary.ID? {
        didSet {
            if selection != oldValue {
                selectionGeneration = UUID()
                previewRequest = nil
                leaveGroupWithoutSelection()
            }
        }
    }
    /// The user's saved combinations of devices, in sidebar order.
    @Published private(set) var groups: [DeviceGroup] {
        didSet { if groups != oldValue { groupStore.save(groups) } }
    }
    /// The group the window shows; nil while it shows the selected device by itself.
    @Published private(set) var shownGroupID: DeviceGroup.ID?
    private let groupStore: DeviceGroupStore
    /// Agents or tasks driving each device, keyed by device ID. The app decides who occupies what.
    @Published public private(set) var occupants: [DeviceSummary.ID: DeviceOccupant] = [:]
    /// Ends an occupant's claim at the user's request; nil hides the release action.
    public var releaseOccupant: (@MainActor (DeviceSummary.ID) -> Void)?

    public func setOccupants(_ occupants: [DeviceSummary.ID: DeviceOccupant]) {
        if occupants != self.occupants { self.occupants = occupants }
    }

    /// Consumed by a workspace when visible; retained while the app has no window.
    @Published private(set) var previewRequest: DeviceSummary.ID?
    weak var visibleScreens: StageScreens?

    public func endPreview(for device: DeviceSummary) async {
        if previewRequest == device.id { previewRequest = nil }
        guard let screen = visibleScreens?.existingModel(for: device.id), screen.requestedDeviceID == device.id else { return }
        await screen.endPreview()
    }

    /// Rotates or folds through the device's shared screen feed, so every client showing it
    /// follows. Returns false when no feed is live and the caller changes the device directly.
    public func changeGeometry(for device: DeviceSummary, change: SimulatorGeometryChange) async throws -> Bool {
        if let screen = visibleScreens?.existingModel(for: device.id), screen.requestedDeviceID == device.id,
           screen.isShowingDevice(device.id), screen.stream != nil {
            try await screen.changeGeometry(change)
            return true
        }
        guard let feed = ScreenFeedCenter.shared.feed(for: device.id), feed.phase == .live else { return false }
        try await feed.changeGeometry(change)
        return true
    }

    private var selectionGeneration = UUID()
    private var connections: [String: (id: UUID, task: Task<Void, Error>)] = [:]
    private let connectSession: @MainActor (DeviceSummary) async throws -> Void
    @Published public private(set) var errorMessage: String?
    @Published private(set) var actionInProgress: String?
    @Published var actionError: String?

    public let launcher = DaemonLauncher()

    public convenience init() {
        self.init(connectSession: { device in
            // Preparing an iOS device closes its session, which would end a preview or remote client.
            await ScreenFeedCenter.shared.prepareSessionIfIdle(for: device)
            _ = try await DeviceHub.shared.session(for: device.udid)
        })
    }

    init(groupStore: DeviceGroupStore = DeviceGroupStore(),
         connectSession: @escaping @MainActor (DeviceSummary) async throws -> Void) {
        self.connectSession = connectSession
        self.groupStore = groupStore
        groups = groupStore.load()
        snapshotObserver = NotificationCenter.default.addObserver(
            forName: SimulatorSnapshots.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSnapshots() }
        }
    }

    /// Re-reads the snapshot folder; MCP, the CLI and this window may all have changed it.
    func refreshSnapshots() {
        apply(discovered)
    }

    /// What this process is doing to the device's snapshot right now.
    func snapshotStage(for device: DeviceSummary) -> SimulatorSnapshots.Stage? {
        SimulatorSnapshots.stage(for: device.id)
    }

    func snapshot(for device: DeviceSummary) -> SimulatorSnapshot? {
        if device.isHibernated { return snapshots.first { $0.id == device.deviceIdentifier } }
        return snapshots.first { $0.resumedDevice?.caseInsensitiveCompare(device.udid) == .orderedSame }
    }

    /// Select without opening a session, even if the device needs onboarding.
    public func selectDevice(_ device: DeviceSummary) {
        if let index = devices.firstIndex(where: { $0.id == device.id }) { devices[index] = device }
        else { devices.append(device) }
        selection = device.id
    }

    /// Explicit connection shared by app integrations. A successful open requests the UI preview;
    /// changing selection while connecting must not switch the user back when the open finishes.
    public func connectDevice(_ device: DeviceSummary) async throws {
        guard device.isReady else {
            throw DeviceHubError.deviceNotReady(L("\(device.name) is not ready (\(device.state.rawValue))"))
        }
        selectDevice(device)
        let generation = selectionGeneration
        let connection: (id: UUID, task: Task<Void, Error>)
        if let current = connections[device.id] { connection = current }
        else {
            connection = (UUID(), Task { try await connectSession(device) })
            connections[device.id] = connection
        }
        defer {
            if connections[device.id]?.id == connection.id { connections[device.id] = nil }
        }
        try await connection.task.value
        try Task.checkCancellation()
        guard generation == selectionGeneration, selection == device.id else {
            throw DeviceHubError.deviceNotReady(L("Selection changed while connecting to \(device.name); select the device and connect again."))
        }
        previewRequest = device.id
    }

    func consumePreviewRequest() -> DeviceSummary? {
        defer { previewRequest = nil }
        guard let previewRequest, selection == previewRequest,
              let device = selectedDevice, device.isReady else { return nil }
        return device
    }

    public var selectedDevice: DeviceSummary? {
        devices.first { $0.id == selection }
    }

    // MARK: Groups and stage

    var shownGroup: DeviceGroup? {
        guard let shownGroupID else { return nil }
        return groups.first { $0.id == shownGroupID }
    }

    /// The devices the window shows, in order: the shown group's, or the selected one.
    var stage: [DeviceSummary.ID] {
        shownGroup?.deviceIDs ?? selection.map { [$0] } ?? []
    }

    /// The listed devices on the stage, in stage order. Devices discovery has lost keep their
    /// place and show again when they return.
    var stagedDevices: [DeviceSummary] { listedDevices(stage) }

    func listedDevices(_ ids: [DeviceSummary.ID]) -> [DeviceSummary] {
        ids.compactMap { id in devices.first { $0.id == id } }
    }

    /// A selection made elsewhere, such as by an MCP client, moves control within the shown
    /// group, or shows a device outside it by itself. It never changes the group.
    private func leaveGroupWithoutSelection() {
        guard let selection, let shownGroup, !shownGroup.deviceIDs.contains(selection) else { return }
        shownGroupID = nil
    }

    /// Shows one device by itself, also when the shown group has it.
    func showDevice(_ id: DeviceSummary.ID) {
        if shownGroupID != nil { shownGroupID = nil }
        if selection != id { selection = id }
    }

    /// Shows a group's devices together. The device in control stays in control if the group has it.
    func showGroup(_ id: DeviceGroup.ID) {
        guard let group = groups.first(where: { $0.id == id }) else { return }
        if shownGroupID != id { shownGroupID = id }
        keepControl(in: group)
    }

    private func keepControl(in group: DeviceGroup) {
        if let selection, group.deviceIDs.contains(selection) { return }
        let listed = listedDevices(group.deviceIDs)
        selection = (listed.first(where: \.isReady) ?? listed.first)?.id ?? group.deviceIDs.first
    }

    /// Makes a group and shows it. Without a name it is called "Group N".
    @discardableResult
    func createGroup(name: String? = nil, deviceIDs: [DeviceSummary.ID]) -> DeviceGroup.ID {
        let group = DeviceGroup(name: name ?? DeviceGroup.defaultName(among: groups), deviceIDs: deviceIDs)
        groups.append(group)
        showGroup(group.id)
        return group.id
    }

    func updateGroup(_ id: DeviceGroup.ID, name: String, deviceIDs: [DeviceSummary.ID]) {
        changeGroup(id) { group in
            group.name = name
            // Devices already there keep their order.
            group.deviceIDs = group.deviceIDs.filter(deviceIDs.contains)
                + deviceIDs.filter { !group.deviceIDs.contains($0) }
        }
    }

    func addDevices(_ ids: [DeviceSummary.ID], toGroup id: DeviceGroup.ID) {
        changeGroup(id) { group in group.deviceIDs += ids.filter { !group.deviceIDs.contains($0) } }
    }

    func removeDevice(_ deviceID: DeviceSummary.ID, fromGroup id: DeviceGroup.ID) {
        changeGroup(id) { $0.deviceIDs.removeAll { $0 == deviceID } }
    }

    func setPlacements(_ placements: [DeviceSummary.ID: StagePlacement], forGroup id: DeviceGroup.ID) {
        changeGroup(id) { $0.placements = placements }
    }

    /// Deletes only the group. While it shows, the device in control stays, by itself.
    func deleteGroup(_ id: DeviceGroup.ID) {
        if shownGroupID == id { shownGroupID = nil }
        groups.removeAll { $0.id == id }
        selectDefaultDevice()
    }

    private func changeGroup(_ id: DeviceGroup.ID, _ change: (inout DeviceGroup) -> Void) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        var group = groups[index]
        change(&group)
        group.placements = group.placements.filter { group.deviceIDs.contains($0.key) }
        guard group != groups[index] else { return }
        groups[index] = group
        if shownGroupID == id { keepControl(in: group) }
    }

    /// Moves control to the next or previous device on the stage.
    func cycleControl(by offset: Int) {
        let staged = stagedDevices.map(\.id)
        guard staged.count > 1 else { return }
        let index = selection.flatMap { staged.firstIndex(of: $0) } ?? 0
        selection = staged[((index + offset) % staged.count + staged.count) % staged.count]
    }

    /// A simulator that hibernated or resumed under a new identifier keeps its place in every
    /// group and, if it was selected, on the stage.
    func replaceDevice(_ id: DeviceSummary.ID, with replacement: DeviceSummary.ID) {
        guard id != replacement else { return }
        groups = groups.map { group in
            guard let index = group.deviceIDs.firstIndex(of: id) else { return group }
            var group = group
            if group.deviceIDs.contains(replacement) {
                group.deviceIDs.remove(at: index)
            } else {
                group.deviceIDs[index] = replacement
                group.placements[replacement] = group.placements[id]
            }
            group.placements[id] = nil
            return group
        }
        if selection == id { selection = replacement }
    }

    /// Follows simulators resumed or hibernated again outside this window, such as by an MCP client.
    private func followSnapshots(from previous: [SimulatorSnapshot], to current: [SimulatorSnapshot]) {
        for snapshot in current {
            if let resumed = snapshot.resumedDevice {
                replaceDevice(snapshot.deviceID, with: resumed)
            } else if let hibernated = previous.first(where: { $0.id == snapshot.id })?.resumedDevice {
                replaceDevice(hibernated, with: snapshot.deviceID)
            }
        }
    }

    /// The AVDs whose open preview ended because Android restarted, to show it again once it has booted.
    private var interruptedPreviews: Set<String> = []

    /// Follows Android emulators, whose identifier changes when they have booted and when they shut
    /// down. The preview that waited for an emulator to start goes on with the booted device; one that
    /// ended with a shutdown never starts it again.
    private func followEmulators(to update: [DeviceSummary]) {
        for device in update {
            guard let avd = device.avd else { continue }
            if device.simulatorState == "Shutdown" { interruptedPreviews.remove(avd) }
            guard let previous = discovered.first(where: { $0.avd == avd }), previous.id != device.id,
                  !update.contains(where: { $0.id == previous.id }) else { continue }
            let wasShown = visibleScreens?.existingModel(for: previous.id)?.requestedDeviceID == previous.id
            replaceDevice(previous.id, with: device.id)
            if device.isReady {
                let wasInterrupted = interruptedPreviews.remove(avd) != nil
                if wasShown || wasInterrupted, stage.contains(device.id) {
                    visibleScreens?.model(for: device.id).requestConnection(to: device)
                }
            } else if wasShown {
                interruptedPreviews.insert(avd)
            }
        }
    }

    var availableDevices: [DeviceSummary] { devices.filter(\.isAvailable) }
    var hibernatedDevices: [DeviceSummary] { devices.filter(\.isHibernated) }
    var unavailableDevices: [DeviceSummary] { devices.filter { !$0.isAvailable && !$0.isHibernated } }

    /// Starts the daemon and mirrors its device list, reconnecting if the daemon restarts.
    public func run() async {
        while !Task.isCancelled {
            do {
                try await launcher.start()
                errorMessage = nil
                for await update in try await DeviceHub.shared.deviceUpdates() {
                    apply(update)
                }
                errorMessage = L("Lost the connection to the \(PhoneUseConfiguration.current.displayName) daemon. Reconnecting…")
            } catch {
                errorMessage = "\(error)"
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func apply(_ update: [DeviceSummary]) {
        followEmulators(to: update)
        discovered = update.filter { !$0.isHibernated }
        let snapshots = SimulatorSnapshots.list()
        if snapshots != self.snapshots {
            followSnapshots(from: self.snapshots, to: snapshots)
            self.snapshots = snapshots
        }
        // Progress lives outside the device list, so the stage view needs a nudge on every change.
        objectWillChange.send()
        devices = SimulatorSnapshots.merging(discovered, snapshots: snapshots)
            .sorted { ($0.isAvailable ? 0 : 1, $0.name) < ($1.isAvailable ? 0 : 1, $1.name) }
        selectDefaultDevice()
    }

    /// Keeps an existing target through discovery gaps: MCP must not silently operate on a
    /// different device after the selected one disappears. An empty group shows without one.
    private func selectDefaultDevice() {
        guard selection == nil, shownGroup == nil else { return }
        selection = devices.first(where: \.isReady)?.id ?? devices.first(where: \.isAttached)?.id
            ?? devices.first(where: { !$0.isHibernated })?.id
    }

    /// A hibernated simulator's snapshot takes its place as `replacement`.
    func didRemoveSimulator(_ id: String, replacement: String? = nil) {
        if let replacement {
            replaceDevice(id, with: replacement)
        } else {
            for group in groups { removeDevice(id, fromGroup: group.id) }
            if selection == id { selection = nil }
        }
        apply(discovered.filter { $0.id != id })
    }

    /// Selects a simulator discovery has yet to list, such as one just resumed, once it appears.
    func select(_ id: String, whenListedWithin timeout: Duration = .seconds(15)) async -> DeviceSummary? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let device = devices.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }), device.isReady {
                selection = device.id
                return device
            }
            if let update = try? await DeviceHub.shared.devices() { apply(update) }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    func selectPairedDevice(_ udid: String?) async {
        guard let udid else { return }
        do {
            apply(try await DeviceHub.shared.devices())
            if devices.contains(where: { $0.udid == udid }) { selection = udid }
        } catch {
            actionError = "\(error)"
        }
    }

    /// Runs one onboarding step for the selected device, surfacing failures in the setup view.
    func perform(_ title: String, _ action: @escaping (String) async throws -> Void) {
        guard let udid = selection, actionInProgress == nil else { return }
        actionInProgress = title
        actionError = nil
        Task {
            do {
                try await action(udid)
            } catch {
                actionError = "\(error)"
            }
            actionInProgress = nil
        }
    }

    public func stop() {
        launcher.stop()
    }
}
