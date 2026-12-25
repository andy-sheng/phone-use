import PhoneUseKit
import SwiftUI

/// Details about the selected device, shown in the trailing inspector.
public struct DeviceInspector: View {
    let device: DeviceSummary
    @ObservedObject var screen: ScreenModel

    public init(device: DeviceSummary, screen: ScreenModel) {
        self.device = device
        self.screen = screen
    }

    public var body: some View {
        Form {
            Section(L("Device")) {
                Row(L("Name"), "tag", device.name)
                Row(L("Platform"), device.deviceIcon, device.platformName)
                Row(L("Model"), "cpu", device.modelName ?? "–")
                Row(L("System"), "gearshape", device.osDescription ?? "–")
                Row(L("Build"), "hammer", device.buildVersion ?? "–")
                Row(L("Connection"), device.isSimulator || device.connection == "emulator" ? "macbook" : device.isHibernated ? "moon.zzz" : device.isWired ? "cable.connector" : "wifi",
                    device.connectionDescription)
                LabeledContent {
                    Text(device.deviceIdentifier)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label(device.stoppedAVDName != nil ? "AVD" : device.isAndroid ? L("Serial") : device.isHibernated ? L("Snapshot") : "UDID", systemImage: "number")
                }
            }
            if device.isHibernated {
                if let snapshot = SimulatorSnapshots.snapshot(for: device) {
                    Section(L("Snapshot")) {
                        Row(L("Hibernated on"), "moon.zzz", SnapshotFormat.date(snapshot.hibernatedAt))
                        Row(L("Archive"), "archivebox", SnapshotFormat.size(snapshot.archiveSize))
                        Row(L("Shared files"), "square.stack.3d.up", SnapshotFormat.size(snapshot.pooledBytes))
                        Row(L("App data"), "internaldrive", SnapshotFormat.size(snapshot.dataSize))
                        Row(L("Apps"), "app.badge", snapshot.apps.isEmpty ? "–" : snapshot.apps.map(\.name).joined(separator: L(", ")))
                        LabeledContent {
                            Text(snapshot.directory.path)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        } label: {
                            Label(L("Location"), systemImage: "folder")
                        }
                    }
                }
            } else {
                Section(L("Readiness")) {
                    if device.stoppedAVDName != nil {
                        Check(L("Booted"), "power", false)
                    } else if device.isAndroid {
                        Check(L("USB debugging authorized"), "hand.raised", device.paired)
                    } else if device.isSimulator {
                        Check(L("Booted"), "power", device.isAttached)
                    } else {
                        Check(L("Trusted"), "checkmark.shield", device.paired)
                        Check(L("Developer Mode"), "hammer", device.developerMode)
                        Check(L("Developer services"), "wrench.and.screwdriver", device.developerImage ?? (device.isReady ? true : nil))
                        Check("Wi-Fi", "wifi", device.wireless)
                        if device.isWired, let systemWifi = device.systemWifi {
                            SystemWifiToggle(udid: device.udid, enabled: systemWifi)
                        }
                    }
                    Row(L("Session"), "link", sessionTitle)
                }
            }
            if !device.isAndroid && !device.isSimulator && !device.isHibernated {
                Section(L("Remote access")) {
                    RemoteAddressField(device: device)
                }
            }
            if let display = screen.display {
                Section(L("Screen")) {
                    Row(L("Resolution"), "rectangle.dashed", "\(Int(display.pixelWidth)) × \(Int(display.pixelHeight)) px")
                    Row(L("Points"), "square.resize", "\(Int(display.pointWidth)) × \(Int(display.pointHeight)) @\(Int(display.pointScale))x")
                    Row(L("Source"), "video", screen.stream?.kind.title ?? "–")
                    Row(L("Frame rate"), "speedometer", screen.framesPerSecond.map { String(format: "%.0f fps", $0) } ?? "–")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var sessionTitle: String {
        switch device.session {
        case "open": L("Open")
        case "opening": L("Opening")
        case "failed": L("Failed")
        case "closed": L("Closed")
        default: device.session.capitalized
        }
    }
}

/// Finder's "Show this iPhone when on Wi-Fi": a second way over Wi-Fi that does not depend on this
/// app's own Wi-Fi pairing. It can only be changed while the device is on USB.
private struct SystemWifiToggle: View {
    let udid: String
    let enabled: Bool
    @State private var pending: Bool?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { pending ?? enabled }, set: { change(to: $0) })) {
                Label(L("Wi-Fi through macOS"), systemImage: "wifi.router")
            }
            .disabled(pending != nil)
            .help(L("Lets macOS reach this device over Wi-Fi as Finder and Xcode do, as a fallback when this app's own Wi-Fi pairing stops working."))
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
        .onChange(of: enabled) { _, _ in pending = nil }
    }

    private func change(to value: Bool) {
        pending = value
        error = nil
        Task {
            do {
                try await DeviceHub.shared.setSystemWifi(udid, enabled: value)
            } catch {
                self.error = String(describing: error)
                pending = nil
            }
        }
    }
}

/// Where to reach the device when it is away from this Mac's network, such as its Tailscale name.
/// The daemon connects to it with this app's own Wi-Fi pairing, so nothing on the Mac needs to
/// pretend the device is nearby.
private struct RemoteAddressField: View {
    let device: DeviceSummary
    @State private var draft = ""
    @State private var saving = false
    @State private var error: String?

    private var stored: String { device.remoteAddress ?? "" }
    private var trimmed: String { draft.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField(text: $draft, prompt: Text(L("iphone.tailnet.ts.net or 100.x.y.z"))) {
                    Label(L("Address"), systemImage: "globe")
                }
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit(save)
                .disabled(saving)
                if trimmed != stored {
                    Button(L("Save"), action: save).disabled(saving)
                } else if !stored.isEmpty {
                    Button(L("Clear")) { draft = ""; save() }.disabled(saving)
                }
            }
            Text(L("Its Tailscale name or address. The device is found there when it is away from this Wi-Fi, with Tailscale on both and the device joined to some Wi-Fi."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if device.wireless != true {
                Text(L("Connect the device with USB once so it is paired for Wi-Fi."))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
        .onAppear { draft = stored }
        .onChange(of: device.udid) { _, _ in draft = stored; error = nil }
        .onChange(of: device.remoteAddress) { _, _ in if !saving { draft = stored } }
    }

    private func save() {
        guard trimmed != stored else { return }
        let udid = device.udid
        let value = trimmed.isEmpty ? nil : trimmed
        saving = true
        error = nil
        Task {
            do {
                try await DeviceHub.shared.setRemoteAddress(udid, address: value)
            } catch {
                self.error = String(describing: error)
            }
            saving = false
        }
    }
}

/// A labelled value with a leading symbol, in the style of a settings row.
private struct Row: View {
    let title: String
    let systemImage: String
    let value: String

    init(_ title: String, _ systemImage: String, _ value: String) {
        self.title = title
        self.systemImage = systemImage
        self.value = value
    }

    var body: some View {
        LabeledContent {
            Text(value).textSelection(.enabled)
        } label: {
            Label(title, systemImage: systemImage)
        }
    }
}

private struct Check: View {
    let title: String
    let systemImage: String
    let value: Bool?

    init(_ title: String, _ systemImage: String, _ value: Bool?) {
        self.title = title
        self.systemImage = systemImage
        self.value = value
    }

    var body: some View {
        LabeledContent {
            switch value {
            case true?: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case false?: Image(systemName: "xmark.circle.fill").foregroundStyle(.orange)
            case nil: Text("–").foregroundStyle(.secondary)
            }
        } label: {
            Label(title, systemImage: systemImage)
        }
    }
}
