import AppKit
import PhoneUseKit
import SwiftUI

extension SimulatorSnapshots.Stage {
    var title: String {
        switch self {
        case .capturingPreview: "正在保存最后画面…"
        case .shuttingDown: "正在关机…"
        case .archiving: "正在压缩模拟器数据…"
        case .verifying: "正在校验快照…"
        case .removingSimulator: "正在删除模拟器…"
        case .checkingSnapshot: "正在校验快照…"
        case .creatingSimulator: "正在创建模拟器…"
        case .restoringData: "正在写入 App 数据…"
        case .booting: "正在启动…"
        case .reinstallingApps: "正在安装 App…"
        }
    }
}

enum SnapshotFormat {
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.month().day().hour().minute())
    }
}

/// The device stage for a hibernated simulator: its last screen, what resuming needs and the
/// resume button, which follows the resumption's progress even when MCP started it.
struct SnapshotStandbyView: View {
    let device: DeviceSummary
    let snapshot: SimulatorSnapshot?
    let stage: SimulatorSnapshots.Stage?
    let isResuming: Bool
    let error: String?
    let allowsInput: Bool
    let resume: () -> Void
    let cancel: () -> Void

    @State private var preview: NSImage?

    private var freeSpace: Int64? { SimulatorSnapshots.simulatorVolumeFreeSpace() }
    private var neededSpace: Int64? { snapshot.map { $0.dataSize + (1 << 30) } }
    private var lacksSpace: Bool {
        guard let freeSpace, let neededSpace else { return false }
        return freeSpace < neededSpace
    }

    var body: some View {
        VStack(spacing: 16) {
            artwork.padding(.bottom, 6)
            VStack(spacing: 4) {
                Text(device.name)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text([device.osDescription, "已休眠"].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let snapshot {
                    Text("休眠于 \(SnapshotFormat.date(snapshot.hibernatedAt)) · 快照 \(SnapshotFormat.size(snapshot.totalBytes))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !snapshot.apps.isEmpty {
                        Text(snapshot.apps.map(\.name).joined(separator: "、"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    }
                }
            }
            if let stage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(stage.title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if isResuming {
                    Button("取消", action: cancel)
                        .glassButton()
                        .accessibilityIdentifier("snapshot.resume.cancel")
                }
            } else if snapshot?.isBusy == true {
                Label("另一个进程正在使用此快照", systemImage: "hourglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                if let error {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .frame(maxWidth: 360)
                }
                if let neededSpace {
                    Text(lacksSpace
                         ? "恢复需要系统盘约 \(SnapshotFormat.size(neededSpace))，当前仅剩 \(SnapshotFormat.size(freeSpace ?? 0))"
                         : "恢复需要系统盘约 \(SnapshotFormat.size(neededSpace))")
                        .font(.caption)
                        .foregroundStyle(lacksSpace ? Color.orange : Color.secondary)
                }
                Button(action: resume) {
                    Label(error == nil ? "恢复" : "重试", systemImage: "play.fill")
                }
                .glassButton(prominent: true)
                .controlSize(.large)
                .disabled(!allowsInput || snapshot == nil || lacksSpace)
                .accessibilityIdentifier("snapshot.resume")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: snapshot?.previewImage) {
            guard let url = snapshot?.previewImage else { preview = nil; return }
            preview = await Task.detached { NSImage(contentsOf: url) }.value
        }
    }

    private var artwork: some View {
        let frame = DeviceFrameStyle(device)
        let ratio: CGFloat = preview.map { $0.size.width / max($0.size.height, 1) } ?? (device.isPad ? 3.0 / 4.0 : 393.0 / 852.0)
        let size = frame.outerSize(screenWidth: 170 * ratio, screenAspectRatio: ratio)
        return DeviceFrame(screenAspectRatio: ratio, style: frame) {
            ZStack {
                if let preview {
                    Image(nsImage: preview)
                        .resizable()
                        .scaledToFill()
                        .saturation(0.2)
                        .opacity(0.55)
                } else {
                    LinearGradient(colors: [Color(white: 0.18), Color(white: 0.28)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityHidden(true)
    }
}
