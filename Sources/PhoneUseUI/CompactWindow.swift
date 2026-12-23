import AppKit
import Combine
import SwiftUI

/// Geometry of the compact window, which shows only the device frame and its controls.
enum CompactLayout {
    /// Space around the device frame.
    static let screenInsets = EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    /// The device controls below the frame, and the margin below them.
    static let controlsHeight: CGFloat = 50 + controlsBottomMargin
    static let controlsBottomMargin: CGFloat = 8
    /// The band just outside the device frame that scales the device when dragged.
    static let frameResizeThickness: CGFloat = 8
    static let navigationHeight: CGFloat = 52
    static let minimumSize = CGSize(width: 300, height: 420)
    /// The longest side of the device frame, so a large display does not get a giant phone.
    static let maximumFrameLength: CGFloat = 760
    /// Fraction of the visible screen the compact window may use.
    static let screenFraction: CGFloat = 0.9
    /// The side panel beside the device, including the margin at the window's edge.
    static let sidePanelWidth: CGFloat = 308
    static let sidePanelMargin: CGFloat = 8

    private static var insetSize: CGSize {
        CGSize(width: screenInsets.leading + screenInsets.trailing,
               height: screenInsets.top + screenInsets.bottom + controlsHeight)
    }

    /// The content size below the toolbar that fits the device frame snugly on a screen
    /// with `available` visible points, where `chromeHeight` is the title bar and toolbar.
    /// `frameLength` is the longest side the user chose for the frame, or nil for the default.
    /// `sidePanelWidth` is the width of a panel beside the device, or zero without one.
    /// A row of several devices measures its length as its height instead, and may grow as wide
    /// as the screen allows.
    static func stageSize(frameAspectRatio: CGFloat, available: CGSize, chromeHeight: CGFloat,
                          frameLength: CGFloat? = nil, sidePanelWidth: CGFloat = 0, isRow: Bool = false) -> CGSize {
        let inset = insetSize
        let longest = frameLength ?? maximumFrameLength
        let maxFrameWidth = min(isRow ? .greatestFiniteMagnitude : longest,
                                available.width * screenFraction - inset.width - sidePanelWidth)
        let maxFrameHeight = min(longest, available.height * screenFraction - chromeHeight - inset.height)
        var frameHeight = max(maxFrameHeight, 1)
        var frameWidth = frameHeight * frameAspectRatio
        if frameWidth > maxFrameWidth {
            frameWidth = max(maxFrameWidth, 1)
            frameHeight = frameWidth / frameAspectRatio
        }
        // The device keeps the minimum width of its own; the panel adds to it.
        return CGSize(width: max(minimumSize.width, (frameWidth + inset.width).rounded(.up)) + sidePanelWidth,
                      height: max(minimumSize.height - chromeHeight, (frameHeight + inset.height).rounded(.up)))
    }

    /// The longest side of the device frame that the stage fits into `stage`, or the height of a row.
    static func frameLength(inStage stage: CGSize, frameAspectRatio: CGFloat, sidePanelWidth: CGFloat = 0,
                            isRow: Bool = false) -> CGFloat {
        let inset = insetSize
        let width = max(min(stage.width - sidePanelWidth - inset.width, (stage.height - inset.height) * frameAspectRatio), 1)
        return isRow ? width / frameAspectRatio : max(width, width / frameAspectRatio)
    }
}

/// Where the compact window shows its side panel beside the device.
struct CompactSidePanelPlacement: Equatable {
    /// The side of the device the panel is on, or was on while it closes.
    var edge: HorizontalEdge = .trailing
    var isVisible = false
    /// Fixes the device's column while the window grows or shrinks around the panel, so the
    /// device keeps its size and place on screen.
    var columnWidth: CGFloat?

    var width: CGFloat { isVisible ? CompactLayout.sidePanelWidth : 0 }
}

