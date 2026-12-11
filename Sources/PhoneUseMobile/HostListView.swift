import PhoneUseRemote
import SwiftUI

/// What the pairing sheet pairs with: a Mac found nearby, or one reached at an entered address.
enum PairingTarget: Identifiable {
    case nearby(NearbyMac)
    case address

    var id: String {
        switch self {
        case .nearby(let mac): "nearby:\(mac.id)"
        case .address: "address"
        }
    }

    var mac: NearbyMac? {
        if case .nearby(let mac) = self { mac } else { nil }
    }
}

/// Paired Macs, Macs nearby that can be paired with a code, and pairing by address.
struct HostListView: View {
    @EnvironmentObject private var store: HostStore
    @State private var pairing: PairingTarget?
    @State private var path: [String] = []
    @State private var removing: RemoteHost?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    if store.hosts.isEmpty {
                        Text("还没有配对的 Mac。在下方选择附近的 Mac，或输入 Mac 的 IP 地址进行配对。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.hosts) { host in
                        NavigationLink(value: host.hostID) {
                            HostRow(name: host.hostName, detail: detail(for: host), online: store.nearby(for: host) != nil)
                        }
                        .swipeActions {
                            Button("移除", role: .destructive) { removing = host }
                        }
                    }
                } header: {
                    Text("我的 Mac")
                }

                Section {
                    ForEach(store.unpairedNearby) { mac in
                        Button { pairing = .nearby(mac) } label: {
                            HStack {
                                HostRow(name: mac.name, detail: mac.pairingOpen ? "正在等待配对" : "在 Mac 上点“配对新的 iPhone…”",
                                        online: true)
                                Spacer()
                                Text("配对").foregroundStyle(.tint)
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                    if store.unpairedNearby.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在查找…").foregroundStyle(.secondary)
                        }
                    }
                    Button { pairing = .address } label: {
                        Label("输入 IP 地址配对…", systemImage: "keyboard")
                    }
                } header: {
                    Text("附近的 Mac")
                } footer: {
                    Text(store.browseError ?? "在 Mac 上打开 PhoneUse，进入“设置 › iPhone 远程”，开启远程访问。同一局域网的 Mac 会出现在这里；找不到时，可以输入 Mac 设置页显示的连接地址。配对后也可以通过 Tailscale 等 VPN 连接。")
                }
            }
            .navigationTitle("PhoneUse")
            .navigationDestination(for: String.self) { hostID in
                if let host = store.host(id: hostID) {
                    DeviceListView(host: host, store: store)
                }
            }
            .sheet(item: $pairing) { target in
                PairingView(mac: target.mac) { host in
                    pairing = nil
                    path = [host.hostID]
                }
            }
            .confirmationDialog("移除“\(removing?.hostName ?? "")”？", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("移除", role: .destructive) {
                    if let removing { store.remove(removing) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("需要重新输入配对码才能再次连接这台 Mac。")
            }
        }
        .onAppear { store.startBrowsing() }
    }

    private func detail(for host: RemoteHost) -> String {
        if store.nearby(for: host) != nil { return "在附近" }
        if let entered = host.enteredAddress { return "通过 \(entered.formatted(defaultPort: host.port))" }
        return host.addresses.first.map { "通过 \($0)" } ?? "不在附近"
    }
}

private struct HostRow: View {
    let name: String
    let detail: String
    let online: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.title2)
                .foregroundStyle(online ? Color.accentColor : .secondary)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Enter the 4-digit code the Mac shows, and for a Mac that is not found nearby, its address.
struct PairingView: View {
    /// Nil pairs with the Mac at an entered address.
    let mac: NearbyMac?
    let paired: (RemoteHost) -> Void
    @EnvironmentObject private var store: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var error: String?
    @State private var working = false
    @FocusState private var focused: Bool
    /// Kept for the next attempt, which usually goes to the same Mac.
    @AppStorage("enteredAddress") private var address = ""
    @FocusState private var addressFocused: Bool

