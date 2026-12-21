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
        case .shutDown: "关机"
        case .restart: "重启"
        case .showInFinder: "在 Finder 中显示"
        case .rename: "重命名"
        case .erase: "抹掉所有内容和设置"
        case .remove: "删除模拟器"
        case .unpair: "取消 Xcode 配对"
        case .collectSysdiagnose: "收集 sysdiagnose"
        case .collectBugReport: "收集 bugreport"
        case .carPlay: "CarPlay 模拟器"
        case .hibernate: "休眠"
        case .resume: "恢复"
        case .deleteSnapshot: "删除快照"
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
                TextField(request.device.isHibernated ? "快照名称" : "设备名称", text: $name)
            } else if request.action == .hibernate {
                hibernation
            } else {
                Text(message).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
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
            TextField("快照名称", text: $name)
            LabeledContent("保存到") {
                Text(location?.directory.path ?? "—")
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            LabeledContent("预计释放") {
                Text(dataSize.map { "系统盘约 \(SnapshotFormat.size($0))" } ?? "正在计算…")
            }
        }
        .formStyle(.columns)
        Text(snapshot == nil
             ? "将关机，保存它安装的 App 及其数据，然后删除这个模拟器。系统设置、钥匙串和照片不保存。之后可随时从侧边栏的“休眠”中恢复。"
             : "将更新快照“\(snapshot!.name)”。新快照校验通过后才会替换上一版本，然后删除这个模拟器。")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if location?.isReachable == false {
            Text("快照文件夹所在的磁盘未连接，请在设置中更改位置。")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    private var destructive: Bool { [.erase, .remove, .unpair, .deleteSnapshot].contains(request.action) }

    private var message: String {
        let device = request.device.name
        return switch request.action {
        case .erase: "将清除 \(device) 中的所有应用、数据和设置。"
        case .remove: "将从这台 Mac 删除模拟器 \(device) 及其数据。"
        case .deleteSnapshot: "将永久删除休眠的 \(device) 及快照中的 App 和数据。"
        case .resume: "将从快照创建并启动 \(device)。"
        case .unpair: "将解除 \(device) 与这台 Mac 在 Xcode 中的配对。"
        case .restart: "\(device) 将立即重启，正在共享的屏幕会断开。"
        default: device
        }
    }
}
