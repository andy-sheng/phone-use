import AppKit
import PhoneUseKit
import SwiftUI
import XCTest
@testable import PhoneUseUI

@MainActor
final class CompactLayoutTests: XCTestCase {
    private let chrome: CGFloat = 52

    func testPortraitPhoneFitsSnuglyAndCapsFrameLength() {
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        let stage = CompactLayout.stageSize(frameAspectRatio: ratio,
                                            available: CGSize(width: 1728, height: 1080), chromeHeight: chrome)
        let frame = frameSize(in: stage)
        XCTAssertEqual(frame.height, CompactLayout.maximumFrameLength, accuracy: 1)
        XCTAssertEqual(frame.width / frame.height, ratio, accuracy: 0.01)
        XCTAssertLessThan(stage.width, 500)
    }

    func testRotatingTheDeviceKeepsTheSameBezelThicknessAtActualSize() {
        let portrait = DeviceFrameStyle.iPhone.outerSize(screenWidth: 393, screenAspectRatio: 393.0 / 852)
        let landscape = DeviceFrameStyle.iPhone.outerSize(screenWidth: 852, screenAspectRatio: 852.0 / 393)
        XCTAssertEqual(portrait.width, landscape.height, accuracy: 0.001)
        XCTAssertEqual(portrait.height, landscape.width, accuracy: 0.001)
        XCTAssertEqual(landscape.width - 852, landscape.height - 393, accuracy: 0.001)
    }

