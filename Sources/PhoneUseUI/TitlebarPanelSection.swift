import AppKit
import SwiftUI

/// The part of the title bar above the trailing side panel. The window's toolbar ends where this
/// section starts, so its buttons stay beside the panel, as they do beside the sidebar.
///
/// SwiftUI's own `inspector` splits the toolbar too, but on macOS 27 it can lay itself out without
/// end while the window or the panel changes size, which AppKit answers with an exception.
struct TitlebarPanelSection: View, @MainActor Animatable {
    /// The panel's width, or zero while it is hidden and the section only holds its content.
    var width: CGFloat
    let content: AnyView

    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    var body: some View {
        Accessory(width: width, content: content)
            .accessibilityHidden(true)
    }

    private struct Accessory: NSViewRepresentable {
        let width: CGFloat
        let content: AnyView

        func makeNSView(context: Context) -> TitlebarAccessoryAnchor { TitlebarAccessoryAnchor() }

        func updateNSView(_ anchor: TitlebarAccessoryAnchor, context: Context) {
            anchor.update(width: width, content: content)
        }

        static func dismantleNSView(_ anchor: TitlebarAccessoryAnchor, coordinator: ()) { anchor.detach() }
    }
}

/// Follows its window, and gives it the title bar accessory for as long as it is part of it.
final class TitlebarAccessoryAnchor: NSView {
    static let contentWidth: CGFloat = 52
    private let accessory = NSTitlebarAccessoryViewController()
    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    /// In full screen the accessory's view moves to a window of its own, so it cannot tell.
    private weak var owner: NSWindow?

    init() {
        super.init(frame: .zero)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.contentWidth, height: 52))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        accessory.view = container
        accessory.layoutAttribute = .trailing
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(width: CGFloat, content: AnyView) {
        host.rootView = AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing))
        accessory.view.setFrameSize(NSSize(width: max(width.rounded(), Self.contentWidth), height: accessory.view.frame.height))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        owner = window
        window?.addTitlebarAccessoryViewController(accessory)
    }

    func detach() {
        guard let owner, let index = owner.titlebarAccessoryViewControllers.firstIndex(of: accessory) else { return }
        owner.removeTitlebarAccessoryViewController(at: index)
    }
}

/// Looks like a button of the window's toolbar, for the title bar beside it.
struct TitlebarButton: View {
    let title: String
    let systemImage: String
    var isBadged = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .labelStyle(.iconOnly)
                .font(.system(size: 16))
                .overlay(alignment: .topTrailing) {
                    if isBadged { Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 4, y: -2) }
                }
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassCapsule(interactive: true)
        .padding(.trailing, 8)
    }
}
