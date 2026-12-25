import AppKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

@MainActor
final class WorkspaceLayoutTests: XCTestCase {
    func testSidebarAndWindowResizingKeepPanesAndPortraitPreviewInsideWindow() throws {
        try checkResizing(screenAspectRatio: 393.0 / 852.0)
    }

    func testSidebarAndWindowResizingKeepLandscapePreviewInsideWindow() throws {
        try checkResizing(screenAspectRatio: 852.0 / 393.0)
    }

    func testBottomInspectorSpansStageBelowPreviewAtMinimumAndExpandedSizes() throws {
        try checkResizing(screenAspectRatio: 393.0 / 852.0, panelAtBottom: true)
    }

    /// A rotated device moves the panel to the other edge; a live web inspector inside it must survive.
    func testMovingPanelBetweenEdgesKeepsItsViews() throws {
        _ = NSApplication.shared
        let panel = NSView()
        let lifetime = ViewLifetime()
        var fixture = LayoutFixture(showsPanel: true, panelAtBottom: false, screenAspectRatio: 393.0 / 852.0,
                                    sidebar: NSView(), panel: panel, screenLayer: CALayer(), lifetime: lifetime)
        let host = NSHostingView(rootView: fixture)
        host.frame.size = CGSize(width: 1280, height: 920)
        for bottom in [false, true, false] {
            fixture.panelAtBottom = bottom
            host.rootView = fixture
            layout(host)
            let panelRect = panel.convert(panel.bounds, to: host)
            let context = "bottom=\(bottom), panel=\(panelRect)"
            if bottom {
                XCTAssertGreaterThan(panelRect.width, panelRect.height, context)
            } else {
                XCTAssertGreaterThan(panelRect.height, panelRect.width, context)
            }
        }
        XCTAssertEqual(lifetime.makes, 1)
        XCTAssertEqual(lifetime.dismantles, 0)
    }

    /// The panel has one width for all its tabs. A web inspector, which moves beneath a landscape
    /// device, must come back at that width too, whatever an earlier version stored for it alone.
    func testPanelKeepsOneStoredWidthForEveryTab() throws {
        _ = NSApplication.shared
        let suite = "WorkspaceLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(420.0, forKey: "inspector.width")
        defaults.set(640.0, forKey: "inspector.wideWidth")
        let panel = NSView()
        var fixture = LayoutFixture(showsPanel: true, panelAtBottom: false, screenAspectRatio: 393.0 / 852.0,
                                    sidebar: NSView(), panel: panel, screenLayer: CALayer())
        let host = NSHostingView(rootView: fixture.defaultAppStorage(defaults))
        host.frame.size = CGSize(width: 1800, height: 1000)
        for bottom in [false, true, false] {
            fixture.panelAtBottom = bottom
            host.rootView = fixture.defaultAppStorage(defaults)
            layout(host)
            if !bottom { XCTAssertEqual(panel.convert(panel.bounds, to: host).width, 420, accuracy: 2) }
        }
        XCTAssertEqual(defaults.double(forKey: "inspector.width"), 420)
    }