/// Switches one window between the full workspace frame and a frame fitted to the device.
@MainActor
final class CompactWindowController: ObservableObject {
    weak var stage: NSView?
    @Published private(set) var isCompact = false
    @Published private(set) var isResizing = false
    @Published private(set) var sidePanel = CompactSidePanelPlacement()
    /// True when the app provides a side panel for the compact window.
    var supportsSidePanel = false
    /// True while the compact window shows several devices side by side. The size the user
    /// chooses is then the row's height, so the same size suits one phone or a row of them.
    var showsRow = false
    @Published private var unpinnedOrdering: (level: NSWindow.Level, behavior: NSWindow.CollectionBehavior)?
    var isPinned: Bool { unpinnedOrdering != nil }
    private var fullscreenExit: AnyCancellable?
    private var expandedFrame: NSRect?
    private struct WindowAppearance {
        let title: NSWindow.TitleVisibility
        let buttonVisibility: [(NSWindow.ButtonType, Bool)]
        let opaque: Bool
        let shadow: Bool
        let transparentTitlebar: Bool
        let separator: NSTitlebarSeparatorStyle
        let background: NSColor
        let fullSizeContent: Bool
    }

    private var expandedAppearance: WindowAppearance?
    private var revision = 0
    private var frameAspectRatio: CGFloat = 0.5
    private var liveResizeEnd: AnyCancellable?
    /// True while this controller sets the window frame itself, as opposed to the user.
    private var isSettingFrame = false
    /// Where a drag of the device frame's edge started, and the device and window then.
    private struct FrameDrag {
        let mouse: CGPoint
        let frameSize: CGSize
        let centerX: CGFloat
        let window: NSRect
    }

    private var frameDrag: FrameDrag?
    private let defaults: UserDefaults
    private static let frameLengthKey = "compact.frameLength"
    private static let sidePanelKey = "compact.showsSidePanel"

    /// The longest side of the device frame chosen by resizing the compact window, or nil
    /// for the largest that fits the screen.
    private(set) var preferredFrameLength: CGFloat? {
        didSet { defaults.set(preferredFrameLength.map(Double.init), forKey: Self.frameLengthKey) }
    }

    /// Whether the compact window shows its side panel, kept while the window is expanded.
    private(set) var prefersSidePanel: Bool {
        didSet { defaults.set(prefersSidePanel, forKey: Self.sidePanelKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        preferredFrameLength = (defaults.object(forKey: Self.frameLengthKey) as? Double).map { CGFloat($0) }
        prefersSidePanel = defaults.bool(forKey: Self.sidePanelKey)
    }

    /// Shows or hides the panel beside the device. The window grows or shrinks on the panel's
    /// side so the device stays where it is; the panel opens on whichever side has room.
    func setSidePanelVisible(_ visible: Bool, reduceMotion: Bool) {
        // The device's place is known only once the window has its frame.
        guard !isResizing else { return }
        prefersSidePanel = visible
        guard isCompact, supportsSidePanel, visible != sidePanel.isVisible, let window = stage?.window,
              !window.styleMask.contains(.fullScreen) else { return }
        let centerX = deviceCenterX(in: window)
        var next = sidePanel
        next.isVisible = visible
        if visible {
            let column = compactFrame(in: window, ratio: frameAspectRatio, centerX: centerX,
                                      sidePanel: CompactSidePanelPlacement())
            next.edge = sidePanelEdge(besides: column, in: visibleFrame(of: window))
        }
        let target = compactFrame(in: window, ratio: frameAspectRatio, centerX: centerX, sidePanel: next)
        next.columnWidth = target.width - next.width
        frameDrag = nil
        isResizing = true
        let duration = window.animationResizeTime(target)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: duration)) {
            sidePanel = next
        }
        resizeWindow(window, to: target, reduceMotion: reduceMotion)
    }

