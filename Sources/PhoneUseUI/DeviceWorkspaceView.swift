import AppKit
import PhoneUseKit
import SwiftUI

/// The navigation sidebar, the device stage and the side panel, all kept inside the window.
///
/// The panel is a column as high as the window, opposite the sidebar and looking like it, or a glass
/// card floating over the stage's bottom edge. Either way it lies over the stage rather than in a split
/// pane, and the stage's content is inset by it, so the device itself is never covered.
struct DeviceWorkspaceView<Sidebar: View, Detail: View, Panel: View>: View {
    var isCompact = false
    var isResizingWindow = false
    /// The width the compact window's side panel adds beside the device.
    var compactSidePanelWidth: CGFloat = 0
    let showsPanel: Bool
    var panelAtBottom = false
    /// A wide tool, such as a web inspector, remembers its own width apart from the other panels.
    var widePanel = false
    /// The button that shows and hides the panel, at the end of the title bar.
    var panelToggle: AnyView?
    @ViewBuilder var sidebar: Sidebar
    @ViewBuilder var detail: Detail
    @ViewBuilder var panel: Panel

    @AppStorage("inspector.width") private var storedInspectorWidth: Double = 400
    @AppStorage("inspector.wideWidth") private var storedWidePanelWidth: Double = 480
    @AppStorage("inspector.height") private var storedPanelHeight = 320.0
    @State private var dragStartHeight: CGFloat?
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var expandedSidebarWidth: CGFloat = 250
    @State private var dragStartWidth: CGFloat?

    static var previewMinimumWidth: CGFloat { 300 }
    static var panelMinimumWidth: CGFloat { 340 }
    /// Space between the card at the bottom and the edges of the stage.
    static var panelMargin: CGFloat { 10 }
    static var panelCornerRadius: CGFloat { 22 }
    // The native split view needs room for its platform-specific divider.
    private let dividerWidth = NSSplitView().dividerThickness

    private var detailMinimumWidth: CGFloat {
        Self.previewMinimumWidth + (showsPanel && !panelAtBottom ? Self.panelMinimumWidth : 0)
    }

    private var storedPanelWidth: Double {
        get { widePanel ? storedWidePanelWidth : storedInspectorWidth }
        nonmutating set {
            if widePanel { storedWidePanelWidth = newValue } else { storedInspectorWidth = newValue }
        }
    }

    /// The stored width, limited so the stage always keeps its minimum width.
    private func panelWidth(in available: CGFloat) -> CGFloat {
        let maximum = max(Self.panelMinimumWidth, available - Self.previewMinimumWidth)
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
        // The panel raises the minimum only once the window has grown around it.
        .frame(minWidth: isCompact || isResizingWindow
                   ? CompactLayout.minimumSize.width + (isResizingWindow ? 0 : compactSidePanelWidth) : 940,
               minHeight: isCompact || isResizingWindow ? CompactLayout.minimumSize.height - 60 : 680)
    }

    private var splitWorkspace: some View {
        GeometryReader { window in
            NavigationSplitView(columnVisibility: $columns) {
                sidebar
                    .scrollContentBackground(.hidden)
                    .background { ColumnGlass().ignoresSafeArea() }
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
                    let height = panelHeight(storedPanelHeight, available: available.size.height)
                    // Both edges share one branch, so moving the panel keeps its views, such as a
                    // connected web inspector, instead of building them again.
                    ZStack(alignment: panelAtBottom ? .bottom : .trailing) {
                        detail
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .safeAreaPadding(panelAtBottom ? .bottom : .trailing,
                                             showsPanel ? (panelAtBottom ? height + 2 * Self.panelMargin : width) : 0)
                        if showsPanel {
                            sidePanel(width: width, height: height, available: available.size)
                                .padding(panelAtBottom ? Self.panelMargin : 0)
                                .transition(.move(edge: panelAtBottom ? .bottom : .trailing).combined(with: .opacity))
                        }
                    }
                    .background {
                        if let panelToggle {
                            TitlebarPanelSection(width: showsPanel && !panelAtBottom ? width : 0, content: panelToggle)
                        }
                    }
                }
                .frame(minWidth: isCompact || isResizingWindow ? nil : detailMinimumWidth)
            }
        }
    }

    private func panelHeight(_ height: CGFloat, available: CGFloat) -> CGFloat {
        // Keep both the preview controls and the inspector usable when resizing the window.
        min(max(220, height), max(0, available - 220 - 2 * Self.panelMargin))
    }

    private func sidePanel(width: CGFloat, height: CGFloat, available: CGSize) -> some View {
        let card = RoundedRectangle(cornerRadius: panelAtBottom ? Self.panelCornerRadius : 0, style: .continuous)
        return panel
            .scrollContentBackground(.hidden)
            .padding(.top, panelAtBottom ? 6 : 0)
            .frame(width: panelAtBottom ? nil : width, height: panelAtBottom ? height : nil)
            .frame(maxWidth: panelAtBottom ? .infinity : nil, maxHeight: panelAtBottom ? nil : .infinity)
            .clipShape(card)
            .background {
                if panelAtBottom {
                    Color.clear.glassSurface(in: card)
                } else {
                    ColumnGlass().ignoresSafeArea()
                }
            }
            .overlay(alignment: panelAtBottom ? .top : .leading) { resizeHandle(available: available) }
    }

    /// Dragging the panel's edge that faces the device resizes it.
    private func resizeHandle(available: CGSize) -> some View {
        let vertical = panelAtBottom
        return Color.clear
            .frame(width: vertical ? nil : 8, height: vertical ? 8 : nil)
            .contentShape(Rectangle())
            .offset(x: vertical ? 0 : -4, y: vertical ? -4 : 0)
            .onHover { inside in
                if inside { (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        if vertical {
                            let start = dragStartHeight ?? panelHeight(storedPanelHeight, available: available.height)
                            dragStartHeight = start
                            storedPanelHeight = panelHeight(start - drag.translation.height, available: available.height)
                        } else {
                            let start = dragStartWidth ?? panelWidth(in: available.width)
                            dragStartWidth = start
                            storedPanelWidth = Double(start - drag.translation.width)
                            storedPanelWidth = Double(panelWidth(in: available.width))
                        }
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        dragStartHeight = nil
                    }
            )
            .accessibilityHidden(true)
    }
}