    /// The toolbar ends where the title bar's section above the panel starts, so its buttons never lie
    /// over the panel. The compact window has no title bar and must not keep the section.
    func testTitlebarSectionIsAsWideAsThePanelBesideTheStage() throws {
        _ = NSApplication.shared
        let panel = NSView()
        var fixture = LayoutFixture(showsPanel: true, panelAtBottom: false, screenAspectRatio: 393.0 / 852.0,
                                    sidebar: NSView(), panel: panel, screenLayer: CALayer(),
                                    panelToggle: AnyView(Button("Panel") {}))
        let host = NSHostingView(rootView: fixture)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 920),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func section(_ change: (inout LayoutFixture) -> Void) -> [CGFloat] {
            change(&fixture)
            host.rootView = fixture
            layout(host)
            return window.titlebarAccessoryViewControllers.map(\.view.frame.width)
        }
        let button = TitlebarAccessoryAnchor.contentWidth
        XCTAssertEqual(try XCTUnwrap(section { _ in }.first), panel.frame.width, accuracy: 1)
        XCTAssertEqual(section { $0.showsPanel = false }, [button])
        XCTAssertEqual(section { $0.showsPanel = true; $0.panelAtBottom = true }, [button])
        XCTAssertEqual(section { $0.isCompact = true }, [])
        XCTAssertEqual(section { $0.isCompact = false; $0.panelAtBottom = false }.count, 1)
    }

    private func checkResizing(screenAspectRatio: CGFloat, panelAtBottom: Bool = false) throws {
        _ = NSApplication.shared
        let sidebar = NSView()
        let panel = NSView()
        let screenLayer = CALayer()
        var fixture = LayoutFixture(showsPanel: true, panelAtBottom: panelAtBottom, screenAspectRatio: screenAspectRatio,
                                    sidebar: sidebar, panel: panel, screenLayer: screenLayer)
        let host = NSHostingView(rootView: fixture)

        // Reuse the same hierarchy across panel toggles and shrinking back to the minimum
        // window size, as a retained divider position used to expand the entire navigation view.
        for showsPanel in [true, false, true] {
            fixture.showsPanel = showsPanel
            host.rootView = fixture
            for size in [CGSize(width: 1280, height: 920), CGSize(width: 940, height: 680),
                         CGSize(width: 1800, height: 1000), CGSize(width: 940, height: 680)] {
                host.frame.size = size
                layout(host)
                let navigation = try XCTUnwrap(splitViews(in: host).first)
                for sidebarWidth: CGFloat in [250, 480, 620, 220] {
                    navigation.setPosition(sidebarWidth, ofDividerAt: 0)
                    layout(host)

                    let splits = splitViews(in: host)
                    let context = "window=\(size), sidebar=\(sidebarWidth), panel=\(showsPanel), dividers=\(splits.map(\.dividerThickness))"
                    // Only the sidebar is a split; the panel lies over the stage.
                    XCTAssertEqual(splits.count, 1, context)
                    for split in splits {
                        assertContained(split.convert(split.bounds, to: host), in: host.bounds, context)
                    }
                    XCTAssertLessThanOrEqual(host.fittingSize.width, size.width + 1, context)

                    let surface = try XCTUnwrap(screenSurface(in: host))
                    let screenRect = surface.convert(surface.bounds, to: host)
                    assertContained(screenRect, in: host.bounds, context)
                    XCTAssertGreaterThan(screenRect.width, 0, context)
                    XCTAssertGreaterThan(screenRect.height, 0, context)
                    // AppKit rounds both dimensions to pixel boundaries independently.
                    XCTAssertEqual(screenRect.width, screenRect.height * screenAspectRatio,
                                   accuracy: 1 + screenAspectRatio, context)
                    let sidebarRect = sidebar.convert(sidebar.bounds, to: host)
                    XCTAssertGreaterThanOrEqual(screenRect.minX, sidebarRect.maxX, context)
                    if showsPanel {
                        let panelRect = panel.convert(panel.bounds, to: host)
                        assertContained(panelRect, in: host.bounds, context)
                        let margin = DeviceWorkspaceView<EmptyView, EmptyView, EmptyView>.panelMargin
                        XCTAssertGreaterThanOrEqual(panelRect.width, panelAtBottom ? 300 - 2 * margin : 340, context)
                        if panelAtBottom {
                            // The panel floats inside the stage like the trailing one, with the stage around it.
                            XCTAssertEqual(panelRect.maxX, host.bounds.maxX - margin, accuracy: 2, context)
                            XCTAssertEqual(panelRect.minX, sidebarRect.maxX + margin, accuracy: 2, context)
                            let bottomGap = host.isFlipped ? host.bounds.maxY - panelRect.maxY : panelRect.minY
                            XCTAssertEqual(bottomGap, margin, accuracy: 2, context)
                            let panelIsBelow = host.isFlipped ? screenRect.maxY <= panelRect.minY : panelRect.maxY <= screenRect.minY
                            XCTAssertTrue(panelIsBelow, context)
                            XCTAssertGreaterThanOrEqual(panelRect.height, 180, context)
                        } else {
                            XCTAssertLessThanOrEqual(screenRect.maxX, panelRect.minX, context)
                            XCTAssertEqual(panelRect.maxX, host.bounds.maxX, accuracy: 1, context)
                        }
                    }
                }
            }
        }
    }

    private func layout(_ host: NSView) {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        host.layoutSubtreeIfNeeded()
    }

    private func splitViews(in view: NSView) -> [NSSplitView] {
        let current = (view as? NSSplitView).map { [$0] } ?? []
        return current + view.subviews.flatMap { splitViews(in: $0) }
    }

    private func screenSurface(in view: NSView) -> ScreenSurface.SurfaceNSView? {
        if let surface = view as? ScreenSurface.SurfaceNSView { return surface }
        return view.subviews.lazy.compactMap { self.screenSurface(in: $0) }.first
    }

    private func assertContained(_ rect: CGRect, in bounds: CGRect, _ context: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(rect.minX, bounds.minX - 1, context, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, bounds.minY - 1, context, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, bounds.maxX + 1, context, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, bounds.maxY + 1, context, file: file, line: line)
    }
}

private struct LayoutFixture: View {
    var showsPanel: Bool
    var panelAtBottom: Bool
    let screenAspectRatio: CGFloat
    let sidebar: NSView
    let panel: NSView
    let screenLayer: CALayer
    var lifetime = ViewLifetime()
    var isCompact = false
    var panelToggle: AnyView?

    var body: some View {
        DeviceWorkspaceView(isCompact: isCompact, showsPanel: showsPanel, panelAtBottom: panelAtBottom,
                            panelToggle: panelToggle) {
            List { Text("NX732J") }
                .background(LayoutProbe(view: sidebar))
        } detail: {
            DeviceFrame(screenAspectRatio: screenAspectRatio) {
                ScreenSurface(screenLayer: screenLayer, acceptsInput: false,
                              onTouch: { _, _ in })
            }
            .padding(.top, 52)
            .padding(.bottom, 84)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } panel: {
            Color.clear
                .background(LayoutProbe(view: panel))
                .background(LifetimeProbe(lifetime: lifetime))
        }
    }
}

private final class ViewLifetime {
    var makes = 0
    var dismantles = 0
}

private struct LifetimeProbe: NSViewRepresentable {
    let lifetime: ViewLifetime
    func makeCoordinator() -> ViewLifetime { lifetime }
    func makeNSView(context: Context) -> NSView {
        lifetime.makes += 1
        return NSView()
    }
    func updateNSView(_ view: NSView, context: Context) {}
    static func dismantleNSView(_ view: NSView, coordinator: ViewLifetime) { coordinator.dismantles += 1 }
}

private struct LayoutProbe: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}
