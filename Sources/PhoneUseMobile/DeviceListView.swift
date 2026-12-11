import PhoneUseRemote
import SwiftUI

/// The devices a paired Mac has; ready ones open full screen.
struct DeviceListView: View {
    @StateObject private var connection: MacConnection
    @Environment(\.scenePhase) private var scenePhase

    init(host: RemoteHost, store: HostStore) {
        _connection = StateObject(wrappedValue: MacConnection(host: host, store: store))
    }

    var body: some View {
        List {
            switch connection.state {
            case .connecting:
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在连接 \(connection.hostName)…").foregroundStyle(.secondary)
                }
            case .failed(let message):
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("重新连接", action: connection.connect)
                        .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 4)
            case .connected:
                if !connection.hasDeviceList {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取设备…").foregroundStyle(.secondary)
                    }
                } else if connection.devices.isEmpty {
                    Text("Mac 上没有设备。用 USB 或 Wi-Fi 连接 iPhone、Android 设备，或启动模拟器。")
                        .foregroundStyle(.secondary)
                }
            }
            let ready = connection.devices.filter(\.isReady)
            if !ready.isEmpty {
                Section("可以查看") {
                    ForEach(ready) { device in
                        Button { connection.open(device) } label: { DeviceRow(device: device) }
                            .foregroundStyle(.primary)
                    }
                }
            }
            let others = connection.devices.filter { !$0.isReady }
            if !others.isEmpty {
                Section {
                    ForEach(others) { DeviceRow(device: $0) }
                } header: {
                    Text("未就绪")
                } footer: {
                    Text("这些设备需要先在 Mac 上完成信任、配对或启动。")
                }
            }
        }
        .navigationTitle(connection.hostName)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { connection.connect() }
        .onAppear { if connection.state != .connected { connection.connect() } }
        .onDisappear { connection.disconnect() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { connection.resume() }
        }
        .fullScreenCover(item: $connection.screen) { _ in
            RemoteScreenView(connection: connection)
        }
        .overlay(alignment: .bottom) {
            if connection.screen == nil, let notice = connection.notice { NoticeView(text: notice) }
        }
    }
}

private struct DeviceRow: View {
    let device: RemoteDevice

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(device.isReady ? Color.accentColor : .secondary)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if device.isReady { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        switch (device.platform, device.connection) {
        case (.android, _): "candybarphone"
        case (.ios, "simulator"): "iphone.gen3"
        default: device.productType?.hasPrefix("iPad") == true ? "ipad" : "iphone"
        }
    }

    private var detail: String {
        var parts: [String] = []
        let system = device.platform == .android ? "Android" : (device.productType?.hasPrefix("iPad") == true ? "iPadOS" : "iOS")
        if let version = device.osVersion, !version.isEmpty { parts.append("\(system) \(version)") }
        parts.append(connectionName)
        if !device.isReady { parts.append(device.error ?? stateName) }
        return parts.joined(separator: " · ")
    }

    private var connectionName: String {
        switch device.connection {
        case "usb": "USB"
        case "network": "Wi-Fi"
        case "simulator": "模拟器"
        case "emulator": "模拟器"
        default: device.connection
        }
    }

    private var stateName: String {
        switch device.state {
        case "untrusted": "等待信任"
        case "developerModeOff": "未开启开发者模式"
        case "developerImageMissing": "缺少开发者磁盘映像"
        case "unauthorized": "等待 USB 调试授权"
        case "offline", "disconnected": "未连接"
        default: device.state
        }
    }
}

struct NoticeView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
