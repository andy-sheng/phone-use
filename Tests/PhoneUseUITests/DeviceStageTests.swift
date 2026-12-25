import Foundation
import SwiftUI
import XCTest
import PhoneUseKit
@testable import PhoneUseUI

@MainActor
final class DeviceStageTests: XCTestCase {
    private func device(_ id: String, state: String = "ready") throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": id, "name": id, "connection": "usb", "state": state, "session": "closed"
        ]))
    }

    private var defaults: UserDefaults!
    private let suite = "DeviceStageTests.\(UUID().uuidString)"

    override func setUp() async throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    /// A model on this test's own groups, as a fresh launch would load them.
    private func model(_ ids: [String]) throws -> DeviceListModel {
        let model = DeviceListModel(groupStore: DeviceGroupStore(defaults: defaults),
                                    connectSession: { _ in XCTFail("The stage must not connect") })
        model.apply(try ids.map { try device($0) })
        return model
    }

    func testADeviceShowsByItselfAndAGroupShowsAllOfItsDevices() throws {
        let model = try model(["a", "b", "c"])
        XCTAssertEqual(model.stage, ["a"], "Discovery selects and shows the first ready device")
        model.showDevice("b")
        XCTAssertEqual(model.stage, ["b"])

        let group = model.createGroup(deviceIDs: ["a", "b"])
        XCTAssertEqual(model.shownGroupID, group, "A new group shows at once")
        XCTAssertEqual(model.stage, ["a", "b"])
        XCTAssertEqual(model.selection, "b", "The device in control stays in control")
        XCTAssertEqual(model.groups.map(\.name), ["Group 1"])

        model.showDevice("b")
        XCTAssertNil(model.shownGroupID)
        XCTAssertEqual(model.stage, ["b"], "Clicking a device shows it alone even if the group had it")
        XCTAssertEqual(model.groups.first?.deviceIDs, ["a", "b"], "Leaving a group does not change it")

        model.showDevice("c")
        model.showGroup(group)
        XCTAssertEqual(model.selection, "a", "Without the device in control, a ready one takes over")
    }

    func testASelectionFromElsewhereNeverChangesTheGroup() throws {
        let model = try model(["a", "b", "c"])
        let group = model.createGroup(deviceIDs: ["a", "b"])
        model.selection = "b"
        XCTAssertEqual(model.shownGroupID, group, "An MCP client selecting a device of the group moves control to it")
        model.selection = "c"
        XCTAssertNil(model.shownGroupID, "One outside it shows by itself")
        XCTAssertEqual(model.stage, ["c"])
        XCTAssertEqual(model.groups.first?.deviceIDs, ["a", "b"])
    }

    func testGroupsAndTheirArrangementSurviveARelaunch() throws {
        let first = try model(["a", "b", "c"])
        let group = first.createGroup(name: "回归测试", deviceIDs: ["b", "a"])
        let placement = StagePlacement(center: CGPoint(x: 120, y: -40), scale: 0.5)
        first.setPlacements(["a": placement, "gone": placement], forGroup: group)

        let second = try model(["a", "b", "c"])
        XCTAssertEqual(second.groups, first.groups)
        XCTAssertEqual(second.groups.first?.name, "回归测试")
        XCTAssertEqual(second.groups.first?.deviceIDs, ["b", "a"])
        XCTAssertEqual(second.groups.first?.placements, ["a": placement], "Only the group's own devices keep a place")
        XCTAssertNil(second.shownGroupID, "A launch starts on a device")

        second.deleteGroup(group)
        XCTAssertEqual(try model(["a"]).groups, [])
    }

    func testChangingAShownGroupKeepsADeviceOfItInControl() throws {
        let model = try model(["a", "b", "c"])
        let group = model.createGroup(deviceIDs: ["a", "b"])
        model.addDevices(["b", "c"], toGroup: group)
        XCTAssertEqual(model.stage, ["a", "b", "c"], "A device is in a group once")
        XCTAssertEqual(model.selection, "a", "Adding a device leaves control where it was")
        model.removeDevice("a", fromGroup: group)
        XCTAssertEqual(model.stage, ["b", "c"])
        XCTAssertEqual(model.selection, "b")
        model.updateGroup(group, name: "两台", deviceIDs: ["a", "c"])
        XCTAssertEqual(model.stage, ["c", "a"], "Devices already in the group keep their order")
        XCTAssertEqual(model.shownGroup?.name, "两台")

        model.removeDevice("a", fromGroup: group)
        model.removeDevice("c", fromGroup: group)
        XCTAssertEqual(model.stage, [])
        XCTAssertNil(model.selection)
        model.apply(try ["a", "b"].map { try device($0) })
        XCTAssertEqual(model.shownGroupID, group, "Discovery does not turn an empty group into a device")
        model.deleteGroup(group)
        XCTAssertEqual(model.stage, ["a"], "Deleting the shown group shows a device again")
    }

    func testDeletingAGroupKeepsItsDevices() throws {
        let model = try model(["a", "b"])
        let group = model.createGroup(deviceIDs: ["a", "b"])
        model.selection = "b"
        model.deleteGroup(group)
        XCTAssertEqual(model.devices.map(\.id), ["a", "b"])
        XCTAssertEqual(model.stage, ["b"], "The device in control stays")
    }

    func testANewGroupTakesTheFirstFreeName() throws {
        let model = try model(["a", "b"])
        let first = model.createGroup(deviceIDs: ["a", "b"])
        model.createGroup(deviceIDs: ["a", "b"])
        model.deleteGroup(first)
        model.createGroup(deviceIDs: ["a", "b"])
        XCTAssertEqual(model.groups.map(\.name), ["Group 2", "Group 1"])
    }

    func testCycleControlWrapsAroundTheGroupsListedDevices() throws {
        let model = try model(["a", "b", "c"])
        model.createGroup(deviceIDs: ["a", "unplugged", "b", "c"])
        XCTAssertEqual(model.stagedDevices.map(\.id), ["a", "b", "c"])
        model.cycleControl(by: 1)
        XCTAssertEqual(model.selection, "b")
        model.cycleControl(by: 1)
        model.cycleControl(by: 1)
        XCTAssertEqual(model.selection, "a")
        model.cycleControl(by: -1)
        XCTAssertEqual(model.selection, "c")
        XCTAssertEqual(model.stage, ["a", "unplugged", "b", "c"])
    }

    func testARemovedSimulatorLeavesEveryGroupAndItsSnapshotKeepsItsPlace() throws {
        let model = try model(["a", "b", "c"])
        let other = model.createGroup(deviceIDs: ["b", "c"])
        let shown = model.createGroup(deviceIDs: ["a", "b", "c"])
        let placement = StagePlacement(center: .zero, scale: 0.5)
        model.setPlacements(["b": placement], forGroup: shown)
        model.selection = "b"
        model.didRemoveSimulator("b", replacement: "snapshot-b")
        XCTAssertEqual(model.stage, ["a", "snapshot-b", "c"])
        XCTAssertEqual(model.shownGroup?.placements, ["snapshot-b": placement])
        XCTAssertEqual(model.groups.first { $0.id == other }?.deviceIDs, ["snapshot-b", "c"])
        XCTAssertEqual(model.selection, "snapshot-b")
        model.didRemoveSimulator("snapshot-b")
        XCTAssertEqual(model.stage, ["a", "c"])
        XCTAssertEqual(model.groups.first { $0.id == other }?.deviceIDs, ["c"])
        XCTAssertEqual(model.selection, "a")
    }

    func testClickingShowsOneRowAndCommandClickingDevicesPicksThem() {
        let group = SidebarItem.group(UUID()), other = SidebarItem.group(UUID())
        let a = SidebarItem.device("a"), b = SidebarItem.device("b")
        XCTAssertEqual(SidebarChoice([b], replacing: [a]), .show(b))
        XCTAssertEqual(SidebarChoice([group], replacing: [a]), .show(group))
        XCTAssertEqual(SidebarChoice([a, b], replacing: [a]), .pick(["a", "b"]))
        XCTAssertEqual(SidebarChoice([b], replacing: [a, b]), .show(b))
        XCTAssertEqual(SidebarChoice([a, group], replacing: [group]), .show(a), "A group is not picked with a device")
        XCTAssertEqual(SidebarChoice([a, b, group], replacing: [a, b]), .show(group))
        XCTAssertEqual(SidebarChoice([group, other], replacing: [group]), .show(other))
        XCTAssertEqual(SidebarChoice([], replacing: [a]), .nothing)
    }

    func testEachGroupKeepsItsOwnArrangement() throws {
        let model = try model(["a", "b"])
        let canvases = StageCanvases()
        let size = CGSize(width: 1300, height: 760)
        let tiles = ["a", "b"].map { StageCanvasTile(id: $0, frame: phone) }
        let first = model.createGroup(deviceIDs: ["a", "b"])
        let canvas = canvases.canvas(for: model.shownGroup, in: model)
        canvas.didShow(tiles, chrome: chrome, in: size)
        canvas.scale("b", by: 1.25)
        XCTAssertEqual(model.shownGroup?.placements, canvas.placements, "Ending a change saves it with the group")
        XCTAssertTrue(canvases.canvas(for: model.shownGroup, in: model) === canvas)

        model.createGroup(deviceIDs: ["a", "b"])
        XCTAssertFalse(canvases.canvas(for: model.shownGroup, in: model).isArrangedByUser)
        model.showGroup(first)
        XCTAssertTrue(canvases.canvas(for: model.shownGroup, in: model) === canvas)

        model.removeDevice("b", fromGroup: first)
        XCTAssertEqual(canvases.canvas(for: model.shownGroup, in: model).placements.keys.sorted(), ["a"],
                       "A device taken out of the group loses its place")
    }

    func testLeavingTheStageEndsOnlyThatDevicesPreview() throws {
        let screens = StageScreens()
        let first = try device("a")
        let second = try device("b")
        screens.model(for: "a").requestConnection(to: first)
        screens.model(for: "b").requestConnection(to: second)
        screens.endPreviews(except: ["a"])
        XCTAssertEqual(screens.existingModel(for: "a")?.requestedDeviceID, "a")
        XCTAssertNil(screens.existingModel(for: "b")?.requestedDeviceID,
                     "Selecting the device again must wait for an explicit connection")
        XCTAssertTrue(screens.model(for: "a") === screens.model(for: "a"))
    }

    // MARK: Android emulators

    private func emulator(_ udid: String, _ simulatorState: String, state: String = "disconnected") throws -> DeviceSummary {
        try JSONDecoder().decode(DeviceSummary.self, from: JSONSerialization.data(withJSONObject: [
            "udid": udid, "avd": "Pixel", "platform": "android", "name": "Pixel", "connection": "emulator",
            "state": state, "simulatorState": simulatorState, "session": "closed",
        ]))
    }

    func testAnEmulatorKeepsItsPlaceAndPreviewWhileItBootsAndRestarts() throws {
        let model = try model(["a"])
        let screens = StageScreens()
        model.visibleScreens = screens
        let off = try emulator("avd:Pixel", "Shutdown"), booting = try emulator("avd:Pixel", "Booting")
        let booted = try emulator("android:emulator-5554", "Booted", state: "ready")
        func show(_ devices: DeviceSummary...) throws {
            model.apply(try [device("a")] + devices)
            screens.endPreviews(except: Set(model.stage))
        }
        func requested(_ id: String) -> Bool { screens.existingModel(for: id)?.requestedDeviceID == id }

        try show(off)
        let group = model.createGroup(deviceIDs: ["a", off.id])
        model.selection = off.id
        try show(booted)
        XCTAssertEqual(model.shownGroup?.deviceIDs, ["a", booted.id])
        XCTAssertEqual(model.selection, booted.id)
        XCTAssertFalse(requested(booted.id), "An emulator started elsewhere opens no screen here")
        try show(off)

        screens.model(for: off.id).requestConnection(to: off)
        try show(booting)
        XCTAssertTrue(requested(off.id))
        try show(booted)
        XCTAssertTrue(requested(booted.id), "The screen the user asked for opens once Android has booted")

        // Android restarts by itself: the screen returns without another click.
        try show(booting)
        XCTAssertFalse(requested(off.id), "Waiting for a restart must not start an emulator")
        try show(booted)
        XCTAssertTrue(requested(booted.id))

        // After a shutdown it stays closed, also when something else boots the emulator.
        try show(try emulator("avd:Pixel", "Shutting Down"))
        try show(off)
        XCTAssertFalse(requested(off.id))
        try show(booted)
        XCTAssertFalse(requested(booted.id))

        // A deleted emulator leaves the group.
        try show(off)
        model.didRemoveSimulator(off.id)
        XCTAssertEqual(model.groups.first { $0.id == group }?.deviceIDs, ["a"])
        XCTAssertEqual(model.selection, "a")
    }

    // MARK: Free stage

    private let chrome = StageTile.chrome
    private let phone = CGSize(width: 440, height: 912)
    private let tablet = CGSize(width: 860, height: 1172)

    private func tiles(_ frames: [CGSize]) -> [StageCanvasTile] {
        frames.enumerated().map { StageCanvasTile(id: "d\($0.offset)", frame: $0.element) }
    }

    func testTidyShowsEveryDeviceAtOneScaleSoATabletStaysLarger() {
        let size = CGSize(width: 1300, height: 760)
        let tiles = tiles([phone, tablet])
        let layout = StageArrangement.tidy(tiles, chrome: chrome, in: size)
        assertLaidOut(layout, tiles, in: size)
        XCTAssertEqual(layout["d0"]?.scale, layout["d1"]?.scale)
        let phoneCard = layout["d0"]!.cardSize(frame: phone, chrome: chrome)
        let tabletCard = layout["d1"]!.cardSize(frame: tablet, chrome: chrome)
        XCTAssertGreaterThan(tabletCard.height, phoneCard.height)
    }

    func testTidyPicksRowsAndColumnsByHowManyDevicesThereAre() {
        let wide = CGSize(width: 1500, height: 760)
        let four = tiles(Array(repeating: phone, count: 4))
        let row = StageArrangement.tidy(four, chrome: chrome, in: wide)
        assertLaidOut(row, four, in: wide)
        XCTAssertEqual(Set(row.values.map { $0.center.y.rounded() }).count, 1, "Four phones fit one row")

        let narrow = CGSize(width: 600, height: 1000)
        let three = tiles(Array(repeating: phone, count: 3))
        let stacked = StageArrangement.tidy(three, chrome: chrome, in: narrow)
        assertLaidOut(stacked, three, in: narrow)
        XCTAssertGreaterThan(stacked["d2"]!.center.y, stacked["d0"]!.center.y, "A third phone wraps to a new row")
        XCTAssertEqual(stacked["d2"]!.center.x, 0, accuracy: 0.5, "A short last row is centered")
    }

    func testTidyNeverEnlargesPastActualSizeAndToleratesNoRoom() {
        let huge = StageArrangement.tidy(tiles([phone]), chrome: chrome, in: CGSize(width: 5000, height: 5000))
        XCTAssertEqual(huge["d0"]?.scale, 1)
        let none = StageArrangement.tidy(tiles([phone, phone]), chrome: chrome, in: .zero)
        XCTAssertEqual(none.count, 2)
        XCTAssertTrue(none.values.allSatisfy { $0.scale > 0 })
    }

    func testMovingOneDeviceKeepsTheOthersAndTidyingReturns() {
        let canvas = StageCanvas()
        let size = CGSize(width: 1300, height: 760)
        let tiles = tiles([phone, phone, tablet])
        let tidy = canvas.layout(tiles, chrome: chrome, in: size)
        XCTAssertFalse(canvas.isArrangedByUser)

        canvas.hold(tidy)
        var moved = tidy["d0"]!
        moved.center.x += 120
        canvas.place("d0", at: moved)
        let layout = canvas.layout(tiles, chrome: chrome, in: size)
        XCTAssertTrue(canvas.isArrangedByUser)
        XCTAssertEqual(layout["d0"], moved)
        XCTAssertEqual(layout["d1"], tidy["d1"])
        XCTAssertEqual(layout["d2"], tidy["d2"])
        XCTAssertEqual(canvas.layout(tiles, chrome: chrome, in: CGSize(width: 1600, height: 900))["d1"], tidy["d1"],
                       "A device the user placed stays put as the window grows")

        canvas.tidy()
        XCTAssertEqual(canvas.layout(tiles, chrome: chrome, in: size), tidy)
    }

    func testADeviceJoiningTheUsersArrangementGoesBesideItOrCascades() {
        let canvas = StageCanvas()
        let size = CGSize(width: 1600, height: 800)
        let two = tiles([phone, phone])
        canvas.hold(StageArrangement.tidy(two, chrome: chrome, in: CGSize(width: 900, height: 800)))
        let three = two + [StageCanvasTile(id: "new", frame: phone)]
        let layout = canvas.layout(three, chrome: chrome, in: size)
        let placed = layout["new"]!
        XCTAssertEqual(placed.scale, layout["d0"]!.scale, accuracy: 0.0001)
        XCTAssertGreaterThan(placed.cardRect(frame: phone, chrome: chrome).minX,
                             layout["d1"]!.cardRect(frame: phone, chrome: chrome).maxX)

        let crowded = canvas.layout(three, chrome: chrome, in: CGSize(width: 900, height: 800))["new"]!
        XCTAssertEqual(crowded.center, .zero, "Without room beside the others it starts at the stage's center")

        canvas.hold(canvas.layout([two[1]], chrome: chrome, in: size))
        XCTAssertNotNil(canvas.placements["d0"], "A device discovery lost for now keeps its place")
    }

    func testResizingAnEdgeScalesTheDeviceAndKeepsTheOppositeEdge() {
        let start = StagePlacement(center: CGPoint(x: 100, y: 50), scale: 0.5)
        let before = start.cardRect(frame: phone, chrome: chrome)
        let wider = StageArrangement.resized(start, frame: phone, chrome: chrome, edge: .trailing,
                                             by: CGSize(width: 110, height: 0))
        let after = wider.cardRect(frame: phone, chrome: chrome)
        XCTAssertEqual(wider.scale, 0.75, accuracy: 0.0001)
        XCTAssertEqual(after.minX, before.minX, accuracy: 0.001)
        XCTAssertEqual(after.minY, before.minY, accuracy: 0.001)

        let corner = StageArrangement.resized(start, frame: phone, chrome: chrome, edge: .topLeading,
                                              by: CGSize(width: -44, height: -10))
        let cornerRect = corner.cardRect(frame: phone, chrome: chrome)
        XCTAssertGreaterThan(corner.scale, start.scale)
        XCTAssertEqual(cornerRect.maxX, before.maxX, accuracy: 0.001)
        XCTAssertEqual(cornerRect.maxY, before.maxY, accuracy: 0.001)

        let tiny = StageArrangement.resized(start, frame: phone, chrome: chrome, edge: .bottom,
                                            by: CGSize(width: 0, height: -2000))
        XCTAssertEqual(tiny.scale, StageArrangement.scaleRange(for: phone).lowerBound, accuracy: 0.0001)
    }

    func testADraggedCardKeepsItsTitleBarOnTheStage() {
        let size = CGSize(width: 1000, height: 700)
        let card = CGSize(width: 300, height: 600)
        let far = StagePlacement(center: CGPoint(x: 2000, y: -2000), scale: 0.5)
        let kept = StageArrangement.keepingVisible(far, card: card, in: size)
        let rect = CGRect(x: kept.center.x - card.width / 2, y: kept.center.y - card.height / 2,
                          width: card.width, height: card.height)
        XCTAssertEqual(rect.minY, -size.height / 2, accuracy: 0.001, "The title bar stays below the stage's top")
        XCTAssertEqual(size.width / 2 - rect.minX, StageArrangement.visibleReach, accuracy: 0.001)
    }

    func testZoomingTheDeviceInControlFreezesTheRest() {
        let canvas = StageCanvas()
        let size = CGSize(width: 1300, height: 760)
        let tiles = tiles([phone, phone])
        let tidy = canvas.layout(tiles, chrome: chrome, in: size)
        canvas.didShow(tiles, chrome: chrome, in: size)
        canvas.scale("d1", by: 1.25)
        let layout = canvas.layout(tiles, chrome: chrome, in: size)
        XCTAssertEqual(layout["d1"]!.scale, tidy["d1"]!.scale * 1.25, accuracy: 0.0001)
        XCTAssertEqual(layout["d0"], tidy["d0"])
        XCTAssertEqual(canvas.order.last, "d1")
        canvas.showActualSize("d0")
        XCTAssertEqual(canvas.layout(tiles, chrome: chrome, in: size)["d0"]?.scale, 1)
    }

    func testCompactRowKeepsItsShapeWithAGapBetweenDevices() {
        let ratio = StageRow<EmptyView>.aspectRatio(of: [phone, tablet])
        let gap = StageRow<EmptyView>.gapFraction * tablet.height
        XCTAssertEqual(ratio, (phone.width + tablet.width + gap) / tablet.height, accuracy: 0.0001)
        XCTAssertEqual(StageRow<EmptyView>.aspectRatio(of: [phone]), phone.width / phone.height, accuracy: 0.0001)
    }

    func testCompactRowMatchesTheSizesAndOrderOnTheStage() {
        let canvas = StageCanvas()
        let size = CGSize(width: 1500, height: 900)
        let two = tiles([phone, tablet])
        XCTAssertEqual(canvas.row(two), two, "A tidy stage shows every device at one scale")

        // The user halves the tablet and puts it to the left of the phone.
        canvas.hold(canvas.layout(two, chrome: chrome, in: size))
        canvas.place("d0", at: StagePlacement(center: CGPoint(x: 300, y: 40), scale: 0.8))
        canvas.place("d1", at: StagePlacement(center: CGPoint(x: -200, y: 0), scale: 0.4))
        let row = canvas.row(two)
        XCTAssertEqual(row.map(\.id), ["d1", "d0"])
        XCTAssertEqual(row[0].frame.height / row[1].frame.height, tablet.height * 0.4 / (phone.height * 0.8), accuracy: 0.0001)
        XCTAssertEqual(row[0].frame.width / row[0].frame.height, tablet.width / tablet.height, accuracy: 0.0001)

        let joined = canvas.row([StageCanvasTile(id: "new", frame: phone)] + two)
        XCTAssertEqual(joined.map(\.id), ["d1", "d0", "new"], "A device without a place on the stage comes last")

        canvas.tidy()
        XCTAssertEqual(canvas.row(two), two)
    }

    func testAnAndroidPhoneLinesUpWithAnIPhone() throws {
        func display(_ json: String) throws -> DisplayInfo {
            try JSONDecoder().decode(DisplayInfo.self, from: Data(json.utf8))
        }
        let android = try display("""
            {"pixelWidth": 1188, "pixelHeight": 2790, "pointScale": 1, "androidRotation": 0, "androidDensity": 520}
            """)
        let iPhone = try display(#"{"pixelWidth": 1206, "pixelHeight": 2622, "pointScale": 3}"#)
        func frame(_ display: DisplayInfo, _ style: DeviceFrameStyle) -> CGSize {
            style.outerSize(screenWidth: display.previewPointWidth, screenAspectRatio: display.pixelWidth / display.pixelHeight)
        }
        XCTAssertEqual(frame(android, .android).height / frame(iPhone, .iPhone).height, 1, accuracy: 0.05)
    }

    private func assertLaidOut(_ layout: [String: StagePlacement], _ tiles: [StageCanvasTile], in size: CGSize,
                               file: StaticString = #filePath, line: UInt = #line) {
        let bounds = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            .insetBy(dx: -0.5, dy: -0.5)
        let rects = tiles.map { layout[$0.id]!.cardRect(frame: $0.frame, chrome: chrome) }
        for (index, rect) in rects.enumerated() {
            XCTAssertTrue(bounds.contains(rect), "Card \(index) \(rect) leaves \(size)", file: file, line: line)
            for other in rects[(index + 1)...] {
                XCTAssertFalse(rect.insetBy(dx: 0.5, dy: 0.5).intersects(other), "Cards overlap", file: file, line: line)
            }
        }
    }
}
