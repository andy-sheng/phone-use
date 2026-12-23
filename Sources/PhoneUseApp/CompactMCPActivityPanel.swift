import AppKit
import PhoneUseUI
import SwiftUI

/// MCP calls in the compact window's translucent side panel: one dense row per call to follow
/// an agent at a glance, expanding to its arguments and result.
struct CompactMCPActivityPanel: View {
    @ObservedObject var activity: MCPActivityStore
    @Environment(\.dismissCompactPanel) private var dismiss
    @State private var expanded: Set<UUID> = []

    private var runningCount: Int { activity.calls.lazy.filter { $0.state == .running }.count }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.6)
            if activity.calls.isEmpty {
                emptyState
            } else {
                callList
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .foregroundStyle(.secondary)
                Text(L("MCP Calls"))
                    .font(.subheadline.weight(.semibold))
                if runningCount > 0 {
                    Text(L("\(runningCount) running"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.35), in: Capsule())
                } else if !activity.calls.isEmpty {
                    Text("\(activity.calls.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())

            PanelIconButton(L("Clear the history; calls in progress are not canceled"), systemImage: "trash") {
                activity.clear()
                expanded.removeAll()
            }
            .disabled(activity.calls.isEmpty)
            PanelIconButton(L("Close side panel (⌥⌘0)"), systemImage: "xmark") { dismiss() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 40)
    }

    private var callList: some View {
        ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(activity.calls) { call in
                    CompactMCPCallRow(call: call, isExpanded: expanded.contains(call.id)) {
                        if expanded.remove(call.id) == nil { expanded.insert(call.id) }
                    }
                }
            }
            .padding(8)
            .animation(.smooth(duration: 0.2), value: activity.calls.first?.id)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "terminal")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(L("No MCP Calls"))
                .font(.callout.weight(.medium))
            Text(L("When an agent calls a tool over MCP, its arguments and result appear here live."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct CompactMCPCallRow: View {
    let call: MCPActivityStore.Call
    let isExpanded: Bool
    let toggle: () -> Void
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) { summary }
                .buttonStyle(.plain)
                .accessibilityHint(isExpanded ? L("Hide details") : L("Show arguments and result"))
            if isExpanded { details }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { isHovering = $0 }
        .contextMenu {
            Button(L("Copy Tool Name")) { copy(call.name) }
            Button(L("Copy Arguments")) { copy(call.arguments) }
            if call.state != .running {
                Button(call.state == .failed ? L("Copy Error") : L("Copy Result")) { copy(call.result) }
            }
        }
    }

    private var background: Color {
        switch call.state {
        case .running: Color.accentColor.opacity(isHovering ? 0.24 : 0.16)
        case .failed: Color.red.opacity(isHovering ? 0.22 : 0.14)
        case .succeeded: Color.primary.opacity(isHovering ? 0.10 : 0.06)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                status.frame(width: 14, height: 14)
                Text(call.name)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                timing
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            Group {
                if !call.argumentSummary.isEmpty {
                    Text(call.argumentSummary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if !isExpanded, !call.result.isEmpty {
                    Text(call.result)
                        .font(.caption)
                        .foregroundStyle(call.state == .failed ? Color.red : Color.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.leading, 20)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(call.startedAt.formatted(date: .omitted, time: .standard) + " · " + call.device)
    }

    @ViewBuilder
    private var status: some View {
        switch call.state {
        case .running:
            ProgressView().controlSize(.mini)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private var timing: some View {
        if let elapsed = call.elapsed {
            Text(elapsed < 1 ? String(format: "%.0f ms", elapsed * 1000) : String(format: "%.2f s", elapsed))
        } else {
            Text(call.startedAt, style: .timer)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(call.device) · \(call.startedAt.formatted(date: .omitted, time: .standard))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            block(L("Arguments"), call.arguments)
            if call.state != .running {
                block(call.state == .failed ? L("Error") : L("Result"), call.result, failed: call.state == .failed)
            }
        }
        .padding(.leading, 20)
    }

    private func block(_ title: String, _ text: String, failed: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(failed ? Color.red : Color.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// A small round button for the panel's header, easy to hit over the translucent surface.
private struct PanelIconButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(isHovering && isEnabled ? 0.18 : 0.08), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
        .onHover { isHovering = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}
