import AppKit
import PhoneUseKit
import SwiftUI

/// The navigation sidebar, the device stage and a floating glass panel, all kept inside the window.
///
/// The panel floats over the stage's trailing edge instead of taking a split pane, so the stage
/// background runs beneath it and shows through the glass. The stage's content is inset by the
/// panel's width, so the device itself is never covered.
struct DeviceWorkspaceView<Sidebar: View, Detail: View, Panel: View>: View {
    var isCompact = false
    var isResizingWindow = false
    let showsPanel: Bool
    var panelAtBottom = false
    @ViewBuilder var sidebar: Sidebar
    @ViewBuilder var detail: Detail
    @ViewBuilder var panel: Panel

    @AppStorage("inspector.width") private var storedPanelWidth: Double = 400
    @AppStorage("inspector.height") private var storedPanelHeight = 320.0
    @State private var dragStartHeight: CGFloat?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var expandedSidebarWidth: CGFloat = 250
    @State private var dragStartWidth: CGFloat?

    static var previewMinimumWidth: CGFloat { 300 }
    static var panelMinimumWidth: CGFloat { 340 }
    /// Space between the floating panel and the edges of the stage.
    static var panelMargin: CGFloat { 10 }
    static var panelCornerRadius: CGFloat { 22 }
    // The native split view needs room for its platform-specific divider.
    private let dividerWidth = NSSplitView().dividerThickness

    private var detailMinimumWidth: CGFloat {
        Self.previewMinimumWidth + (showsPanel && !panelAtBottom ? Self.panelMinimumWidth + 2 * Self.panelMargin : 0)
    }

    /// The stored width, limited so the stage always keeps its minimum width.
    private func panelWidth(in available: CGFloat) -> CGFloat {
        let maximum = max(Self.panelMinimumWidth, available - Self.previewMinimumWidth - 2 * Self.panelMargin)
        return min(max(CGFloat(storedPanelWidth), Self.panelMinimumWidth), maximum)
    }

    var body: some View {
        Group {
            if isCompact {
                detail
                    .ignoresSafeArea(.container, edges: .top)
                    .containerBackground(.clear, for: .window)
                    .toolbar(removing: .title)
                    .toolbarVisibility(.hidden, for: .windowToolbar)
            } else {
                splitWorkspace
            }
        }
        .frame(minWidth: isCompact || isResizingWindow ? CompactLayout.minimumSize.width : 940,
               minHeight: isCompact || isResizingWindow ? CompactLayout.minimumSize.height - 60 : 680)
    }

    private var splitWorkspace: some View {
        GeometryReader { window in
            NavigationSplitView(columnVisibility: $columns) {
                sidebar
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                        if !isCompact && !isResizingWindow && width >= 220 { expandedSidebarWidth = width }
                    }
                    .navigationSplitViewColumnWidth(
                        min: isResizingWindow ? expandedSidebarWidth : 220, ideal: expandedSidebarWidth,
                        max: max(isResizingWindow ? expandedSidebarWidth : 220,
                                 window.size.width - detailMinimumWidth - dividerWidth)
                    )
            } detail: {
                GeometryReader { available in
                    let width = panelWidth(in: available.size.width)
                    VStack(spacing: 0) {
                        ZStack(alignment: .trailing) {
                            detail
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .safeAreaPadding(.trailing, showsPanel && !panelAtBottom ? width + 2 * Self.panelMargin : 0)
                            if showsPanel && !panelAtBottom {
                                floatingPanel(width: width, available: available.size.width)
                                    .padding(Self.panelMargin)
                                    .transition(.move(edge: .trailing).combined(with: .opacity))
                            }
                        }
                        if showsPanel && panelAtBottom {
                            let height = panelHeight(storedPanelHeight, available: available.size.height)
                            panel
                                .frame(maxWidth: .infinity)
                                .frame(height: height)
                                .background(.background)
                                .overlay(alignment: .top) { horizontalDivider(height: height, available: available.size.height) }
                                .transition(.move(edge: .bottom))
                        }
                    }
                }
                .frame(minWidth: isCompact || isResizingWindow ? nil : detailMinimumWidth)
            }
        }
    }

    private func panelHeight(_ height: CGFloat, available: CGFloat) -> CGFloat {
        // Keep both the preview controls and the inspector usable when resizing the window.
        min(max(180, height), max(0, available - 220))
    }

    private func horizontalDivider(height: CGFloat, available: CGFloat) -> some View {
        Divider()
            .frame(height: 8)
            .contentShape(Rectangle())
            .offset(y: -4)
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStartHeight ?? height
                    dragStartHeight = start
                    storedPanelHeight = panelHeight(start - drag.translation.height, available: available)
                }
                .onEnded { _ in dragStartHeight = nil })
            .accessibilityHidden(true)
    }

    private func floatingPanel(width: CGFloat, available: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.panelCornerRadius, style: .continuous)
        return panel
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .clipShape(shape)
            .glassSurface(in: shape)
            .overlay(alignment: .leading) { resizeHandle(available: available) }
    }

    /// Dragging the panel's leading edge resizes it.
    private func resizeHandle(available: CGFloat) -> some View {
        Color.clear
            .frame(width: 8)
            .contentShape(Rectangle())
            .offset(x: -4)
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStartWidth ?? panelWidth(in: available)
                        dragStartWidth = start
                        storedPanelWidth = Double(start - drag.translation.width)
                        storedPanelWidth = Double(panelWidth(in: available))
                    }
                    .onEnded { _ in dragStartWidth = nil }
            )
            .accessibilityHidden(true)
    }
}