/// What both side columns lie on: glass that lets a little of the desktop through.
private struct ColumnGlass: View {
    var body: some View {
        ColumnMaterial()
            // On its own the material turns as bright as the desktop, too far from the stage beside it.
            .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.35))
    }
}

private struct ColumnMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The floating device and its two rows of controls share one transparent window, with an
/// optional translucent panel beside them.
struct CompactDeviceWorkspace<Actions: View, Stage: View, Controls: View, SidePanel: View>: View {
    let title: String
    let subtitle: String
    var occupant: DeviceOccupant?
    var sidePanelPlacement: CompactSidePanelPlacement
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let actions: Actions
    let stage: Stage
    let controls: Controls
    let sidePanel: SidePanel

    init(title: String, subtitle: String, occupant: DeviceOccupant? = nil,
         sidePanelPlacement: CompactSidePanelPlacement = CompactSidePanelPlacement(),
         @ViewBuilder actions: () -> Actions, @ViewBuilder stage: () -> Stage,
         @ViewBuilder controls: () -> Controls, @ViewBuilder sidePanel: () -> SidePanel) {
        self.title = title
        self.subtitle = subtitle
        self.occupant = occupant
        self.sidePanelPlacement = sidePanelPlacement
        self.actions = actions()
        self.stage = stage()
        self.controls = controls()
        self.sidePanel = sidePanel()
    }

    var body: some View {
        let placement = sidePanelPlacement
        HStack(spacing: 0) {
            if placement.isVisible && placement.edge == .leading {
                sidePanelSurface(edge: .leading)
            }
            deviceColumn
                .frame(width: placement.columnWidth)
            if placement.isVisible && placement.edge == .trailing {
                sidePanelSurface(edge: .trailing)
            }
        }
        // While the window grows or shrinks around the panel, the device keeps its place on
        // the side away from the panel.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placement.edge == .leading ? .trailing : .leading)
    }

    private func sidePanelSurface(edge: HorizontalEdge) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return sidePanel
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(shape)
            .compactPanelSurface(in: shape, reduceTransparency: reduceTransparency)
            .padding(edge == .leading ? .leading : .trailing, CompactLayout.sidePanelMargin)
            // Level with the navigation capsule above and the device controls below.
            .padding(.top, 6)
            .padding(.bottom, CompactLayout.controlsBottomMargin)
            .frame(width: CompactLayout.sidePanelWidth)
            .transition(.opacity)
    }

    private var deviceColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if let occupant {
                        AgentMarkView(mark: occupant.brand?.mark)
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
                .help(L("Drag to move the floating window"))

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

extension CompactDeviceWorkspace where SidePanel == EmptyView {
    init(title: String, subtitle: String, occupant: DeviceOccupant? = nil,
         @ViewBuilder actions: () -> Actions, @ViewBuilder stage: () -> Stage,
         @ViewBuilder controls: () -> Controls) {
        self.init(title: title, subtitle: subtitle, occupant: occupant, actions: actions, stage: stage,
                  controls: controls, sidePanel: { EmptyView() })
    }
}

private extension View {
    /// A see-through surface for the compact window's side panel: the desktop shows through,
    /// dimmed enough to keep text legible.
    @ViewBuilder
    func compactPanelSurface<S: InsettableShape>(in shape: S, reduceTransparency: Bool) -> some View {
        if reduceTransparency {
            background(.background, in: shape)
                .overlay(shape.strokeBorder(.separator, lineWidth: 0.5))
        } else if #available(macOS 26, *) {
            glassEffect(.clear.tint(.black.opacity(0.28)), in: shape)
                .environment(\.colorScheme, .dark)
        } else {
            background(.ultraThinMaterial, in: shape)
                .background(.black.opacity(0.28), in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                .environment(\.colorScheme, .dark)
        }
    }
}

struct AgentMarkView: View {
    let mark: DeviceOccupant.Brand.Mark?

    var body: some View {
        if let mark {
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

/// An agent's mark on its brand color with the outline and margins of a macOS app icon, for
/// command-line agents listed beside apps.
public struct AgentIcon: View {
    let brand: DeviceOccupant.Brand
    let size: CGFloat

    public init(brand: DeviceOccupant.Brand, size: CGFloat) {
        self.brand = brand
        self.size = size
    }

    public var body: some View {
        // The macOS icon grid: an 824 pt body with 185 pt corners on a 1024 pt canvas.
        let body = size * 824 / 1024
        AgentMarkView(mark: brand.mark)
            .foregroundStyle(brand.onFill)
            .frame(width: body * 0.62, height: body * 0.62)
            .frame(width: body, height: body)
            .background(brand.fill, in: RoundedRectangle(cornerRadius: body * 185 / 824, style: .continuous))
            .frame(width: size, height: size)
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