    private var enteredAddress: RemoteAddress? { RemoteAddress(address) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Image(systemName: mac == nil ? "network" : "desktopcomputer.and.arrow.down")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                    .padding(.top, 32)
                VStack(spacing: 6) {
                    Text(mac.map { "与“\($0.name)”配对" } ?? "通过 IP 地址配对").font(.title3.weight(.semibold))
                    Text(mac == nil
                         ? "在 Mac 上打开 PhoneUse 设置 › iPhone 远程，点“配对新的 iPhone…”，然后输入那里显示的连接地址和 4 位数字。"
                         : "在 Mac 上打开 PhoneUse 设置 › iPhone 远程，点“配对新的 iPhone…”，然后输入显示的 4 位数字。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if mac == nil {
                    TextField("例如 192.168.1.5:52345", text: $address)
                        .focused($addressFocused)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        .onSubmit { focused = true }
                        .font(.title3.monospaced())
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 12)
                        .padding(.horizontal, 14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                        .disabled(working)
                        .accessibilityLabel("Mac 的地址")
                }
                CodeField(code: $code, focused: $focused)
                    .disabled(working)
                    .onChange(of: code) { _, value in
                        let digits = String(value.filter(\.isNumber).prefix(RemotePairing.codeLength))
                        if digits != value { code = digits }
                        if digits.count == RemotePairing.codeLength, mac != nil || enteredAddress?.port != nil { submit() }
                    }
                if working {
                    ProgressView("正在配对…")
                } else {
                    if let error {
                        Text(error).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
                    }
                    Button("配对", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(code.count < RemotePairing.codeLength
                                  || (mac == nil && address.trimmingCharacters(in: .whitespaces).isEmpty))
                }
                Spacer()
            }
            .padding(.horizontal, 28)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .onAppear {
            if mac == nil, enteredAddress?.port == nil { addressFocused = true } else { focused = true }
        }
        .presentationDetents([.large])
    }

    private func submit() {
        guard !working else { return }
        if mac == nil {
            guard let entered = enteredAddress else {
                error = "地址格式不正确，请输入 IP 地址或主机名加端口，例如 192.168.1.5:52345"
                addressFocused = true
                return
            }
            guard entered.port != nil else {
                error = "请在地址后加上端口，例如 \(RemoteAddress.format(host: entered.host, port: 52345))。端口显示在 Mac 上的 PhoneUse 设置 › iPhone 远程中。"
                addressFocused = true
                return
            }
        }
        working = true
        error = nil
        Task {
            do {
                let host: RemoteHost
                if let mac {
                    host = try await store.pair(with: mac, code: code)
                } else if let entered = enteredAddress {
                    host = try await store.pair(address: entered, code: code)
                } else {
                    throw RemoteError.rejected("地址格式不正确")
                }
                paired(host)
            } catch {
                self.error = String(describing: error)
                code = ""
                // The field is disabled while working; enable it before it can take focus again.
                working = false
                focused = true
            }
            working = false
        }
    }
}

/// Four boxes over a hidden number field.
private struct CodeField: View {
    @Binding var code: String
    var focused: FocusState<Bool>.Binding

    var body: some View {
        ZStack {
            TextField("", text: $code)
                .focused(focused)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .foregroundStyle(.clear)
                .tint(.clear)
                .frame(width: 1, height: 1)
                .opacity(0.02)
            HStack(spacing: 14) {
                ForEach(0..<RemotePairing.codeLength, id: \.self) { index in
                    let digits = Array(code)
                    Text(index < digits.count ? String(digits[index]) : "")
                        .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                        .frame(width: 56, height: 68)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(index == digits.count ? Color.accentColor : .clear, lineWidth: 2)
                        }
                }
            }
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused.wrappedValue = true }
        .accessibilityElement()
        .accessibilityLabel("配对码")
        .accessibilityValue(code)
    }
}
