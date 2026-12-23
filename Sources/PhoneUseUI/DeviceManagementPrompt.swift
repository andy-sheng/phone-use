import PhoneUseKit
import SwiftUI

enum DeviceManagementAction: String, Identifiable {
    case shutDown, restart, showInFinder, rename, erase, remove, unpair, collectSysdiagnose, carPlay
    case hibernate, resume, deleteSnapshot
    /// Android's counterpart of sysdiagnose.
    case collectBugReport

    var id: Self { self }

    var title: String {
        switch self {
        case .shutDown: L("Shut Down")
        case .restart: L("Restart")
        case .showInFinder: L("Show in Finder")
        case .rename: L("Rename")
        case .erase: L("Erase All Content and Settings")
        case .remove: L("Delete Simulator")
        case .unpair: L("Unpair from Xcode")
        case .collectSysdiagnose: L("Collect sysdiagnose")
        case .collectBugReport: L("Collect Bug Report")
        case .carPlay: L("CarPlay Simulator")
        case .hibernate: L("Hibernate")
        case .resume: L("Resume")
        case .deleteSnapshot: L("Delete Snapshot")
        }
    }

    var interruptsPreview: Bool {
        switch self {
        case .shutDown, .restart, .erase, .remove, .unpair, .hibernate: true
        default: false
        }
    }
}

struct DeviceManagementRequest: Identifiable {
    let action: DeviceManagementAction
    let device: DeviceSummary
    var id: DeviceManagementAction { action }
}

struct DeviceManagementPrompt: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var dataSize: Int64?
    let request: DeviceManagementRequest
    let submit: (String) -> Void
    /// The snapshot a simulator was resumed from; hibernating it again updates that snapshot.
    private let snapshot: SimulatorSnapshot?

    init(_ request: DeviceManagementRequest, snapshot: SimulatorSnapshot? = nil, submit: @escaping (String) -> Void) {
        self.request = request
        self.submit = submit
        self.snapshot = snapshot
        _name = State(initialValue: snapshot?.name ?? request.device.name)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(request.action.title).font(.headline)
            if request.action == .rename {
                TextField(request.device.isHibernated ? L("Snapshot name") : L("Device name"), text: $name)
            } else if request.action == .hibernate {
                hibernation
            } else {
                Text(message).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.action.title, role: destructive ? .destructive : nil) {
                    dismiss()
                    submit(name)
                }
                .keyboardShortcut(destructive ? nil : .defaultAction)
                .disabled((request.action == .rename && (trimmedName.isEmpty || trimmedName == request.device.name))
                    || (request.action == .hibernate && trimmedName.isEmpty))
            }
        }
        .frame(width: request.action == .hibernate ? 400 : 340)
        .padding(22)
        .task {
            guard request.action == .hibernate else { return }
            dataSize = try? await SimulatorSnapshots.dataSize(of: request.device)
        }
    }

    @ViewBuilder
    private var hibernation: some View {
        let location = SimulatorSnapshots.location()
        Form {
            TextField(L("Snapshot name"), text: $name)
            LabeledContent(L("Save to")) {
                Text(location?.directory.path ?? "—")
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            LabeledContent(L("Space freed")) {
                Text(dataSize.map { L("About \(SnapshotFormat.size($0)) on the startup disk") } ?? L("Calculating…"))
            }
        }
        .formStyle(.columns)
        Text(snapshot == nil
             ? L("This shuts down the simulator, saves its installed apps and their data, then deletes the simulator. System settings, the keychain and photos are not saved. You can resume it from Hibernated Simulators in the sidebar at any time.")
             : L("This updates the snapshot “\(snapshot!.name)”. The new snapshot replaces the previous one only after it is verified, and the simulator is then deleted."))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if location?.isReachable == false {
            Text(L("The disk with the snapshot folder is not connected. Choose another location in Settings."))
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    private var destructive: Bool { [.erase, .remove, .unpair, .deleteSnapshot].contains(request.action) }

    private var message: String {
        let device = request.device.name
        return switch request.action {
        case .erase: L("This erases all apps, data and settings on \(device).")
        case .remove: L("This deletes the simulator \(device) and its data from this Mac.")
        case .deleteSnapshot: L("This permanently deletes the hibernated \(device) and the apps and data in its snapshot.")
        case .resume: L("This creates \(device) from its snapshot and starts it.")
        case .unpair: L("This removes the Xcode pairing between \(device) and this Mac.")
        case .restart: L("\(device) restarts immediately, and its shared screen disconnects.")
        default: device
        }
    }
}