    /// The side with room for the panel next to the device's `column`, preferring the trailing one.
    private func sidePanelEdge(besides column: NSRect, in visible: NSRect) -> HorizontalEdge {
        let trailingRoom = visible.maxX - column.maxX
        let leadingRoom = column.minX - visible.minX
        if trailingRoom >= CompactLayout.sidePanelWidth { return .trailing }
        if leadingRoom >= CompactLayout.sidePanelWidth { return .leading }
        return trailingRoom >= leadingRoom ? .trailing : .leading
    }

    /// The device's horizontal center on screen, beside the side panel if one is shown.
    private func deviceCenterX(in window: NSWindow) -> CGFloat {
        let frame = window.frame
        guard sidePanel.isVisible else { return frame.midX }
        let column = frame.width - sidePanel.width
        return sidePanel.edge == .leading ? frame.maxX - column / 2 : frame.minX + column / 2
    }

    /// Keeps the window in front of other apps' windows, whether it is full or compact. Pinning
    /// leaves the window's size and mode alone, and the window stays pinned across both.
    func togglePin() {
        guard let window = stage?.window, !window.styleMask.contains(.fullScreen) else { return }
        setPinned(!isPinned, in: window)
    }

    private func setPinned(_ pinned: Bool, in window: NSWindow) {
        if pinned, unpinnedOrdering == nil {
            let behavior = window.collectionBehavior
            unpinnedOrdering = (window.level, behavior)
            window.collectionBehavior = behavior
                .subtracting([.moveToActiveSpace, .fullScreenPrimary, .fullScreenNone, .primary, .auxiliary])
                .union([.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications])
            window.level = .floating
            window.orderFront(nil)
        } else if !pinned, let unpinnedOrdering {
            window.level = unpinnedOrdering.level
            window.collectionBehavior = unpinnedOrdering.behavior
            self.unpinnedOrdering = nil
        }
    }

