import AppKit
import PhoneUseKit
import SwiftUI

/// Where hibernated simulators are kept, how much space they use and which simulators run from them.
struct SimulatorSnapshotSettingsView: View {
    @State private var location = SimulatorSnapshots.location()
    @State private var snapshots: [SimulatorSnapshot] = []
    @State private var simulatorFreeSpace: Int64?
    @State private var snapshotFreeSpace: Int64?
    @State private var storageUsage: Int64 = 0
    @State private var isMoving = false
    @State private var error: String?
    @State private var pendingDeletion: SimulatorSnapshot?

    var body: some View {
        Form {
            Section {
                LabeledContent(L("Snapshot location")) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(location?.directory.path ?? "—")
                            .font(.callout.monospaced())
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if location?.isReachable == false {
                            Text(L("Its disk is not connected")).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                HStack {
                    if isMoving {
                        ProgressView().controlSize(.small)
                        Text(L("Moving snapshots…")).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if location?.isCustom == true {
                        Button(L("Restore Default Location")) { move(to: nil) }.disabled(isMoving)
                    }
                    Button(L("Show in Finder")) {
                        if let directory = location?.directory {
                            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(directory)
                        }
                    }
                    .disabled(isMoving || location?.isReachable != true)
                    Button(L("Change…"), action: chooseLocation).disabled(isMoving)
                }
                LabeledContent(L("Free on the startup disk")) { Text(simulatorFreeSpace.map(SnapshotSize.format) ?? "—") }
                LabeledContent(L("Free on the snapshot disk")) { Text(snapshotFreeSpace.map(SnapshotSize.format) ?? "—") }
                LabeledContent(L("All snapshots (shared files counted once)")) { Text(SnapshotSize.format(storageUsage)) }
            } footer: {
                Text(L("Hibernating saves only the simulator's installed apps with their sandbox and app group data here, then deletes the simulator to free space on the startup disk. Resuming creates a simulator of the same model and system and installs those apps again. System settings, the keychain and photos are not saved. Changing the location moves existing snapshots."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(L("Snapshots")) {
                if snapshots.isEmpty {
                    Text(L("No hibernated simulators. Control-click a simulator in the device list and choose Hibernate."))
                        .foregroundStyle(.secondary)
                }
                ForEach(snapshots) { snapshot in
                    HStack(spacing: 10) {
                        Image(systemName: snapshot.isHibernated ? "moon.zzz" : "play.circle")
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snapshot.name).fontWeight(.medium)
                            Text(detail(snapshot))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(SnapshotSize.format(snapshot.totalBytes))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([snapshot.directory])
                        } label: { Image(systemName: "folder") }
                            .buttonStyle(.borderless)
                            .help(L("Show in Finder"))
                        Button(role: .destructive) { pendingDeletion = snapshot } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help(L("Delete Snapshot"))
                            .disabled(snapshot.isBusy || isMoving)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 520)
        .task { await refreshLoop() }
        .onReceive(NotificationCenter.default.publisher(for: SimulatorSnapshots.didChangeNotification)) { _ in refresh() }
        .alert(L("Snapshot Action Failed"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(L("OK")) { error = nil }
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog(L("Delete the snapshot “\(pendingDeletion?.name ?? "")”?"), isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        )) {
            Button(L("Delete Snapshot"), role: .destructive) {
                if let snapshot = pendingDeletion { delete(snapshot) }
            }
        } message: {
            Text(pendingDeletion?.isHibernated == false
                 ? L("The running simulator is not affected, but it can no longer be resumed from this snapshot.")
                 : L("The apps and data in the snapshot are permanently deleted."))
        }
    }

    private func detail(_ snapshot: SimulatorSnapshot) -> String {
        let model = snapshot.productType ?? snapshot.deviceType
        let state = snapshot.isBusy ? L("In use") : snapshot.isHibernated ? L("Hibernated \(snapshot.hibernatedAt.formatted(.dateTime.month().day().hour().minute()))") : L("Resumed as a simulator")
        return "\(model) · iOS \(snapshot.runtimeVersion) · \(state)"
    }

    private func refreshLoop() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private func refresh() {
        location = SimulatorSnapshots.location()
        snapshots = SimulatorSnapshots.list()
        storageUsage = SimulatorSnapshots.storageUsage()
        simulatorFreeSpace = SimulatorSnapshots.simulatorVolumeFreeSpace()
        snapshotFreeSpace = location.flatMap { location in
            location.isReachable ? (try? nearestExisting(location.directory)
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage : nil
        }
    }

    private func nearestExisting(_ url: URL) -> URL {
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path), candidate.pathComponents.count > 1 {
            candidate.deleteLastPathComponent()
        }
        return candidate
    }

    private func chooseLocation() {
        let panel = NSOpenPanel()
        panel.title = L("Choose Snapshot Location")
        panel.prompt = L("Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = location?.directory.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        move(to: url)
    }

    private func move(to directory: URL?) {
        isMoving = true
        Task {
            defer {
                isMoving = false
                refresh()
            }
            do { try await SimulatorSnapshots.setLocation(directory) } catch { self.error = "\(error)" }
        }
    }

    private func delete(_ snapshot: SimulatorSnapshot) {
        pendingDeletion = nil
        Task {
            do {
                try await SimulatorSnapshots.delete(snapshot)
            } catch {
                self.error = "\(error)"
            }
            refresh()
        }
    }
}

private enum SnapshotSize {
    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