    func testPadFrameKeepsStatusBarVisibleInBothOrientations() throws {
        for screen in [CGSize(width: 834, height: 1210), CGSize(width: 1210, height: 834)] {
            let ratio = screen.width / screen.height
            let size = DeviceFrameStyle.iPad.outerSize(screenWidth: screen.width, screenAspectRatio: ratio)
            XCTAssertEqual(size.width, screen.width + 92, accuracy: 0.01)
            XCTAssertEqual(size.height, screen.height + 92, accuracy: 0.01)
            let frame = DeviceFrame(screenAspectRatio: ratio, style: .iPad) { Color.white }
                .frame(width: size.width, height: size.height)
            let image = try XCTUnwrap(ImageRenderer(content: frame).cgImage)
            let bitmap = NSBitmapImageRep(cgImage: image)
            // Sample both ends of the status bar, 18 points in and 12 below the screen edge.
            for x in [46 + 18, Int(size.width) - 46 - 18] {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: 46 + 12)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(color.redComponent, 0.95)
            }
        }
    }

    func testStandbyAndLiveScreensUseTheSameBoundsInBothLayouts() async throws {
        _ = NSApplication.shared
        let model = ScreenModel()
        let stream = LayoutScreenStream()
        let device = try JSONDecoder().decode(DeviceSummary.self, from: Data(
            #"{"udid":"fixture","name":"iPhone","connection":"usb","state":"ready","session":"closed"}"#.utf8))
        var standbySurface: NSView?
        func preview(compact: Bool, live: Bool) -> some View {
            DeviceScreenView(screen: model, stream: live ? stream : nil, isCompact: compact) {
                DeviceStandbyView(device: device, isConnecting: false, status: nil, error: nil,
                                  connect: {}, cancel: {})
                    .background(WindowStageReader { standbySurface = $0 })
            }
        }

        let host = NSHostingController(rootView: preview(compact: false, live: false))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        for compact in [false, true] {
            let size = compact ? CGSize(width: 320, height: 620) : CGSize(width: 840, height: 800)
            window.setContentSize(size)
            host.rootView = preview(compact: compact, live: false)
            try await Task.sleep(for: .milliseconds(200))
            let standby = try XCTUnwrap(standbySurface)
            let standbyFrame = standby.convert(standby.bounds, to: nil)
            let viewportHeight = host.view.bounds.height
            XCTAssertGreaterThan(viewportHeight, 0)
            XCTAssertGreaterThan(standbyFrame.height, viewportHeight * 0.8)

            host.rootView = preview(compact: compact, live: true)
            try await Task.sleep(for: .milliseconds(200))
            let surface = try XCTUnwrap(stream.layer.superlayer?.delegate as? NSView)
            let liveFrame = surface.convert(surface.bounds, to: nil)
            XCTAssertEqual(standbyFrame.minX, liveFrame.minX, accuracy: 1)
            XCTAssertEqual(standbyFrame.minY, liveFrame.minY, accuracy: 1)
            XCTAssertEqual(standbyFrame.width, liveFrame.width, accuracy: 1)
            XCTAssertEqual(standbyFrame.height, liveFrame.height, accuracy: 1)
        }
    }

    func testCompactControlCapsulesStayVisibleWhenTheWindowNarrows() throws {
        func render(width: CGFloat, groups: [CGFloat]) throws -> NSBitmapImageRep {
            let bar = DeviceControlBarLayout(spacing: 6) {
                ForEach(groups.indices, id: \.self) { index in
                    Capsule().fill(.white).frame(width: groups[index], height: 40)
                }
            }
            .frame(width: width)
            return NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: bar).cgImage))
        }

        let minimum = CompactLayout.minimumSize.width
        let phone = try render(width: minimum, groups: [120, 120, 44])
        XCTAssertEqual(phone.pixelsHigh, 40)
        let foldable = [CGFloat(158), 120, 44, 120]
        let narrow = try render(width: minimum, groups: foldable)
        XCTAssertEqual(narrow.pixelsHigh, 86)
        // Every capsule must retain its width; wrapping must not clip either row.
        func opaqueWidth(_ image: NSBitmapImageRep, at y: Int) -> Int {
            (0..<image.pixelsWide).filter { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.9 }.count
        }
        XCTAssertEqual([opaqueWidth(narrow, at: 20), opaqueWidth(narrow, at: 66)].sorted(), [164, 278])
        let wide = try render(width: 500, groups: foldable)
        XCTAssertEqual(wide.pixelsHigh, 40)
        XCTAssertEqual(opaqueWidth(wide, at: 20), 442)
    }

    func testEveryAgentMarkRendersAtCapsuleSize() throws {
        for mark in DeviceOccupant.Brand.Mark.allCases {
            let occupant = DeviceOccupant(holderID: "fixture", name: mark.rawValue, since: .now, lastActive: .now,
                                          brand: .init(background: 0, mark: mark))
            let renderer = ImageRenderer(content: AgentMarkView(occupant: occupant).frame(width: 22, height: 22))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let filled = (0..<bitmap.pixelsWide).reduce(0) { total, x in
                total + (0..<bitmap.pixelsHigh).filter { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.5 }.count
            }
            XCTAssertGreaterThan(filled, 30, mark.rawValue)
            XCTAssertLessThan(filled, bitmap.pixelsWide * bitmap.pixelsHigh, mark.rawValue)
        }
    }

    func testOccupiedNavigationIsDistinctInLightAndDarkWindows() async throws {
        _ = NSApplication.shared
        let codex = DeviceOccupant(holderID: "codex", name: "Codex", since: .now, lastActive: .now,
                                   brand: .init(background: 0x0D0D0D, darkBackground: 0xF2F2F2, darkForeground: 0x0D0D0D, mark: .codex))
        let claude = DeviceOccupant(holderID: "claude", name: "Claude", since: .now, lastActive: .now,
                                    brand: .init(background: 0xC15F3C, mark: .claude))
        func navigation(_ occupant: DeviceOccupant?) -> some View {
            CompactDeviceWorkspace(title: "iPhone", subtitle: "USB · 60 fps",
                                   occupant: occupant) {
                Image(systemName: "pin.fill")
            } stage: { Spacer() } controls: { EmptyView() }
        }

        let host = NSHostingController(rootView: navigation(nil))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.styleMask = [.borderless]
        window.backgroundColor = .clear
        window.isOpaque = false
        window.setContentSize(CGSize(width: 360, height: 64))
        window.orderBack(nil)
        defer { window.close() }

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            var samples: [NSColor] = []
            for occupant: DeviceOccupant? in [nil, codex, claude] {
                host.rootView = navigation(occupant)
                try await Task.sleep(for: .milliseconds(250))
                let view = host.view
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                // Sample empty space between the title and the pin, over a representative desktop.
                let y = Int(CompactLayout.navigationHeight / 2 * CGFloat(bitmap.pixelsHigh) / view.bounds.height)
                let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y)?.usingColorSpace(.sRGB))
                if occupant != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
                    XCTAssertLessThan(color.alphaComponent, 0.75, "The desktop should remain visible through the tint.")
                }
                let desktop = appearance == .aqua ? NSColor.white : NSColor.black
                samples.append(try XCTUnwrap(color.withAlphaComponent(1).blended(withFraction: 1 - color.alphaComponent,
                                                                                of: desktop)?.usingColorSpace(.sRGB)))
            }
            for active in samples.dropFirst() {
                let idle = samples[0]
                let difference = max(abs(active.redComponent - idle.redComponent),
                                     abs(active.greenComponent - idle.greenComponent),
                                     abs(active.blueComponent - idle.blueComponent))
                XCTAssertGreaterThan(difference, 0.20, "The occupied capsule should be visibly distinct from idle.")
            }
        }
    }

    func testSmallScreenKeepsWindowOnScreen() {
        let available = CGSize(width: 1280, height: 700)
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        let stage = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome)
        XCTAssertLessThanOrEqual(stage.height + chrome, available.height * CompactLayout.screenFraction + 1)
        XCTAssertGreaterThanOrEqual(stage.width, CompactLayout.minimumSize.width)
    }

    func testLandscapeIsLimitedByWidth() {
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 852.0 / 393.0)
        let available = CGSize(width: 900, height: 1080)
        let stage = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome)
        let frame = frameSize(in: stage)
        XCTAssertLessThanOrEqual(stage.width, available.width * CompactLayout.screenFraction + 1)
        XCTAssertLessThanOrEqual(frame.width, CompactLayout.maximumFrameLength + 1)
        XCTAssertEqual(frame.width / frame.height, ratio, accuracy: 0.02)
    }

    func testCompactWindowIsTransparentAtNormalLevelAndRestoresExpandedFrame() async throws {
        _ = NSApplication.shared
        let controller = CompactWindowController()
        let layer = CALayer()
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: layer))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.toolbar = NSToolbar(identifier: "CompactLayoutTests")
        window.title = "Test Device"
        window.titlebarAppearsTransparent = false
        window.titlebarSeparatorStyle = .line
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(550))
        window.contentView?.layoutSubtreeIfNeeded()

        let originalBackground = window.backgroundColor
        let originalFullSizeContent = window.styleMask.contains(.fullSizeContentView)
        let original = window.frame
        let stage = try XCTUnwrap(controller.stage)
        let originalCenter = window.convertToScreen(stage.convert(stage.bounds, to: nil)).midX
        let originalLevel = window.level
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        for reduceMotion in [false, true] {
            window.appearance = NSAppearance(named: reduceMotion ? .aqua : .darkAqua)
            controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: reduceMotion)
            try await waitForResize(controller)
            XCTAssertLessThan(window.frame.width, original.width)
            let visible = try XCTUnwrap(window.screen?.visibleFrame)
            let halfWidth = window.frame.width / 2
            XCTAssertEqual(window.frame.midX, min(max(originalCenter, visible.minX + halfWidth),
                                                 visible.maxX - halfWidth), accuracy: 2)
            XCTAssertFalse(controller.isPinned)
            XCTAssertEqual(window.level, originalLevel)
            XCTAssertTrue(try XCTUnwrap(controller.stage).window === window)
            XCTAssertNotNil(layer.superlayer)

            for focused in [true, false] {
                if focused { window.makeKey() } else { window.resignKey() }
                window.displayIfNeeded()
                try assertTransparentCompactWindow(window)
                XCTAssertTrue(window.titlebarAppearsTransparent)
                XCTAssertEqual(window.titlebarSeparatorStyle, .none)
                XCTAssertFalse(window.isOpaque)
                XCTAssertEqual(window.titleVisibility, .hidden)
            }

            controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: reduceMotion)
            try await waitForResize(controller)
            XCTAssertEqual(window.styleMask.contains(.fullSizeContentView), originalFullSizeContent)
            XCTAssertFalse(window.titlebarAppearsTransparent)
            XCTAssertEqual(window.titlebarSeparatorStyle, .line)
            XCTAssertEqual(window.backgroundColor, originalBackground)
            XCTAssertEqual(window.frame, original)
            XCTAssertNotNil(layer.superlayer)
            let restoredStage = try XCTUnwrap(controller.stage)
            XCTAssertEqual(window.convertToScreen(restoredStage.convert(restoredStage.bounds, to: nil)).midX,
                           originalCenter, accuracy: 2)
        }

        controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: false)
        try await Task.sleep(for: .milliseconds(80))
        controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: false)
        try await waitForResize(controller)
        XCTAssertEqual(window.frame, original)
        XCTAssertFalse(controller.isCompact)
    }

    func testPinKeepsTheWindowInFrontWithoutChangingItsSizeOrCompactMode() async throws {
        _ = NSApplication.shared
        let controller = CompactWindowController()
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: CALayer()))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary, .primary]
        window.orderBack(nil)
        defer { window.close() }
        try await waitForResize(controller)
        let originalFrame = window.frame
        let originalLevel = window.level
        let originalBehavior = window.collectionBehavior

        controller.togglePin()
        XCTAssertTrue(controller.isPinned)
        XCTAssertFalse(controller.isCompact, "Pinning is not the compact window")
        XCTAssertEqual(window.frame, originalFrame)
        XCTAssertEqual(window.level, .floating)
        XCTAssertTrue(window.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]))

        let other = NSWindow(contentRect: originalFrame, styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        let order = try XCTUnwrap(NSWindow.windowNumbers(options: []))
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: NSNumber(value: window.windowNumber))),
                          try XCTUnwrap(order.firstIndex(of: NSNumber(value: other.windowNumber))))

        controller.setCompact(true, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertTrue(controller.isPinned, "The compact window keeps the pin")
        XCTAssertEqual(window.level, .floating)
        controller.setCompact(false, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertTrue(controller.isPinned, "Expanding keeps the pin")
        XCTAssertEqual(window.frame, originalFrame)

        controller.togglePin()
        XCTAssertFalse(controller.isPinned)
        XCTAssertEqual(window.level, originalLevel)
        XCTAssertEqual(window.collectionBehavior, originalBehavior)

        controller.setCompact(true, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertFalse(controller.isPinned, "The compact window does not pin itself")
        XCTAssertEqual(window.level, originalLevel)
        controller.setCompact(false, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
    }

    func testARowOfDevicesMeasuresItsSizeByHeightAndMayBeWide() {
        let available = CGSize(width: 2560, height: 1400)
        let chrome = CompactLayout.navigationHeight
        let ratio: CGFloat = 2.2
        let single = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome)
        let row = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome, isRow: true)
        XCTAssertGreaterThan(row.width, single.width, "A row is not limited to one device's longest side")
        XCTAssertEqual(CompactLayout.frameLength(inStage: row, frameAspectRatio: ratio, isRow: true),
                       CompactLayout.maximumFrameLength, accuracy: 1, "A row's length is its height")
        let chosen = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome,
                                             frameLength: 500, isRow: true)
        XCTAssertEqual(CompactLayout.frameLength(inStage: chosen, frameAspectRatio: ratio, isRow: true), 500, accuracy: 1)
    }

    func testChosenFrameLengthSizesTheStageBeyondTheDefaultCap() {
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        let available = CGSize(width: 1728, height: 1400)
        for length: CGFloat in [420, 640, 900] {
            let stage = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome,
                                                frameLength: length)
            XCTAssertEqual(frameSize(in: stage).height, length, accuracy: 1)
            XCTAssertEqual(CompactLayout.frameLength(inStage: stage, frameAspectRatio: ratio), length, accuracy: 1)
            // The same length becomes the width once the device turns.
            let landscape = CompactLayout.stageSize(frameAspectRatio: 1 / ratio, available: available,
                                                    chromeHeight: chrome, frameLength: length)
            XCTAssertEqual(CompactLayout.frameLength(inStage: landscape, frameAspectRatio: 1 / ratio), length, accuracy: 1)
        }
        // The screen still bounds a length chosen on a larger one.
        let small = CompactLayout.stageSize(frameAspectRatio: ratio, available: CGSize(width: 1280, height: 700),
                                            chromeHeight: chrome, frameLength: 2000)
        XCTAssertLessThanOrEqual(small.height + chrome, 700 * CompactLayout.screenFraction + 1)
    }

    func testDraggingTheFrameBorderScalesTheDeviceAndKeepsTheChosenSize() async throws {
        _ = NSApplication.shared
        let suite = "CompactLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = CompactWindowController(defaults: defaults)
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: CALayer()))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await waitForResize(controller)

        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
        let start = window.frame
        let defaultLength = fittedLength(of: window, ratio: ratio)

        // Dragging the bottom edge up shrinks the device by as much, below a fixed top and center.
        let bottom = CGPoint(x: start.midX, y: start.minY + CompactLayout.controlsHeight)
        func dragBottom(by dy: CGFloat) {
            controller.dragFrameEdge(.bottom, to: bottom, frameAspectRatio: ratio)
            controller.dragFrameEdge(.bottom, to: CGPoint(x: bottom.x + 30, y: bottom.y + dy), frameAspectRatio: ratio)
            controller.endFrameEdgeDrag()
        }
        controller.dragFrameEdge(.bottom, to: bottom, frameAspectRatio: ratio)
        controller.dragFrameEdge(.bottom, to: CGPoint(x: bottom.x, y: bottom.y + 60), frameAspectRatio: ratio)
        controller.dragFrameEdge(.bottom, to: CGPoint(x: bottom.x + 30, y: bottom.y + 120), frameAspectRatio: ratio)
        controller.endFrameEdgeDrag()
        XCTAssertEqual(window.frame.maxY, start.maxY, accuracy: 1)
        XCTAssertEqual(window.frame.midX, start.midX, accuracy: 1)
        XCTAssertEqual(window.frame.height, start.height - 120, accuracy: 1)
        let chosen = try XCTUnwrap(controller.preferredFrameLength)
        XCTAssertEqual(chosen, defaultLength - 120, accuracy: 1)
        XCTAssertEqual(fittedLength(of: window, ratio: ratio), chosen, accuracy: 1)

        // The device cannot shrink past the smallest window.
        dragBottom(by: 2000)
        XCTAssertEqual(window.frame.height, CompactLayout.minimumSize.height, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(controller.preferredFrameLength), fittedLength(of: window, ratio: ratio), accuracy: 1)
        dragBottom(by: -(chosen - fittedLength(of: window, ratio: ratio)))
        XCTAssertEqual(fittedLength(of: window, ratio: ratio), chosen, accuracy: 1)

        // Turning the device keeps the frame's longest side.
        controller.fit(frameAspectRatio: 1 / ratio, reduceMotion: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fittedLength(of: window, ratio: 1 / ratio), chosen, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, start.maxY, accuracy: 1)
        controller.fit(frameAspectRatio: ratio, reduceMotion: true)
        try await Task.sleep(for: .milliseconds(150))

        // Resizing the window by its edges scales the device and closes the window around it.
        let loose = NSRect(x: window.frame.minX - 100, y: window.frame.minY - 80,
                           width: window.frame.width + 200, height: window.frame.height + 80)
        window.setFrame(loose, display: true)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
        try await Task.sleep(for: .milliseconds(400))
        let enlarged = try XCTUnwrap(controller.preferredFrameLength)
        XCTAssertEqual(enlarged, chosen + 80, accuracy: 1)
        XCTAssertEqual(fittedLength(of: window, ratio: ratio), enlarged, accuracy: 1)
        let snug = CompactLayout.stageSize(frameAspectRatio: ratio, available: try XCTUnwrap(window.screen?.visibleFrame.size),
                                           chromeHeight: CompactLayout.navigationHeight, frameLength: enlarged)
        XCTAssertEqual(window.frame.width, snug.width, accuracy: 1)
        XCTAssertEqual(window.frame.height, snug.height + CompactLayout.navigationHeight, accuracy: 1)

        // The chosen size outlives the controller, and a double-click returns to the default.
        XCTAssertEqual(CompactWindowController(defaults: defaults).preferredFrameLength ?? 0, enlarged, accuracy: 0.01)
        controller.resetFrameSize(frameAspectRatio: ratio, reduceMotion: true)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(controller.preferredFrameLength)
        XCTAssertNil(defaults.object(forKey: "compact.frameLength"))
        XCTAssertEqual(fittedLength(of: window, ratio: ratio), defaultLength, accuracy: 1)

        controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
    }

    func testDraggingASideOrTheTopKeepsTheOppositeEdgeInPlace() async throws {
        _ = NSApplication.shared
        let suite = "CompactLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Reproduce the narrow, height-limited frame on the macOS runner.
        defaults.set(337, forKey: "compact.frameLength")
        let controller = CompactWindowController(defaults: defaults)
        let probe = ViewProbe()
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: CALayer(), device: probe))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await waitForResize(controller)

        // The fixture's frame, so the window fits snugly around it.
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 0.5)
        controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
        let visible = try XCTUnwrap(window.screen?.visibleFrame)
        // compactFrame preserves the window's top edge. Reserve room for the upward
        // drag even when AppKit placed the original window against the menu bar.
        let upwardDrag: CGFloat = 50
        window.setFrameTopLeftPoint(CGPoint(x: window.frame.minX, y: visible.maxY - upwardDrag))

        func drag(_ edge: CompactFrameEdge, from point: CGPoint, by delta: CGVector) {
            controller.dragFrameEdge(edge, to: point, frameAspectRatio: ratio)
            controller.dragFrameEdge(edge, to: CGPoint(x: point.x + delta.dx / 2, y: point.y + delta.dy / 2), frameAspectRatio: ratio)
            controller.dragFrameEdge(edge, to: CGPoint(x: point.x + delta.dx, y: point.y + delta.dy), frameAspectRatio: ratio)
            controller.endFrameEdgeDrag()
        }

        // The trailing edge follows the pointer; the leading edge and the top stay put.
        var before = try screenFrame(of: probe)
        var window0 = window.frame
        drag(.trailing, from: CGPoint(x: before.maxX + 4, y: before.midY), by: CGVector(dx: 40, dy: 25))
        var after = try screenFrame(of: probe)
        XCTAssertEqual(after.minX, before.minX, accuracy: 1)
        XCTAssertEqual(after.maxX, before.maxX + 40, accuracy: 1)
        // AppKit rounds both edges of the probe to backing pixels. A whole-point
        // width error nearly doubles if the starting height is inferred from it.
        XCTAssertEqual(after.height, before.height + 40 / ratio, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, window0.maxY, accuracy: 1)

        // The leading edge, dragged inward, shrinks the device toward its trailing edge.
        before = after
        drag(.leading, from: CGPoint(x: before.minX - 4, y: before.midY), by: CGVector(dx: 30, dy: 0))
        after = try screenFrame(of: probe)
        XCTAssertEqual(after.maxX, before.maxX, accuracy: 1)
        XCTAssertEqual(after.minX, before.minX + 30, accuracy: 1)

        // The top edge grows the device upward over a fixed bottom and center.
        before = after
        window0 = window.frame
        drag(.top, from: CGPoint(x: before.midX, y: before.maxY + 4), by: CGVector(dx: 15, dy: upwardDrag))
        after = try screenFrame(of: probe)
        XCTAssertEqual(after.minY, before.minY, accuracy: 1)
        XCTAssertEqual(after.maxY, before.maxY + upwardDrag, accuracy: 1)
        XCTAssertEqual(after.midX, before.midX, accuracy: 1)
        XCTAssertEqual(window.frame.minY, window0.minY, accuracy: 1)

        // A corner follows whichever of its edges moved further, keeping the opposite corner.
        before = after
        drag(.bottomLeading, from: CGPoint(x: before.minX - 4, y: before.minY - 4), by: CGVector(dx: -10, dy: -60))
        after = try screenFrame(of: probe)
        XCTAssertEqual(after.maxX, before.maxX, accuracy: 1)
        XCTAssertEqual(after.maxY, before.maxY, accuracy: 1)
        XCTAssertEqual(after.height, before.height + 60, accuracy: 1)
        XCTAssertEqual(fittedLength(of: window, ratio: ratio), try XCTUnwrap(controller.preferredFrameLength), accuracy: 1)

        // Once the top touches the menu bar, the window must stay on screen.
        window0 = window.frame
        XCTAssertEqual(window.frame.maxY, visible.maxY, accuracy: 1)
        drag(.top, from: CGPoint(x: after.midX, y: after.maxY + 4), by: CGVector(dx: 0, dy: upwardDrag))
        XCTAssertEqual(window.frame.maxY, visible.maxY, accuracy: 1)
        XCTAssertGreaterThan(window.frame.height, window0.height)

        controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
    }

    func testFrameBorderBandsLieOutsideTheDeviceExceptAtTheCorners() {
        let size = CGSize(width: 300, height: 640)
        let band = CompactLayout.frameResizeThickness
        let corner: CGFloat = 26
        let device = CGRect(origin: .zero, size: size)
        let rects = Dictionary(uniqueKeysWithValues: CompactFrameEdge.allCases.map {
            ($0, CompactFrameResizer.rect(for: $0, in: size, band: band, corner: corner))
        })
        // The bezel keeps its edge gestures: only the corners reach past the device's bounds,
        // where the rounded outline leaves room.
        for edge in [CompactFrameEdge.top, .bottom, .leading, .trailing] {
            XCTAssertTrue(rects[edge]!.intersection(device).isEmpty, "\(edge) covers the device")
        }
        // Together they surround the device without gaps.
        XCTAssertEqual(rects[.top]?.minX, rects[.topLeading]?.maxX)
        XCTAssertEqual(rects[.top]?.maxX, rects[.topTrailing]?.minX)
        XCTAssertEqual(rects[.leading]?.minY, rects[.topLeading]?.maxY)
        XCTAssertEqual(rects[.leading]?.maxY, rects[.bottomLeading]?.minY)
        XCTAssertEqual(rects[.bottomTrailing]?.maxX, size.width + band)
        XCTAssertEqual(rects[.bottomTrailing]?.maxY, size.height + band)
        XCTAssertEqual(rects[.topLeading]?.origin, CGPoint(x: -band, y: -band))
    }

    func testSidePanelWidensTheStageWithoutShrinkingTheDevice() {
        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        let available = CGSize(width: 1728, height: 1080)
        let panel = CompactLayout.sidePanelWidth
        for length: CGFloat? in [nil, 420] {
            let plain = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome,
                                                frameLength: length)
            let paneled = CompactLayout.stageSize(frameAspectRatio: ratio, available: available, chromeHeight: chrome,
                                                  frameLength: length, sidePanelWidth: panel)
            XCTAssertEqual(paneled.width, plain.width + panel)
            XCTAssertEqual(paneled.height, plain.height)
            XCTAssertEqual(CompactLayout.frameLength(inStage: paneled, frameAspectRatio: ratio, sidePanelWidth: panel),
                           CompactLayout.frameLength(inStage: plain, frameAspectRatio: ratio), accuracy: 0.5)
        }
        // A landscape device on a narrow screen makes room for the panel.
        let narrow = CGSize(width: 1024, height: 1080)
        let landscape = CompactLayout.stageSize(frameAspectRatio: 1 / ratio, available: narrow, chromeHeight: chrome,
                                                sidePanelWidth: panel)
        XCTAssertLessThanOrEqual(landscape.width, narrow.width * CompactLayout.screenFraction + 1)
    }

    func testSidePanelOpensBesideTheDeviceWithoutMovingIt() async throws {
        _ = NSApplication.shared
        let suite = "CompactLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = CompactWindowController(defaults: defaults)
        controller.supportsSidePanel = true
        let probe = ViewProbe()
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: CALayer(), device: probe))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await waitForResize(controller)

        let ratio = DeviceFrameStyle.iPhone.outerAspectRatio(screenAspectRatio: 393.0 / 852.0)
        controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertFalse(controller.sidePanel.isVisible)
        let compact = window.frame
        let device = try screenFrame(of: probe)
        let panel = CompactLayout.sidePanelWidth

        // A centered window has room after the device, and grows on that side only. A second
        // toggle before the window has its frame is ignored rather than misplacing the device.
        controller.setSidePanelVisible(true, reduceMotion: false)
        controller.setSidePanelVisible(false, reduceMotion: false)
        try await waitForResize(controller)
        XCTAssertTrue(controller.sidePanel.isVisible)
        XCTAssertEqual(controller.sidePanel.edge, .trailing)
        XCTAssertNil(controller.sidePanel.columnWidth)
        XCTAssertEqual(window.frame.minX, compact.minX, accuracy: 1)
        XCTAssertEqual(window.frame.maxY, compact.maxY, accuracy: 1)
        XCTAssertEqual(window.frame.width, compact.width + panel, accuracy: 1)
        XCTAssertEqual(window.frame.height, compact.height, accuracy: 1)
        assertEqual(try screenFrame(of: probe), device)
        XCTAssertTrue(CompactWindowController(defaults: defaults).prefersSidePanel)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            // The desktop shows through the panel.
            let frameView = try XCTUnwrap(window.contentView?.superview)
            let bitmap = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
            frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / frameView.bounds.width
            let sample = try XCTUnwrap(bitmap.colorAt(x: Int((frameView.bounds.width - panel / 2) * scale),
                                                      y: bitmap.pixelsHigh * 3 / 4))
            XCTAssertLessThan(sample.alphaComponent, 0.98)
        }

        controller.setSidePanelVisible(false, reduceMotion: false)
        try await waitForResize(controller)
        XCTAssertFalse(controller.sidePanel.isVisible)
        assertEqual(window.frame, compact)
        assertEqual(try screenFrame(of: probe), device)
        XCTAssertFalse(CompactWindowController(defaults: defaults).prefersSidePanel)

        // Against the screen's trailing edge the panel opens before the device instead.
        let visible = try XCTUnwrap(window.screen?.visibleFrame)
        window.setFrameOrigin(NSPoint(x: visible.maxX - compact.width, y: compact.minY))
        try await Task.sleep(for: .milliseconds(150))
        let atEdge = window.frame
        let edgeDevice = try screenFrame(of: probe)
        controller.setSidePanelVisible(true, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertEqual(controller.sidePanel.edge, .leading)
        XCTAssertEqual(window.frame.maxX, atEdge.maxX, accuracy: 1)
        XCTAssertEqual(window.frame.minX, atEdge.minX - panel, accuracy: 1)
        assertEqual(try screenFrame(of: probe), edgeDevice)

        // Scaling the device by its bottom edge keeps it centered where it was, beside the panel.
        let bottom = CGPoint(x: edgeDevice.midX, y: edgeDevice.minY - 4)
        controller.dragFrameEdge(.bottom, to: bottom, frameAspectRatio: ratio)
        controller.dragFrameEdge(.bottom, to: CGPoint(x: bottom.x, y: bottom.y + 80), frameAspectRatio: ratio)
        controller.endFrameEdgeDrag()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(window.frame.height, atEdge.height - 80, accuracy: 1)
        XCTAssertEqual(try screenFrame(of: probe).midX, edgeDevice.midX, accuracy: 1)
        XCTAssertEqual(fittedLength(of: window, ratio: ratio, sidePanel: panel),
                       try XCTUnwrap(controller.preferredFrameLength), accuracy: 1)

        // The panel leaves with the compact window and returns with it.
        controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertFalse(controller.sidePanel.isVisible)
        controller.setCompact(true, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertTrue(controller.sidePanel.isVisible)
        XCTAssertEqual(fittedLength(of: window, ratio: ratio, sidePanel: panel),
                       try XCTUnwrap(controller.preferredFrameLength), accuracy: 1)
        controller.setCompact(false, frameAspectRatio: ratio, reduceMotion: true)
        try await waitForResize(controller)
    }

    func testSidePanelStaysClosedWhenTheAppProvidesNone() async throws {
        _ = NSApplication.shared
        let suite = "CompactLayoutTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "compact.showsSidePanel")
        let controller = CompactWindowController(defaults: defaults)
        let host = NSHostingController(rootView: CompactFixture(controller: controller, layer: CALayer()))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(CGSize(width: 1040, height: 720))
        window.center()
        window.orderBack(nil)
        defer { window.close() }
        try await waitForResize(controller)
        controller.setCompact(true, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
        let compact = window.frame
        XCTAssertFalse(controller.sidePanel.isVisible)
        controller.setSidePanelVisible(true, reduceMotion: true)
        try await waitForResize(controller)
        XCTAssertFalse(controller.sidePanel.isVisible)
        XCTAssertEqual(window.frame, compact)
        controller.setCompact(false, frameAspectRatio: 0.5, reduceMotion: true)
        try await waitForResize(controller)
    }

    private func screenFrame(of probe: ViewProbe) throws -> NSRect {
        let view = try XCTUnwrap(probe.view)
        let window = try XCTUnwrap(view.window)
        window.contentView?.layoutSubtreeIfNeeded()
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func assertEqual(_ actual: NSRect, _ expected: NSRect, file: StaticString = #filePath, line: UInt = #line) {
        for (a, e) in [(actual.minX, expected.minX), (actual.minY, expected.minY),
                       (actual.width, expected.width), (actual.height, expected.height)] {
            XCTAssertEqual(a, e, accuracy: 1, "\(actual) != \(expected)", file: file, line: line)
        }
    }

    private func fittedLength(of window: NSWindow, ratio: CGFloat, sidePanel: CGFloat) -> CGFloat {
        CompactLayout.frameLength(inStage: CGSize(width: window.frame.width,
                                                  height: window.frame.height - CompactLayout.navigationHeight),
                                  frameAspectRatio: ratio, sidePanelWidth: sidePanel)
    }

    private func fittedLength(of window: NSWindow, ratio: CGFloat) -> CGFloat {
        CompactLayout.frameLength(inStage: CGSize(width: window.frame.width,
                                                  height: window.frame.height - CompactLayout.navigationHeight),
                                  frameAspectRatio: ratio)
    }

    private func assertTransparentCompactWindow(_ window: NSWindow) throws {
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let bitmap = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        for y in [3, bitmap.pixelsHigh / 2, bitmap.pixelsHigh - 4] {
            XCTAssertLessThan(try XCTUnwrap(bitmap.colorAt(x: 3, y: y)).alphaComponent, 0.02)
        }
        XCTAssertGreaterThan(try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2,
                                                          y: bitmap.pixelsHigh / 2)).alphaComponent, 0.98)
    }

    private func waitForResize(_ controller: CompactWindowController) async throws {
        let timeout = ContinuousClock.now + .seconds(3)
        while controller.isResizing, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(controller.isResizing)
        // Allow the split view to finish its own layout pass.
        try await Task.sleep(for: .milliseconds(550))
    }

    /// Switching layouts builds the new surface before the old one is dismantled; the old one
    /// must not pull the shared stream layer back out of the new surface.
    func testOldSurfaceDoesNotTakeBackAdoptedLayer() {
        let screenLayer = CALayer()
        let full = ScreenSurface.SurfaceNSView()
        let compact = ScreenSurface.SurfaceNSView()
        full.hostedLayer = screenLayer
        compact.hostedLayer = screenLayer
        full.hostedLayer = nil
        XCTAssertTrue(screenLayer.superlayer === compact.layer)
    }

    private func frameSize(in stage: CGSize) -> CGSize {
        let insets = CompactLayout.screenInsets
        return CGSize(width: stage.width - insets.leading - insets.trailing,
                      height: stage.height - insets.top - insets.bottom - CompactLayout.controlsHeight)
    }
}

