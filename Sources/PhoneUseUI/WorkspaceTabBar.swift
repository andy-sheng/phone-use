import SwiftUI

/// The side panel's tabs as symbols in one glass capsule across its top, as in Xcode's inspector.
struct WorkspaceTabBar: View {
    let tabs: [WorkspaceTab]
    let selection: WorkspaceTab.ID?
    var badgedTabs: Set<String> = []
    /// Limits the capsule in a panel as wide as the stage, which would set the symbols too far apart.
    var maxWidth: CGFloat = .infinity
    let select: (WorkspaceTab) -> Void
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs) { tab in
                WorkspaceTabButton(tab: tab, isSelected: tab.id == selection, isBadged: badgedTabs.contains(tab.id),
                                   namespace: namespace) { select(tab) }
            }
        }
        .animation(.smooth(duration: 0.2), value: selection)
        .padding(3)
        .glassCapsule()
        .frame(maxWidth: maxWidth)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }
}

private struct WorkspaceTabButton: View {
    let tab: WorkspaceTab
    let isSelected: Bool
    let isBadged: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Label(tab.title, systemImage: tab.systemImage)
                .labelStyle(.iconOnly)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(isSelected || isHovered ? .primary : .secondary)
                .overlay(alignment: .topTrailing) {
                    if isBadged {
                        Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 4, y: -2)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background {
                    if isSelected {
                        Capsule().fill(.primary.opacity(0.2)).matchedGeometryEffect(id: "selection", in: namespace)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(tab.placement == .window ? L("Show \(tab.title) window") : tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("workspace.tab.\(tab.id)")
    }
}
