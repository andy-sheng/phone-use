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
            Section("Device") {
                Row("Name", "tag", device.name)
                Row("Platform", device.deviceIcon, device.platformName)
                Row("Model", "cpu", device.modelName ?? "–")
                Row("System", "gearshape", device.osDescription ?? "–")
                Row("Build", "hammer", device.buildVersion ?? "–")
                Row("Connection", device.isSimulator ? "macbook" : device.isHibernated ? "moon.zzz" : device.isWired ? "cable.connector" : "wifi",
                    device.connectionDescription)
                LabeledContent {
                    Text(device.deviceIdentifier)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .multilineTextAlignment(.trailing)
                } label: {
                    Label(device.isAndroid ? "Serial" : device.isHibernated ? "Snapshot" : "UDID", systemImage: "number")
                }
            }
            if device.isHibernated {
                if let snapshot = SimulatorSnapshots.snapshot(for: device) {
                    Section("Snapshot") {
                        Row("Hibernated", "moon.zzz", SnapshotFormat.date(snapshot.hibernatedAt))
                        Row("Archive", "archivebox", SnapshotFormat.size(snapshot.archiveSize))
                        Row("Shared files", "square.stack.3d.up", SnapshotFormat.size(snapshot.pooledBytes))
                        Row("App data", "internaldrive", SnapshotFormat.size(snapshot.dataSize))
                        Row("Apps", "app.badge", snapshot.apps.isEmpty ? "–" : snapshot.apps.map(\.name).joined(separator: ", "))
                        LabeledContent {
                            Text(snapshot.directory.path)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        } label: {
                            Label("Location", systemImage: "folder")
                        }
                    }
                }
            } else {
                Section("Readiness") {
                    if device.isAndroid {
                        Check("USB debugging authorized", "hand.raised", device.paired)
                    } else if device.isSimulator {
                        Check("Booted", "power", device.isAttached)
                    } else {
                        Check("Trusted", "checkmark.shield", device.paired)
                        Check("Developer Mode", "hammer", device.developerMode)
                        Check("Developer services", "wrench.and.screwdriver", device.developerImage ?? (device.isReady ? true : nil))
                        Check("Wi-Fi", "wifi", device.wireless)
                        if device.isWired, let systemWifi = device.systemWifi {
                            SystemWifiToggle(udid: device.udid, enabled: systemWifi)
                        }
                    }
                    Row("Session", "link", device.session.capitalized)
                }
            }
            if !device.isAndroid && !device.isSimulator && !device.isHibernated {
                Section("Remote access") {
                    RemoteAddressField(device: device)
                }
            }
            if let display = screen.display {
                Section("Screen") {
                    Row("Resolution", "rectangle.dashed", "\(Int(display.pixelWidth)) × \(Int(display.pixelHeight)) px")
                    Row("Points", "square.resize", "\(Int(display.pointWidth)) × \(Int(display.pointHeight)) @\(Int(display.pointScale))x")
                    Row("Source", "video", screen.stream?.kind.rawValue ?? "–")
                    Row("Frame rate", "speedometer", screen.framesPerSecond.map { String(format: "%.0f fps", $0) } ?? "–")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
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
                Label("Wi-Fi through macOS", systemImage: "wifi.router")
            }
            .disabled(pending != nil)
            .help("Lets macOS reach this device over Wi-Fi as Finder and Xcode do, as a fallback when this app's own Wi-Fi pairing stops working.")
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
                TextField(text: $draft, prompt: Text("iphone.tailnet.ts.net or 100.x.y.z")) {
                    Label("Address", systemImage: "globe")
                }
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .onSubmit(save)
                .disabled(saving)
                if trimmed != stored {
                    Button("Save", action: save).disabled(saving)
                } else if !stored.isEmpty {
                    Button("Clear") { draft = ""; save() }.disabled(saving)
                }
            }
            Text("Its Tailscale name or address. The device is found there when it is away from this Wi-Fi, with Tailscale on both and the device joined to some Wi-Fi.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if device.wireless != true {
                Text("Connect the device with USB once so it is paired for Wi-Fi.")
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
