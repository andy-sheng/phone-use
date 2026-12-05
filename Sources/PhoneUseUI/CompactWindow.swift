import AppKit
import Combine
import SwiftUI

/// Geometry of the compact window, which shows only the device frame and its controls.
enum CompactLayout {
    /// Space around the device frame.
    static let screenInsets = EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    /// The device controls below the frame.
    static let controlsHeight: CGFloat = 60
    static let navigationHeight: CGFloat = 52
    static let minimumSize = CGSize(width: 300, height: 420)
    /// The longest side of the device frame, so a large display does not get a giant phone.
    static let maximumFrameLength: CGFloat = 760
    /// Fraction of the visible screen the compact window may use.
    static let screenFraction: CGFloat = 0.9

    /// The content size below the toolbar that fits the device frame snugly on a screen
    /// with `available` visible points, where `chromeHeight` is the title bar and toolbar.
    static func stageSize(frameAspectRatio: CGFloat, available: CGSize, chromeHeight: CGFloat) -> CGSize {
        let insetWidth = screenInsets.leading + screenInsets.trailing
        let insetHeight = screenInsets.top + screenInsets.bottom + controlsHeight
        let maxFrameWidth = min(maximumFrameLength, available.width * screenFraction - insetWidth)
        let maxFrameHeight = min(maximumFrameLength, available.height * screenFraction - chromeHeight - insetHeight)
        var frameHeight = max(maxFrameHeight, 1)
        var frameWidth = frameHeight * frameAspectRatio
        if frameWidth > maxFrameWidth {
            frameWidth = max(maxFrameWidth, 1)
            frameHeight = frameWidth / frameAspectRatio
        }
        return CGSize(width: max(minimumSize.width, (frameWidth + insetWidth).rounded(.up)),
                      height: max(minimumSize.height - chromeHeight, (frameHeight + insetHeight).rounded(.up)))
    }
}

/// Switches one window between the full workspace frame and a frame fitted to the device.
@MainActor
final class CompactWindowController: ObservableObject {
    weak var stage: NSView?
    @Published private(set) var isCompact = false
    @Published private(set) var isResizing = false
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

        // Measure before the sidebar or inspector moves. The compact window closes around
        // the preview even when the user has dragged either divider away from its default.
        let centerX = window.convertToScreen(stage.convert(stage.bounds, to: nil)).midX
        let target = compact ? compactFrame(in: window, ratio: frameAspectRatio, centerX: centerX) : expandedFrame
        updateAppearance(in: window, compact: compact)
        setPinned(compact && pinOnEntry, in: window)
        let resize = !window.styleMask.contains(.fullScreen) && target != nil
        isResizing = resize
        let duration = target.map { window.animationResizeTime($0) } ?? 0.25
        withAnimation(reduceMotion ? nil : .easeInOut(duration: duration)) {
            isCompact = compact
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
        guard isCompact, let window = stage?.window, !window.styleMask.contains(.fullScreen) else { return }
        let target = compactFrame(in: window, ratio: frameAspectRatio, centerX: window.frame.midX)
        resizeWindow(window, to: target, reduceMotion: reduceMotion)
    }

    private func compactFrame(in window: NSWindow, ratio: CGFloat, centerX: CGFloat) -> NSRect {
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let chrome = CompactLayout.navigationHeight
        let stageSize = CompactLayout.stageSize(frameAspectRatio: ratio, available: visible.size, chromeHeight: chrome)
        let size = CGSize(width: stageSize.width, height: stageSize.height + chrome)
        return NSRect(x: min(max((centerX - size.width / 2).rounded(), visible.minX), visible.maxX - size.width),
                      y: min(max(window.frame.maxY - size.height, visible.minY), visible.maxY - size.height),
                      width: size.width, height: size.height)
    }

    private func resizeWindow(_ window: NSWindow, to frame: NSRect, reduceMotion: Bool) {
        revision += 1
        let current = revision
        // Give SwiftUI a layout pass to release the expanded minimum width before shrinking.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.revision == current else { return }
            window.contentView?.layoutSubtreeIfNeeded()
            window.setFrame(frame, display: true, animate: !reduceMotion)
            guard self.revision == current else { return }
            self.isResizing = false
            if !self.isCompact { self.expandedFrame = nil }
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