    func setCompact(_ compact: Bool, frameAspectRatio: CGFloat, reduceMotion: Bool) {
        guard compact != isCompact, let stage, let window = stage.window else { return }
        if compact, window.styleMask.contains(.fullScreen) {
            guard fullscreenExit == nil else { return }
            fullscreenExit = NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification, object: window)
                .first()
                .sink { [weak self] _ in
                    self?.fullscreenExit = nil
                    self?.setCompact(true, frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
                }
            window.toggleFullScreen(nil)
            return
        }
        if compact, expandedFrame == nil { expandedFrame = window.frame }
        self.frameAspectRatio = frameAspectRatio
        frameDrag = nil

        // Measure before the sidebar or inspector moves. The compact window closes around
        // the preview even when the user has dragged either divider away from its default.
        let centerX = window.convertToScreen(stage.convert(stage.bounds, to: nil)).midX
        var nextSidePanel = CompactSidePanelPlacement(edge: sidePanel.edge)
        if compact, prefersSidePanel, supportsSidePanel {
            let column = compactFrame(in: window, ratio: frameAspectRatio, centerX: centerX,
                                      sidePanel: CompactSidePanelPlacement())
            nextSidePanel.edge = sidePanelEdge(besides: column, in: visibleFrame(of: window))
            nextSidePanel.isVisible = true
        }
        let target = compact
            ? compactFrame(in: window, ratio: frameAspectRatio, centerX: centerX, sidePanel: nextSidePanel)
            : expandedFrame
        updateAppearance(in: window, compact: compact)
        liveResizeEnd = compact
            ? NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification, object: window)
                .sink { [weak self] _ in self?.windowDidEndLiveResize() }
            : nil
        let resize = !window.styleMask.contains(.fullScreen) && target != nil
        isResizing = resize
        let duration = target.map { window.animationResizeTime($0) } ?? 0.25
        withAnimation(reduceMotion ? nil : .easeInOut(duration: duration)) {
            isCompact = compact
            sidePanel = nextSidePanel
        }
        if resize, let target {
            resizeWindow(window, to: target, reduceMotion: reduceMotion)
        } else {
            revision += 1
            if !compact { expandedFrame = nil }
        }
    }

    private func updateAppearance(in window: NSWindow, compact: Bool) {
        if compact {
            let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let visibility = buttons.compactMap { type in window.standardWindowButton(type).map { (type, $0.isHidden) } }
            expandedAppearance = WindowAppearance(title: window.titleVisibility, buttonVisibility: visibility,
                                                  opaque: window.isOpaque, shadow: window.hasShadow,
                                                  transparentTitlebar: window.titlebarAppearsTransparent,
                                                  separator: window.titlebarSeparatorStyle, background: window.backgroundColor,
                                                  fullSizeContent: window.styleMask.contains(.fullSizeContentView))
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            for (type, _) in visibility { window.standardWindowButton(type)?.isHidden = true }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
        } else if let appearance = expandedAppearance {
            if !appearance.fullSizeContent { window.styleMask.remove(.fullSizeContentView) }
            window.titleVisibility = appearance.title
            for (type, hidden) in appearance.buttonVisibility { window.standardWindowButton(type)?.isHidden = hidden }
            window.isOpaque = appearance.opaque
            window.hasShadow = appearance.shadow
            window.backgroundColor = appearance.background
            window.titlebarAppearsTransparent = appearance.transparentTitlebar
            window.titlebarSeparatorStyle = appearance.separator
            expandedAppearance = nil
        }
    }

    func fit(frameAspectRatio: CGFloat, reduceMotion: Bool) {
        self.frameAspectRatio = frameAspectRatio
        guard isCompact, let window = stage?.window, !window.styleMask.contains(.fullScreen) else { return }
        let target = compactFrame(in: window, ratio: frameAspectRatio, centerX: deviceCenterX(in: window))
        resizeWindow(window, to: target, reduceMotion: reduceMotion)
    }

    /// Scales the device by dragging `edge` of its frame, like a window's edge. The edge follows
    /// the pointer at `mouse`, in screen coordinates, and the opposite edge stays where it is.
    /// Dragging the top or bottom edge keeps the device's center; a corner follows whichever
    /// of its two edges moved further.
    func dragFrameEdge(_ edge: CompactFrameEdge, to mouse: CGPoint, frameAspectRatio ratio: CGFloat) {
        frameAspectRatio = ratio
        guard isCompact, !isResizing, let window = stage?.window, !window.styleMask.contains(.fullScreen) else { return }
        let start = frameDrag ?? FrameDrag(mouse: mouse, frameSize: deviceFrameSize(inWindow: window.frame.size, ratio: ratio),
                                           centerX: deviceCenterX(in: window), window: window.frame)
        frameDrag = start
        let startHeight = start.frameSize.height
        var heights: [CGFloat] = []
        if edge.horizontal != 0 { heights.append((start.frameSize.width + edge.horizontal * (mouse.x - start.mouse.x)) / ratio) }
        if edge.vertical != 0 { heights.append(startHeight + edge.vertical * (mouse.y - start.mouse.y)) }
        let height = heights.max { abs($0 - startHeight) < abs($1 - startHeight) } ?? startHeight
        preferredFrameLength = showsRow ? max(height, 1) : max(height, 1) * max(ratio, 1)
        // The screen and the minimum window size may not allow the requested size.
        let size = compactFrame(in: window, ratio: ratio, centerX: start.centerX).size
        let width = deviceFrameSize(inWindow: size, ratio: ratio).width
        var target = compactFrame(in: window, ratio: ratio,
                                  centerX: start.centerX + edge.horizontal * (width - start.frameSize.width) / 2)
        let visible = visibleFrame(of: window)
        let y = edge.vertical > 0 ? start.window.minY : start.window.maxY - target.height
        target.origin.y = min(max(y, visible.minY), visible.maxY - target.height)
        // Drop any pending animated fit, which would otherwise undo the drag.
        revision += 1
        setFrame(target, of: window, animate: false)
        preferredFrameLength = fittedFrameLength(in: window, ratio: ratio)
    }

    func endFrameEdgeDrag() {
        frameDrag = nil
    }

    /// Scales the device frame by `factor`, as with dragging its edges.
    func scaleFrame(by factor: CGFloat, frameAspectRatio ratio: CGFloat, reduceMotion: Bool) {
        guard isCompact, let window = stage?.window else { return }
        preferredFrameLength = fittedFrameLength(in: window, ratio: ratio) * factor
        fit(frameAspectRatio: ratio, reduceMotion: reduceMotion)
    }

    /// Returns to the largest device frame that fits the screen.
    func resetFrameSize(frameAspectRatio: CGFloat, reduceMotion: Bool) {
        preferredFrameLength = nil
        fit(frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
    }

    /// Resizing the window by its edges scales the device as well. The window closes around
    /// the device again once the user lets go.
    private func windowDidEndLiveResize() {
        guard isCompact, !isResizing, !isSettingFrame, frameDrag == nil, let window = stage?.window,
              !window.styleMask.contains(.fullScreen) else { return }
        preferredFrameLength = fittedFrameLength(in: window, ratio: frameAspectRatio)
        fit(frameAspectRatio: frameAspectRatio,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func fittedFrameLength(in window: NSWindow, ratio: CGFloat) -> CGFloat {
        let size = deviceFrameSize(inWindow: window.frame.size, ratio: ratio)
        return showsRow ? size.height : max(size.width, size.height)
    }

    /// The device frame, or row of frames, a compact window of `size` fits around.
    private func deviceFrameSize(inWindow size: CGSize, ratio: CGFloat) -> CGSize {
        let stage = CGSize(width: size.width, height: size.height - CompactLayout.navigationHeight)
        let length = CompactLayout.frameLength(inStage: stage, frameAspectRatio: ratio, sidePanelWidth: sidePanel.width,
                                               isRow: showsRow)
        return ratio >= 1 && !showsRow
            ? CGSize(width: length, height: length / ratio)
            : CGSize(width: length * ratio, height: length)
    }

    private func visibleFrame(of window: NSWindow) -> NSRect {
        (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
    }

    /// The window frame that fits the device, centered at `centerX`, and the side panel beside it.
    private func compactFrame(in window: NSWindow, ratio: CGFloat, centerX: CGFloat,
                              sidePanel: CompactSidePanelPlacement? = nil) -> NSRect {
        let panel = sidePanel ?? self.sidePanel
        let visible = visibleFrame(of: window)
        let chrome = CompactLayout.navigationHeight
        let stageSize = CompactLayout.stageSize(frameAspectRatio: ratio, available: visible.size, chromeHeight: chrome,
                                                frameLength: preferredFrameLength, sidePanelWidth: panel.width,
                                                isRow: showsRow)
        let size = CGSize(width: stageSize.width, height: stageSize.height + chrome)
        let column = size.width - panel.width
        let minX = centerX - column / 2 - (panel.isVisible && panel.edge == .leading ? panel.width : 0)
        return NSRect(x: min(max(minX.rounded(), visible.minX), visible.maxX - size.width),
                      y: min(max(window.frame.maxY - size.height, visible.minY), visible.maxY - size.height),
                      width: size.width, height: size.height)
    }

    private func setFrame(_ frame: NSRect, of window: NSWindow, animate: Bool) {
        isSettingFrame = true
        defer { isSettingFrame = false }
        window.setFrame(frame, display: true, animate: animate)
    }

    private func resizeWindow(_ window: NSWindow, to frame: NSRect, reduceMotion: Bool) {
        revision += 1
        let current = revision
        // Give SwiftUI a layout pass to release the expanded minimum width before shrinking.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.revision == current else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            self.setFrame(frame, of: window, animate: !reduceMotion)
            guard self.revision == current else { return }
            self.isResizing = false
            self.sidePanel.columnWidth = nil
            if !self.isCompact { self.expandedFrame = nil }
        }
    }
}

/// An edge or corner of the device frame in the compact window.
enum CompactFrameEdge: CaseIterable {
    case top, bottom, leading, trailing, topLeading, topTrailing, bottomLeading, bottomTrailing

    /// How the frame's width changes as the pointer moves right: +1 on the trailing side.
    var horizontal: CGFloat {
        switch self {
        case .leading, .topLeading, .bottomLeading: -1
        case .trailing, .topTrailing, .bottomTrailing: 1
        case .top, .bottom: 0
        }
    }

    /// How the frame's height changes as the pointer moves up on screen: +1 on the top side.
    var vertical: CGFloat {
        switch self {
        case .top, .topLeading, .topTrailing: 1
        case .bottom, .bottomLeading, .bottomTrailing: -1
        case .leading, .trailing: 0
        }
    }

    var pointerPosition: FrameResizePosition {
        switch self {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        case .topLeading: .topLeading
        case .topTrailing: .topTrailing
        case .bottomLeading: .bottomLeading
        case .bottomTrailing: .bottomTrailing
        }
    }
}

/// The compact window is transparent, so its own edges cannot be seen. A band just outside
/// the device frame acts as the window's border instead: dragging it scales the device, and
/// double-clicking it returns to the default size. The bezel keeps its edge gestures.
struct CompactFrameResizer: View {
    @ObservedObject var controller: CompactWindowController
    let frameAspectRatio: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let band = CompactLayout.frameResizeThickness
            // Corners reach in past the rounded bezel's outline, where it is easiest to grab.
            let corner = band + min(size.width, size.height) * 0.06
            ForEach(CompactFrameEdge.allCases, id: \.self) { edge in
                let rect = Self.rect(for: edge, in: size, band: band, corner: corner)
                region(edge)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(L("Device size"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                controller.scaleFrame(by: 1.1, frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
            case .decrement:
                controller.scaleFrame(by: 1 / 1.1, frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
            @unknown default:
                break
            }
        }
    }

    private func region(_ edge: CompactFrameEdge) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: edge.pointerPosition))
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    // The band moves with the window, so follow the pointer on screen.
                    .onChanged { _ in controller.dragFrameEdge(edge, to: NSEvent.mouseLocation, frameAspectRatio: frameAspectRatio) }
                    .onEnded { _ in controller.endFrameEdgeDrag() }
            )
            .onTapGesture(count: 2) {
                controller.resetFrameSize(frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
            }
            .help(L("Drag the border to resize the device; double-click to restore the default size"))
    }

    /// Where `edge`'s band lies, in the frame's coordinates: `band` wide outside the frame, with
    /// `corner`-sized squares at the corners.
    static func rect(for edge: CompactFrameEdge, in size: CGSize, band: CGFloat, corner: CGFloat) -> CGRect {
        let inner = corner - band
        let left = -band, right = size.width - inner, top = -band, bottom = size.height - inner
        switch edge {
        case .top: return CGRect(x: inner, y: -band, width: max(size.width - 2 * inner, 0), height: band)
        case .bottom: return CGRect(x: inner, y: size.height, width: max(size.width - 2 * inner, 0), height: band)
        case .leading: return CGRect(x: -band, y: inner, width: band, height: max(size.height - 2 * inner, 0))
        case .trailing: return CGRect(x: size.width, y: inner, width: band, height: max(size.height - 2 * inner, 0))
        case .topLeading: return CGRect(x: left, y: top, width: corner, height: corner)
        case .topTrailing: return CGRect(x: right, y: top, width: corner, height: corner)
        case .bottomLeading: return CGRect(x: left, y: bottom, width: corner, height: corner)
        case .bottomTrailing: return CGRect(x: right, y: bottom, width: corner, height: corner)
        }
    }
}

/// Locates the device stage in desktop coordinates before compacting the window.
struct WindowStageReader: NSViewRepresentable {
    let onStage: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        onStage(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
