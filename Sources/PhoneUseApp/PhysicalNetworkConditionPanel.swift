import PhoneUseKit
import SwiftUI

struct PhysicalNetworkConditionPanel: View {
    let device: DeviceSummary
    @State private var state: DeviceNetworkCondition?
    @State private var selection: String?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Network Conditions")).font(.headline)
            Text(L("The chosen profile affects the network of every app on this device."))
                .font(.callout).foregroundStyle(.secondary)
            if let state {
                if state.inUse {
                    let active = state.profiles.first { $0.id == state.activeProfile }
                    Text(active.map { L("Current profile: \($0.name)") } ?? L("The device is using another simulated condition"))
                    if !state.owned {
                        Text(L("End it on the device, or in the tool that started it, first."))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else if state.profiles.isEmpty {
                    Text(L("This device offers no network condition profiles."))
                } else {
                    Picker(L("Network profile"), selection: $selection) {
                        Text(L("Choose a profile")).tag(nil as String?)
                        ForEach(state.profiles) { profile in
                            Text(profile.name).tag(Optional(profile.id))
                        }
                    }
                }
                if let profile = state.profiles.first(where: { $0.id == (state.inUse ? state.activeProfile : selection) }) {
                    Text(profile.detail).font(.caption).textSelection(.enabled)
                }
            }
            if let error { Text(error).font(.callout).textSelection(.enabled) }
            HStack {
                if state?.owned == true {
                    Button(L("Restore Normal Network")) { Task { await perform { try await device.setNetworkCondition(nil) } } }
                } else {
                    Button(L("Apply to Device")) {
                        guard let selection else { return }
                        Task { await perform { try await device.setNetworkCondition(selection) } }
                    }.disabled(state?.inUse != false || selection == nil)
                }
                Button(L("Refresh")) { Task { await refresh() } }
                if busy { ProgressView().controlSize(.small) }
            }
            Spacer()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(busy)
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        await perform { try await device.networkCondition() }
    }

    @MainActor private func perform(_ operation: () async throws -> DeviceNetworkCondition) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await operation()
            state = result
            if !result.profiles.contains(where: { $0.id == selection }) {
                selection = result.profiles.first { $0.id == "SlowNetwork3GAverage" }?.id
            }
            error = nil
        } catch {
            state = nil
            self.error = error.localizedDescription
        }
    }
}
