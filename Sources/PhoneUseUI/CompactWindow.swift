import AppKit
import Combine
import SwiftUI

/// Geometry of the compact window, which shows only the device frame and its controls.
enum CompactLayout {
    /// Space around the device frame.
    static let screenInsets = EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    /// The device controls below the frame, followed by the handle that resizes the window.
    static let controlsHeight: CGFloat = 50 + resizeHandleHeight
    static let resizeHandleHeight: CGFloat = 16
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
    static func stageSize(frameAspectRatio: CGFloat, available: CGSize, chromeHeight: CGFloat,
                          frameLength: CGFloat? = nil, sidePanelWidth: CGFloat = 0) -> CGSize {
        let inset = insetSize
        let longest = frameLength ?? maximumFrameLength
        let maxFrameWidth = min(longest, available.width * screenFraction - inset.width - sidePanelWidth)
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

    /// The longest side of the device frame that the stage fits into `stage`.
    static func frameLength(inStage stage: CGSize, frameAspectRatio: CGFloat, sidePanelWidth: CGFloat = 0) -> CGFloat {
        let inset = insetSize
        let width = max(min(stage.width - sidePanelWidth - inset.width, (stage.height - inset.height) * frameAspectRatio), 1)
        return max(width, width / frameAspectRatio)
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
    /// Where a drag of the resize handle started and the device frame's height then.
    private var handleDrag: (mouseY: CGFloat, frameHeight: CGFloat)?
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
        handleDrag = nil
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

    func togglePin(frameAspectRatio: CGFloat, reduceMotion: Bool) {
        if isCompact, let window = stage?.window {
            setPinned(!isPinned, in: window)
        } else {
            setCompact(true, frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion, pinOnEntry: true)
        }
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

    func setCompact(_ compact: Bool, frameAspectRatio: CGFloat, reduceMotion: Bool, pinOnEntry: Bool = false) {
        guard compact != isCompact, let stage, let window = stage.window else { return }
        if compact, window.styleMask.contains(.fullScreen) {
            guard fullscreenExit == nil else { return }
            fullscreenExit = NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification, object: window)
                .first()
                .sink { [weak self] _ in
                    self?.fullscreenExit = nil
                    self?.setCompact(true, frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion, pinOnEntry: pinOnEntry)
                }
            window.toggleFullScreen(nil)
            return
        }
        if compact, expandedFrame == nil { expandedFrame = window.frame }
        self.frameAspectRatio = frameAspectRatio
        handleDrag = nil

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
        setPinned(compact && pinOnEntry, in: window)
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

    /// Scales the device frame with the resize handle below it. The handle follows the pointer
    /// at `mouseY`, in screen coordinates, while the window keeps its top edge and center.
    func dragResizeHandle(to mouseY: CGFloat, frameAspectRatio ratio: CGFloat) {
        frameAspectRatio = ratio
        guard isCompact, !isResizing, let window = stage?.window, !window.styleMask.contains(.fullScreen) else { return }
        let start = handleDrag ?? (mouseY, fittedFrameLength(in: window, ratio: ratio) / max(ratio, 1))
        handleDrag = start
        let frameHeight = max(start.frameHeight + start.mouseY - mouseY, 1)
        preferredFrameLength = frameHeight * max(ratio, 1)
        let target = compactFrame(in: window, ratio: ratio, centerX: deviceCenterX(in: window))
        // Drop any pending animated fit, which would otherwise undo the drag.
        revision += 1
        setFrame(target, of: window, animate: false)
        // The screen and the minimum window size may not allow the requested size.
        preferredFrameLength = fittedFrameLength(in: window, ratio: ratio)
    }

    func endResizeHandleDrag() {
        handleDrag = nil
    }

    /// Scales the device frame by `factor`, as with the resize handle.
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
        guard isCompact, !isResizing, !isSettingFrame, handleDrag == nil, let window = stage?.window,
              !window.styleMask.contains(.fullScreen) else { return }
        preferredFrameLength = fittedFrameLength(in: window, ratio: frameAspectRatio)
        fit(frameAspectRatio: frameAspectRatio,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func fittedFrameLength(in window: NSWindow, ratio: CGFloat) -> CGFloat {
        let stage = CGSize(width: window.frame.width, height: window.frame.height - CompactLayout.navigationHeight)
        return CompactLayout.frameLength(inStage: stage, frameAspectRatio: ratio, sidePanelWidth: sidePanel.width)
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
                                                frameLength: preferredFrameLength, sidePanelWidth: panel.width)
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

/// The grabber below the compact window's controls. Dragging it down enlarges the device and
/// dragging it up shrinks it; double-clicking returns to the default size.
struct CompactResizeHandle: View {
    @ObservedObject var controller: CompactWindowController
    let frameAspectRatio: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false
    @State private var isDragging = false

    var body: some View {
        let active = isHovering || isDragging
        Capsule()
            .fill(.background.opacity(active ? 0.95 : 0.7))
            .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
            .frame(width: active ? 48 : 36, height: 5)
            .frame(maxWidth: 96, maxHeight: .infinity)
            .frame(height: CompactLayout.resizeHandleHeight)
            .contentShape(Rectangle())
            .animation(.smooth(duration: 0.15), value: active)
            .pointerStyle(.frameResize(position: .bottom))
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { _ in
                        isDragging = true
                        // The handle moves with the window, so follow the pointer on screen.
                        controller.dragResizeHandle(to: NSEvent.mouseLocation.y, frameAspectRatio: frameAspectRatio)
                    }
                    .onEnded { _ in
                        isDragging = false
                        controller.endResizeHandleDrag()
                    }
            )
            .onTapGesture(count: 2) {
                controller.resetFrameSize(frameAspectRatio: frameAspectRatio, reduceMotion: reduceMotion)
            }
            .help("上下拖动以缩放设备，双击恢复默认大小")
            .accessibilityElement()
            .accessibilityLabel("设备大小")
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
