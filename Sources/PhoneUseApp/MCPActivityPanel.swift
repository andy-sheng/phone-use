import SwiftUI

struct MCPActivityPanel: View {
    @ObservedObject var activity: MCPActivityStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("MCP Call History")).font(.headline)
                    Text(L("All devices · Last 200 calls · This run only"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { activity.clear() } label: { Label(L("Clear History"), systemImage: "trash") }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help(L("Clear the history; calls in progress are not canceled"))
                    .disabled(activity.calls.isEmpty)
            }
            .padding(16)
            Divider()
            if activity.calls.isEmpty {
                ContentUnavailableView(L("No MCP Calls"), systemImage: "terminal",
                    description: Text(L("When an agent calls a tool over MCP, its arguments, status and result appear here live.")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(activity.calls) { call in
                            MCPActivityRow(call: call)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct MCPActivityRow: View {
    let call: MCPActivityStore.Call
    @State private var expanded = false

    private var status: String {
        switch call.state {
        case .running: L("Running")
        case .succeeded: L("Finished")
        case .failed: L("Failed")
        }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("Arguments")).font(.caption).foregroundStyle(.secondary)
                detail(call.arguments)
                if call.state != .running {
                    Text(call.state == .failed ? L("Error") : L("Result")).font(.caption).foregroundStyle(.secondary)
                    detail(call.result)
                }
            }
            .padding(.top, 8)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    Text(call.name).font(.system(.callout, design: .monospaced).weight(.semibold))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if call.state == .running { ProgressView().controlSize(.mini) }
                    Text(status).font(.caption)
                        .foregroundStyle(call.state == .failed ? Color.red : Color.secondary)
                }
                Text(call.device).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack {
                    Text(call.startedAt, format: .dateTime.hour().minute().second())
                    if let elapsed = call.elapsed { Text(L("· \(String(format: "%.2f", elapsed)) sec")) }
                }
                .font(.caption2).foregroundStyle(.secondary)
                if !call.result.isEmpty {
                    Text(call.result).font(.caption).lineLimit(2)
                        .foregroundStyle(call.state == .failed ? Color.red : Color.secondary)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