/// Finds a view in the fixture once it is in a window.
private final class ViewProbe {
    weak var view: NSView?
}

private struct CompactFixture: View {
    @ObservedObject var controller: CompactWindowController
    let layer: CALayer
    var device: ViewProbe?

    var body: some View {
        DeviceWorkspaceView(isCompact: controller.isCompact, isResizingWindow: controller.isResizing,
                            compactSidePanelWidth: controller.sidePanel.width,
                            showsPanel: !controller.isCompact) {
            List { Text("Device") }
        } detail: {
            Group {
                if controller.isCompact {
                    CompactDeviceWorkspace(title: "iPhone", subtitle: "USB · 60 fps",
                                           sidePanelPlacement: controller.sidePanel) {
                        Image(systemName: "pin.fill")
                    } stage: {
                        DeviceFrame(screenAspectRatio: 0.5) {
                            ScreenSurface(screenLayer: layer, acceptsInput: false, onTouch: { _, _ in })
                        }
                        .background(WindowStageReader { [device] in device?.view = $0 })
                        .padding(CompactLayout.screenInsets)
                    } controls: {
                        Image(systemName: "camera.viewfinder").padding(8).glassCapsule()
                            .frame(height: CompactLayout.controlsHeight)
                    } sidePanel: {
                        Text("Calls").frame(maxHeight: .infinity, alignment: .top).padding()
                    }
                } else {
                    ZStack {
                        Color(nsColor: .underPageBackgroundColor).ignoresSafeArea()
                        ScreenSurface(screenLayer: layer, acceptsInput: false, onTouch: { _, _ in })
                            .padding(16)
                    }
                }
            }
            .background(WindowStageReader { controller.stage = $0 })
        } panel: {
            Text("Inspector")
        }
    }
}

@MainActor
private final class LayoutScreenStream: ScreenStream {
    let kind = ScreenStreamKind.simulator
    let layer = CALayer()
    var onFrame: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    func start() async throws {}
    func stop() {}
}
