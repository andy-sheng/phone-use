import PhoneUseRemote
import SwiftUI

enum PairingTarget: Identifiable {
    case nearby(NearbyMac)
    case address(RemoteHost?)

    var id: String {
        switch self {
        case .nearby(let mac): "nearby:\(mac.id)"
        case .address(let host): "address:\(host?.hostID ?? "")"
        }
    }
}

/// Paired and nearby Macs in a sidebar, and the selected Mac's devices beside it. On iPad the
/// two sit side by side; on iPhone and in a narrow iPad window the sidebar is a list that opens
/// the Mac's devices.
struct HostListView: View {
    @EnvironmentObject private var store: HostStore
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var pairing: PairingTarget?
    @State private var selection: String?
    /// Like Settings on iPad, the sidebar stays in sight: it holds pairing and the Macs.
    @State private var columns = NavigationSplitViewVisibility.all
    /// The Mac shown last in this window, which iPad opens on again, like Mail its last mailbox.
    @SceneStorage("selectedHost") private var lastHostID: String?
    @StateObject private var windowScene = WindowScene()
    @State private var removing: RemoteHost?
    @State private var searching = true
    @State private var searchAttempt = 0

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $selection) {
                if store.hosts.isEmpty {
                    Section {
                        connectionCard
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                if let error = store.saveError {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                        Button("重新保存", action: store.save)
                    }
                }
                if !store.hosts.isEmpty {
                    pairedHosts
                }
                nearbyHosts
                if store.hosts.isEmpty && store.unpairedNearby.isEmpty && store.browseError == nil {
                    Section {
                        Label("打开 PhoneUse 设置，进入“iPhone 与 iPad”并开启远程访问。", systemImage: "gearshape")
                            .font(.subheadline)
                            .padding(.vertical, 4)
                        Label("点“配对新的 iPhone 或 iPad…”，在这里选择你的 Mac，输入 4 位配对码。", systemImage: "number")
                            .font(.subheadline)
                            .padding(.vertical, 4)
                    } header: {
                        Text("在 Mac 上准备配对")
                    }
                }
            }
            .mobileListStyle(centered: horizontalSizeClass == .compact)
            .navigationTitle("PhoneUse")
            .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 440)
            .alert("移除“\(removing?.hostName ?? "")”？", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { host in
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { store.remove(host) }
            } message: { _ in
                Text("移除后，需要重新输入配对码才能连接这台 Mac。")
            }
        } detail: {
            if let selection, let host = store.host(id: selection) {
                DeviceListView(host: host, store: store) { repair(host) }
                    // Another Mac, or a new pairing that replaces the session even when the
                    // Mac's ID is unchanged, starts a new connection.
                    .id("\(host.hostID) \(host.pairedAt.timeIntervalSinceReferenceDate)")
            } else {
                noSelection
            }
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(item: $pairing) { target in
            PairingView(target: target) { host in
                pairing = nil
                selection = host.hostID
            }
        }
        .background(WindowSceneReader(scene: windowScene, title: selection.flatMap(store.host(id:))?.hostName ?? ""))
        .onAppear {
            store.startBrowsing()
            selectLastHost()
        }
        .onChange(of: selection) { _, hostID in
            if let hostID { lastHostID = hostID }
        }
        .onChange(of: store.hosts.map(\.hostID)) { _, hostIDs in
            if let selection, !hostIDs.contains(selection) { self.selection = nil }
        }
        .task(id: searchAttempt) {
            // Bonjour keeps listening after the initial discovery indicator has settled.
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            searching = false
        }
    }

    /// Side by side, the detail opens on the Mac used last instead of an empty pane. A list
    /// alone starts at the Macs, as before.
    private func selectLastHost() {
        guard horizontalSizeClass == .regular, selection == nil else { return }
        selection = store.hosts.first { $0.hostID == lastHostID }?.hostID ?? store.hosts.first?.hostID
    }

    @ViewBuilder
    private var noSelection: some View {
        if store.hosts.isEmpty {
            ContentUnavailableView {
                Label("连接到 Mac", systemImage: ThisDevice.isPad ? "macbook.and.ipad" : "macbook.and.iphone")
            } description: {
                Text("在 Mac 上打开 PhoneUse 设置，进入“iPhone 与 iPad”并开启远程访问，然后在边栏中选择你的 Mac 配对。")
            }
        } else {
            ContentUnavailableView {
                Label("选择一台 Mac", systemImage: "desktopcomputer")
            } description: {
                Text("在边栏中选择一台 Mac，查看和操控它连接的设备。")
            }
        }
    }

    private var pairedHosts: some View {
        Section("我的 Mac") {
            ForEach(store.hosts) { host in
                let nearby = store.nearby(for: host)
                NavigationLink(value: host.hostID) {
                    HostRow(name: host.hostName, kind: RemoteMacKind(model: host.hostModel ?? nearby?.model, name: host.hostName),
                            detail: detail(for: host), nearby: nearby)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("移除", role: .destructive) { removing = host }
                    Button("重新配对") { repair(host) }.tint(MobileTheme.accent)
                }
                .contextMenu {
                    Button("重新配对", systemImage: "link") { repair(host) }
                    Button("移除", systemImage: "trash", role: .destructive) { removing = host }
                }
            }
        }
    }

    private func repair(_ host: RemoteHost) {
        if let mac = store.nearby(for: host) {
            pairing = .nearby(mac)
        } else {
            pairing = .address(host)
        }
    }

    private var nearbyHosts: some View {
        Section("附近的 Mac") {
            ForEach(store.unpairedNearby) { mac in
                if mac.hostID == nil {
                    HostRow(name: mac.name, kind: mac.kind, detail: "请先更新 Mac 上的 PhoneUse", nearby: mac)
                } else {
                    Button { pairing = .nearby(mac) } label: {
                        HostRow(name: mac.name, kind: mac.kind,
                                detail: mac.pairingOpen ? "已准备好配对" : "在 Mac 上点“配对新的 iPhone 或 iPad…”",
                                nearby: mac, canPair: true)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let error = store.browseError {
                VStack(alignment: .leading, spacing: 10) {
                    Label("无法查找局域网中的 Mac", systemImage: "wifi.exclamationmark")
                        .font(.headline)
                    Text(error).font(.subheadline).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack { discoveryActions }
                        VStack(alignment: .leading) { discoveryActions }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.vertical, 6)
            } else if store.unpairedNearby.isEmpty {
                // The same icon column as the address row below, so the two texts line up.
                HStack(spacing: 12) {
                    if searching {
                        ProgressView().frame(width: 24).accessibilityHidden(true)
                        Text("正在查找附近的 Mac…")
                    } else {
                        Image(systemName: "magnifyingglass").frame(width: 24).accessibilityHidden(true)
                        Text(store.hosts.isEmpty ? "暂未发现附近的 Mac" : "暂未发现其他 Mac")
                        Spacer(minLength: 0)
                        Button(action: refresh) {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("重新查找")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
            }
            Button { pairing = .address(nil) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "network").frame(width: 24)
                    Text("输入 IP 地址配对…").font(.body.weight(.medium))
                    Spacer(minLength: 0)
                    // Grey like the Mac rows' navigation chevrons above, not the button's tint.
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(.tertiaryLabel))
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder private var discoveryActions: some View {
        Button("打开设置") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
        Button("重新查找", action: refresh)
    }

    private func refresh() {
        searching = true
        searchAttempt += 1
        store.restartBrowsing()
    }

    private var connectionCard: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 9) {
                Text("连接到 Mac")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("接入同一局域网或用 USB 数据线连接，即可操控 Mac 上的设备。")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if dynamicTypeSize <= .xxLarge {
                Image(systemName: ThisDevice.isPad ? "macbook.and.ipad" : "macbook.and.iphone")
                    .font(.system(size: 54))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(MobileTheme.mint)
                    .frame(width: 96, height: 80)
                    .accessibilityHidden(true)
            }
        }
        .padding(22)
        .foregroundStyle(.white)
        .background(MobileTheme.headerGradient, in: RoundedRectangle(cornerRadius: 22))
    }

    private func detail(for host: RemoteHost) -> String {
        if let mac = store.nearby(for: host) { return mac.overUSB ? "已通过 USB 连接" : "在附近" }
        if let entered = host.enteredAddress { return entered.formatted(defaultPort: host.port) }
        return host.addresses.first ?? "不在附近"
    }
}

private struct HostRow: View {
    let name: String
    let kind: RemoteMacKind?
    let detail: String
    let nearby: NearbyMac?
    var canPair = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Beside the text while the Mac's name fits on one line next to it; under it otherwise.
        ViewThatFits(in: .horizontal) {
            row(pairBelow: dynamicTypeSize.isAccessibilitySize)
            row(pairBelow: true)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func row(pairBelow: Bool) -> some View {
        HStack(spacing: 14) {
            if !dynamicTypeSize.isAccessibilitySize {
                MacIcon(kind: kind, dimmed: nearby == nil)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(.headline)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let nearby {
                        Image(systemName: nearby.overUSB ? "cable.connector" : "wifi")
                            .accessibilityLabel(nearby.overUSB ? "USB" : "局域网")
                    }
                    Text(detail)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                // The hint may wrap beside the button; only the name has to fit on its line.
                .frame(minWidth: 0, idealWidth: pairBelow ? nil : 120, maxWidth: .infinity, alignment: .leading)
                if canPair && pairBelow { pairLabel.padding(.top, 3) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if canPair && !pairBelow { pairLabel }
        }
    }

    private var pairLabel: some View {
        Text("配对")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MobileTheme.accent)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .background(MobileTheme.accent.opacity(0.1), in: Capsule())
    }
}

struct PairingView: View {
    let target: PairingTarget
    let paired: (RemoteHost) -> Void
    @EnvironmentObject private var store: HostStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var code = ""
    @State private var address: String
    @State private var addressError: String?
    @State private var pairingError: String?
    @State private var working = false
    private enum Field { case address, code }
    @FocusState private var focused: Field?

    init(target: PairingTarget, paired: @escaping (RemoteHost) -> Void) {
        self.target = target
        self.paired = paired
        if case .address(let host?) = target {
            let saved = host.enteredAddress ?? host.addresses.first.map { RemoteAddress(host: $0, port: nil) }
            _address = State(initialValue: saved?.formatted(defaultPort: host.port) ?? "")
        } else {
            _address = State(initialValue: UserDefaults.standard.string(forKey: "enteredAddress") ?? "")
        }
    }

    private var mac: NearbyMac? {
        guard case .nearby(let initial) = target else { return nil }
        return store.nearby.first { $0.id == initial.id } ?? initial
    }

    private var enteredAddress: RemoteAddress? { RemoteAddress(address) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    instructions
                    if mac == nil { addressField }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("4 位配对码").font(.headline)
                        codeField
                        if let pairingError {
                            errorLabel(pairingError)
                                .task {
                                    // A fast rejection can arrive while the disabled field is still
                                    // resigning first responder. Restore focus after that transition.
                                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                                    if focused == nil { focused = .code }
                                }
                        } else if working {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("正在配对…")
                            }
                            .font(.subheadline)
                        } else {
                            Text("输入完整后自动配对。配对码 3 分钟内有效。")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !working && code.count == RemotePairing.codeLength {
                        Button("配对", action: submit)
                            .frame(maxWidth: .infinity)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    }
                }
                .disabled(working)
                .frame(maxWidth: 500, alignment: .leading)
                .padding(22)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("配对 Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(working)
                }
            }
        }
        .onAppear {
            focused = mac == nil && enteredAddress?.port == nil ? .address : .code
        }
        .interactiveDismissDisabled(working)
        .presentationDragIndicator(.visible)
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if !dynamicTypeSize.isAccessibilitySize {
                    MacIcon(kind: mac?.kind, size: 52)
                }
                Text(mac?.name ?? "通过 IP 地址配对")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
            }
            Text(mac?.pairingOpen == true
                 ? "输入 Mac 上显示的配对码。"
                 : "在 Mac 上打开 PhoneUse 设置，进入“iPhone 与 iPad”，点“配对新的 iPhone 或 iPad…”。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("连接地址").font(.headline)
            HStack(spacing: 4) {
                TextField("192.168.1.5:52345", text: $address)
                    .focused($focused, equals: .address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit {
                        guard validateAddress() else { return }
                        if code.count == RemotePairing.codeLength { submit() } else { focused = .code }
                    }
                    .font(.body.monospaced())
                    .accessibilityLabel("Mac 的连接地址")
                    .onChange(of: address) { _, _ in
                        addressError = nil
                        pairingError = nil
                    }
                if !address.isEmpty {
                    Button {
                        address = ""
                        focused = .address
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("清除连接地址")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)
            .frame(minHeight: 52)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(addressError != nil ? .red : focused == .address ? MobileTheme.accent : Color(.separator),
                                  lineWidth: focused == .address || addressError != nil ? 1.5 : 0.5)
                    .allowsHitTesting(false)
            }
            if let addressError {
                errorLabel(addressError)
            } else {
                Text("填写 Mac 显示的地址和端口，也可以使用 VPN 地址。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(.red)
            .onAppear { AccessibilityNotification.Announcement(message).post() }
    }

    /// A single editable field keeps keyboard input, pasting, AutoFill and VoiceOver native.
    private var codeField: some View {
        TextField("", text: $code)
            .focused($focused, equals: .code)
            .keyboardType(.numberPad)
            .textContentType(.oneTimeCode)
            .font(.title2)
            .foregroundStyle(.clear)
            .tint(.clear)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 56)
            .overlay {
                HStack(spacing: 10) {
                    ForEach(0..<RemotePairing.codeLength, id: \.self) { index in
                        let digits = Array(code)
                        let selected = focused == .code && index == digits.count
                        Text(index < digits.count ? String(digits[index]) : "–")
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(index < digits.count ? Color.primary : Color(.tertiaryLabel))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12)
                                    .strokeBorder(selected ? MobileTheme.accent : Color(.separator), lineWidth: selected ? 2 : 0.5)
                            }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { focused = .code })
            .accessibilityLabel("4 位数字配对码")
            .onChange(of: code) { _, value in
                let digits = value.compactMap { $0.wholeNumberValue }.filter { (0...9).contains($0) }
                let normalized = digits.prefix(RemotePairing.codeLength).map(String.init).joined()
                if code != normalized {
                    code = normalized
                    return
                }
                if !normalized.isEmpty { pairingError = nil }
                if normalized.count == RemotePairing.codeLength { submit() }
            }
    }

    private func validateAddress() -> Bool {
        if enteredAddress?.port != nil { return true }
        if let host = enteredAddress?.host {
            addressError = "请加上端口，例如 \(RemoteAddress.format(host: host, port: 52345))。"
        } else {
            addressError = "请输入 IP 地址或主机名和端口，例如 192.168.1.5:52345。"
        }
        focused = .address
        return false
    }

    private func submit() {
        guard !working, RemotePairing.isValidCode(code), mac != nil || validateAddress() else { return }
        focused = nil
        working = true
        pairingError = nil
        Task {
            defer { working = false }
            do {
                let host: RemoteHost
                if let mac {
                    host = try await store.pair(with: mac, code: code)
                } else if let entered = enteredAddress {
                    UserDefaults.standard.set(entered.formatted(), forKey: "enteredAddress")
                    host = try await store.pair(address: entered, code: code)
                } else {
                    return
                }
                paired(host)
            } catch {
                pairingError = String(describing: error)
                code = ""
            }
        }
    }
}