/// The floating device and its two rows of controls share one transparent window.
struct CompactDeviceWorkspace<Actions: View, Stage: View, Controls: View>: View {
    let title: String
    let subtitle: String
    var occupant: DeviceOccupant? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder var actions: Actions
    @ViewBuilder var stage: Stage
    @ViewBuilder var controls: Controls

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if let occupant {
                        AgentMarkView(occupant: occupant)
                            .frame(width: 22, height: 22)
                            .accessibilityLabel(occupant.name)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.headline)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(occupant?.onFill.opacity(0.90) ?? Color.secondary)
                        }
                    }
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
                .help("拖动以移动小窗")

                actions
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuStyle(.borderlessButton)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 16)
            .padding(.trailing, 12)
            .padding(.vertical, 6)
            .foregroundStyle(occupant?.onFill ?? Color.primary)
            .tint(occupant?.onFill)
            .background { navigationBackground }
            .frame(maxWidth: 380)
            .padding(.horizontal, 16)
            .frame(height: CompactLayout.navigationHeight)

            stage
                .environment(\.showsDeviceFrameShadow, false)

            controls
        }
    }

    @ViewBuilder
    private var navigationBackground: some View {
        if let occupant {
            if reduceTransparency {
                Capsule().fill(occupant.fill)
            } else {
                Capsule().fill(.clear)
                    .glassCapsule()
                    .opacity(0.45)
                    .overlay {
                        Capsule().fill(LinearGradient(colors: [occupant.fill.opacity(0.52), occupant.fill.opacity(0.30)],
                                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                    }
                    .overlay {
                        Capsule().strokeBorder(.linearGradient(colors: [.white.opacity(0.30), .white.opacity(0.06)],
                                                              startPoint: .topLeading, endPoint: .bottomTrailing),
                                               lineWidth: 0.5)
                    }
            }
        } else {
            Capsule().fill(.clear).glassCapsule()
        }
    }
}

struct AgentMarkView: View {
    let occupant: DeviceOccupant

    var body: some View {
        if let mark = occupant.brand?.mark {
            markImage(mark)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "sparkle")
        }
    }

    private func markImage(_ mark: DeviceOccupant.Brand.Mark) -> Image {
        let name = "AgentMark-" + mark.rawValue
        // The native SwiftPM build system copies the catalog directory without compiling it.
        if let url = Bundle.module.url(forResource: mark.rawValue, withExtension: "svg",
                                       subdirectory: "AgentMarks.xcassets/\(name).imageset"),
           let image = NSImage(contentsOf: url) {
            return Image(nsImage: image)
        }
        return Image(name, bundle: .module)
    }
}

/// Wraps whole capsules into centered rows while keeping each control in the same view hierarchy.
struct DeviceControlBarLayout: Layout {
    let spacing: CGFloat

    private func rows(for width: CGFloat, subviews: Subviews) -> [[CGRect]] {
        var rows: [[CGRect]] = []
        var row: [CGRect] = []
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            var x = row.last.map { $0.maxX + spacing } ?? 0
            if !row.isEmpty, x + size.width > width {
                rows.append(row)
                row = []
                x = 0
            }
            row.append(CGRect(origin: CGPoint(x: x, y: 0), size: size))
        }
        if !row.isEmpty { rows.append(row) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.compactMap { $0.last?.maxX }.max() ?? 0
        let height = rows.reduce(CGFloat.zero) { $0 + ($1.map(\.height).max() ?? 0) }
        return CGSize(width: width, height: height + CGFloat(max(0, rows.count - 1)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var index = 0
        var y = bounds.minY
        for row in rows(for: bounds.width, subviews: subviews) {
            let left = bounds.midX - (row.last?.maxX ?? 0) / 2
            let height = row.map(\.height).max() ?? 0
            for rect in row {
                subviews[index].place(at: CGPoint(x: left + rect.midX, y: y + height / 2),
                                      anchor: .center, proposal: ProposedViewSize(rect.size))
                index += 1
            }
            y += height + spacing
        }
    }
}
