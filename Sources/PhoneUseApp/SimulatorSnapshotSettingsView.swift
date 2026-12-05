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
                LabeledContent("快照位置") {
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(location?.directory.path ?? "—")
                            .font(.callout.monospaced())
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if location?.isReachable == false {
                            Text("所在磁盘未连接").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                HStack {
                    if isMoving {
                        ProgressView().controlSize(.small)
                        Text("正在移动快照…").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if location?.isCustom == true {
                        Button("恢复默认位置") { move(to: nil) }.disabled(isMoving)
                    }
                    Button("在 Finder 中显示") {
                        if let directory = location?.directory {
                            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(directory)
                        }
                    }
                    .disabled(isMoving || location?.isReachable != true)
                    Button("更改…", action: chooseLocation).disabled(isMoving)
                }
                LabeledContent("系统盘可用") { Text(simulatorFreeSpace.map(SnapshotSize.format) ?? "—") }
                LabeledContent("快照所在磁盘可用") { Text(snapshotFreeSpace.map(SnapshotSize.format) ?? "—") }
                LabeledContent("快照合计（共享文件只计一次）") { Text(SnapshotSize.format(storageUsage)) }
            } footer: {
                Text("休眠只把模拟器中安装的 App 及其沙箱和 App Group 数据保存到这里，然后删除模拟器，释放系统盘空间。恢复时新建同机型、同系统的模拟器并装回这些 App；系统设置、钥匙串和照片不保存。更改位置会移动已有的快照。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("快照") {
                if snapshots.isEmpty {
                    Text("没有休眠的模拟器。在设备列表中右键模拟器，选择“休眠…”。")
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
                            .help("在 Finder 中显示")
                        Button(role: .destructive) { pendingDeletion = snapshot } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .help("删除快照")
                            .disabled(snapshot.isBusy || isMoving)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 520)
        .task { await refreshLoop() }
        .onReceive(NotificationCenter.default.publisher(for: SimulatorSnapshots.didChangeNotification)) { _ in refresh() }
        .alert("快照操作失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .confirmationDialog("删除快照“\(pendingDeletion?.name ?? "")”？", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        )) {
            Button("删除快照", role: .destructive) {
                if let snapshot = pendingDeletion { delete(snapshot) }
            }
        } message: {
            Text(pendingDeletion?.isHibernated == false
                 ? "正在运行的模拟器不受影响，但之后无法再从这份快照恢复。"
                 : "快照中的 App 和数据将被永久删除。")
        }
    }

    private func detail(_ snapshot: SimulatorSnapshot) -> String {
        let model = snapshot.productType ?? snapshot.deviceType
        let state = snapshot.isBusy ? "使用中" : snapshot.isHibernated ? "休眠于 \(snapshot.hibernatedAt.formatted(.dateTime.month().day().hour().minute()))" : "已恢复为模拟器"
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
        panel.title = "选择快照位置"
        panel.prompt = "选择"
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
