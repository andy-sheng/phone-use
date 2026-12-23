import AppKit
import PhoneUseKit
import SwiftUI

extension SimulatorSnapshots.Stage {
    var title: String {
        switch self {
        case .capturingPreview: L("Saving the last screen…")
        case .shuttingDown: L("Shutting down…")
        case .archiving: L("Compressing simulator data…")
        case .verifying: L("Verifying the snapshot…")
        case .removingSimulator: L("Deleting the simulator…")
        case .checkingSnapshot: L("Verifying the snapshot…")
        case .creatingSimulator: L("Creating the simulator…")
        case .restoringData: L("Writing app data…")
        case .booting: L("Starting…")
        case .reinstallingApps: L("Installing apps…")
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
                Text([device.osDescription, L("Hibernated")].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let snapshot {
                    Text(L("Hibernated \(SnapshotFormat.date(snapshot.hibernatedAt)) · Snapshot \(SnapshotFormat.size(snapshot.totalBytes))"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if !snapshot.apps.isEmpty {
                        Text(snapshot.apps.map(\.name).joined(separator: L(", ")))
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
                    Button(L("Cancel"), action: cancel)
                        .glassButton()
                        .accessibilityIdentifier("snapshot.resume.cancel")
                }
            } else if snapshot?.isBusy == true {
                Label(L("Another process is using this snapshot"), systemImage: "hourglass")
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
                         ? L("Resuming needs about \(SnapshotFormat.size(neededSpace)) on the startup disk; only \(SnapshotFormat.size(freeSpace ?? 0)) is free")
                         : L("Resuming needs about \(SnapshotFormat.size(neededSpace)) on the startup disk"))
                        .font(.caption)
                        .foregroundStyle(lacksSpace ? Color.orange : Color.secondary)
                }
                Button(action: resume) {
                    Label(error == nil ? L("Resume") : L("Retry"), systemImage: "play.fill")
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
        let ratio: CGFloat = preview.map { $0.size.width / max($0.size.height, 1) } ?? frame.defaultScreenAspectRatio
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
