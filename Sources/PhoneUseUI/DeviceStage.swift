import PhoneUseKit
import SwiftUI

/// One screen model per device on the stage, so every device keeps its own preview, recording
/// and geometry. A device that leaves the stage ends its preview; its model is kept, with the
/// last geometry, should it come back.
@MainActor
final class StageScreens: ObservableObject {
    /// Each device's frame in its own points, as its preview last reported.
    @Published private(set) var frameSizes: [String: CGSize] = [:]
    /// The staged devices whose preview is open or opening.
    @Published private(set) var requested: Set<String> = []
    private var models: [String: ScreenModel] = [:]
    /// Stands in while nothing is selected.
    private let idle: ScreenModel
    private let make: @MainActor () -> ScreenModel

    init(make: @escaping @MainActor () -> ScreenModel = { ScreenModel() }) {
        self.make = make
        idle = make()
    }

    func model(for deviceID: String?) -> ScreenModel {
        guard let deviceID else { return idle }
        if let model = models[deviceID] { return model }
        let model = make()
        models[deviceID] = model
        return model
    }

    func existingModel(for deviceID: String) -> ScreenModel? {
        models[deviceID]
    }

    func setFrameSize(_ size: CGSize, for id: String) {
        if frameSizes[id] != size { frameSizes[id] = size }
    }

    func setRequested(_ isRequested: Bool, for id: String) {
        if requested.contains(id) != isRequested { requested.formSymmetricDifference([id]) }
    }

    /// Ends the previews of devices no longer on the stage, so selecting one again waits for an
    /// explicit connection, as selection alone never opens a session.
    func endPreviews(except staged: Set<String>) {
        for (id, model) in models where !staged.contains(id) && model.requestedDeviceID != nil {
            model.cancelConnection()
        }
    }
}

/// Keeps one staged device's preview running and its lock state current, however the stage
/// shows it, and reports the size of its frame and whether its preview is open. The device in
/// control reads its lock state more often, for the unlock control.
struct StageScreenRunner: View {
    let device: DeviceSummary
    @ObservedObject var screen: ScreenModel
    let isActive: Bool
    let screens: StageScreens

    /// The screen restarts only when the device changes, switches link or becomes (un)ready, not
    /// on every status update.
    private var screenKey: String {
        "\(device.udid)|\(device.connection)|\(device.isReady)|\(screen.requestedDeviceID ?? "")|\(screen.reconnectGeneration)"
    }

    private var lockKey: String {
        "\(device.id)|\(device.connection)|\(device.state)|\(device.paired == true)"
    }

    var body: some View {
        Color.clear
            .task(id: screenKey) { await screen.run(device: device) }
            .onChange(of: lockKey, initial: true) { screen.observeLockState(for: device) }
            .task(id: "\(lockKey)|\(isActive)") {
                guard device.isReady else { return }
                while !Task.isCancelled {
                    await screen.refreshLockState(for: device)
                    do { try await Task.sleep(for: isActive ? .milliseconds(750) : .seconds(3)) } catch { return }
                }
            }
            .onChange(of: screen.naturalFrameSize(for: device, live: screen.liveStream(for: device) != nil),
                      initial: true) { _, size in screens.setFrameSize(size, for: device.id) }
            .onChange(of: screen.requestedDeviceID == device.id && screen.connectionError == nil, initial: true) { _, isRequested in
                screens.setRequested(isRequested, for: device.id)
            }
            .onDisappear { screens.setRequested(false, for: device.id) }
            .accessibilityHidden(true)
    }
}

extension ScreenModel {
    /// The device frame's width over its height, as the preview draws it.
    func frameAspectRatio(for device: DeviceSummary?, live: Bool) -> CGFloat {
        let size = naturalFrameSize(for: device, live: live)
        return size.width / size.height
    }

    /// The device frame's size in the device's own points, so devices side by side show at one
    /// scale and a tablet stays larger than a phone. Until a device has shown its screen, its
    /// width is a typical one for its kind.
    func naturalFrameSize(for device: DeviceSummary?, live: Bool) -> CGSize {
        let style = DeviceFrameStyle(device, showsInnerPanel: showsInnerPanel, showsResizableScene: showsResizableScene)
        let width = previewPointWidth.map { CGFloat($0) }
            ?? Self.typicalScreenWidth(for: device, style: style, aspectRatio: aspectRatio)
        let flat = style.outerSize(screenWidth: max(width, 1), screenAspectRatio: aspectRatio)
        return live && style == .foldableInner && panelMirror != nil ? DuoPose.halfOpenSize(flat) : flat
    }

    private static func typicalScreenWidth(for device: DeviceSummary?, style: DeviceFrameStyle,
                                           aspectRatio: CGFloat) -> CGFloat {
        let shortSide: CGFloat = if style == .iPad || device?.isPad == true {
            820
        } else if style == .foldableInner {
            690
        } else if device?.isAndroid == true {
            DisplayInfo.typicalAndroidShortSide
        } else {
            402
        }
        return aspectRatio > 1 ? shortSide * aspectRatio : shortSide
    }

    func liveStream(for device: DeviceSummary) -> (any ScreenStream)? {
        guard device.isReady, requestedDeviceID == device.id, isShowingDevice(device.id) else { return nil }
        return stream
    }
}

// MARK: Free stage

/// A device on the free stage and the size of its frame in the device's own points.
struct StageCanvasTile: Equatable, Identifiable {
    var id: String
    var frame: CGSize
}

/// Where a device's card sits on the free stage: its center, measured from the stage's center,
/// and the scale of its device frame in view points per device point.
struct StagePlacement: Codable, Equatable {
    var center: CGPoint
    var scale: CGFloat

    func cardSize(frame: CGSize, chrome: CGSize) -> CGSize {
        CGSize(width: frame.width * scale + chrome.width, height: frame.height * scale + chrome.height)
    }

    func cardRect(frame: CGSize, chrome: CGSize) -> CGRect {
        let size = cardSize(frame: frame, chrome: chrome)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }
}

enum StageArrangement {
    static let spacing: CGFloat = 16
    /// Tidying never enlarges a device past its actual size.
    static let maximumTidyScale: CGFloat = 1
    static let maximumScale: CGFloat = 2
    /// The shortest a device frame's longer side gets when the user shrinks it.
    static let minimumFrameLength: CGFloat = 140
    /// How much of a card stays on the stage across, so it can be dragged back.
    static let visibleReach: CGFloat = 80
    /// How much of a card's top stays on the stage, so its title bar can be dragged.
    static let visibleHeader: CGFloat = 48

    /// The tidy arrangement for however many devices there are: all at one scale, so a tablet
    /// shows larger than a phone, in rows of the column count that shows them largest, centered
    /// on a stage of `size`.
    static func tidy(_ tiles: [StageCanvasTile], chrome: CGSize, in size: CGSize,
                     spacing: CGFloat = spacing) -> [String: StagePlacement] {
        guard !tiles.isEmpty else { return [:] }
        func rows(_ columns: Int) -> [[StageCanvasTile]] {
            stride(from: 0, to: tiles.count, by: columns).map { Array(tiles[$0..<min($0 + columns, tiles.count)]) }
        }
        var best: (columns: Int, scale: CGFloat)?
        for columns in 1...tiles.count {
            let rows = rows(columns)
            var scale = CGFloat.greatestFiniteMagnitude
            for row in rows {
                let room = size.width - CGFloat(row.count) * chrome.width - spacing * CGFloat(row.count - 1)
                scale = min(scale, room / max(row.map(\.frame.width).reduce(0, +), 1))
            }
            let heights = rows.map { $0.map(\.frame.height).max() ?? 0 }.reduce(0, +)
            let room = size.height - CGFloat(rows.count) * chrome.height - spacing * CGFloat(rows.count - 1)
            scale = min(scale, room / max(heights, 1))
            // Fewer columns win a tie.
            if let current = best, scale <= current.scale * 1.001 { continue }
            best = (columns, scale)
        }
        let columns = best?.columns ?? tiles.count
        let scale = min(max(best?.scale ?? 0, 0.01), maximumTidyScale)
        let laidOut = rows(columns)
        let rowSizes = laidOut.map { row in
            CGSize(width: row.map { $0.frame.width * scale + chrome.width }.reduce(0, +) + spacing * CGFloat(row.count - 1),
                   height: (row.map(\.frame.height).max() ?? 0) * scale + chrome.height)
        }
        var y = -(rowSizes.map(\.height).reduce(0, +) + spacing * CGFloat(laidOut.count - 1)) / 2
        var placements: [String: StagePlacement] = [:]
        for (row, rowSize) in zip(laidOut, rowSizes) {
            var x = -rowSize.width / 2
            for tile in row {
                let width = tile.frame.width * scale + chrome.width
                placements[tile.id] = StagePlacement(center: CGPoint(x: x + width / 2, y: y + rowSize.height / 2),
                                                     scale: scale)
                x += width + spacing
            }
            y += rowSize.height + spacing
        }
        return placements
    }

    /// Where a device that joins an arrangement the user made goes: at the others' usual scale,
    /// beside them when there is room, otherwise cascading from the stage's center.
    static func joining(_ tile: StageCanvasTile, beside placed: [(tile: StageCanvasTile, placement: StagePlacement)],
                        chrome: CGSize, in size: CGSize, cascade: Int) -> StagePlacement {
        let scales = placed.map(\.placement.scale).sorted()
        let scale = scales.isEmpty
            ? tidy([tile], chrome: chrome, in: size)[tile.id]?.scale ?? 1
            : scales[scales.count / 2]
        let card = StagePlacement(center: .zero, scale: scale).cardSize(frame: tile.frame, chrome: chrome)
        let rects = placed.map { $0.placement.cardRect(frame: $0.tile.frame, chrome: chrome) }
        if let first = rects.first {
            let bounds = rects.dropFirst().reduce(first) { $0.union($1) }
            let beside = CGPoint(x: bounds.maxX + spacing + card.width / 2, y: bounds.midY)
            if beside.x + card.width / 2 <= size.width / 2 { return StagePlacement(center: beside, scale: scale) }
        }
        let step = CGFloat(cascade % 6) * 28
        return StagePlacement(center: CGPoint(x: step, y: step), scale: scale)
    }

    /// `placement` moved just enough that part of its card stays on a stage of `size`, its title
    /// bar included.
    static func keepingVisible(_ placement: StagePlacement, card: CGSize, in size: CGSize) -> StagePlacement {
        let half = CGSize(width: size.width / 2, height: size.height / 2)
        var center = placement.center
        let reach = min(visibleReach, card.width)
        center.x = min(max(center.x, -half.width - card.width / 2 + reach), half.width + card.width / 2 - reach)
        let top = center.y - card.height / 2
        let keptTop = min(max(top, -half.height), half.height - visibleHeader)
        if keptTop != top { center.y = keptTop + card.height / 2 }
        return StagePlacement(center: center, scale: placement.scale)
    }

    static func scaleRange(for frame: CGSize) -> ClosedRange<CGFloat> {
        let minimum = minimumFrameLength / max(frame.width, frame.height, 1)
        return min(minimum, maximumScale)...maximumScale
    }

    /// `start` after dragging `edge` of its card by `translation`, keeping the frame's shape. The
    /// opposite edge or corner stays put; dragging a side keeps the card's top or leading edge.
    static func resized(_ start: StagePlacement, frame: CGSize, chrome: CGSize, edge: CompactFrameEdge,
                        by translation: CGSize) -> StagePlacement {
        let startSize = start.cardSize(frame: frame, chrome: chrome)
        // +1 for the bottom edge, which grows as the pointer moves down.
        let down = -edge.vertical
        var scales: [CGFloat] = []
        if edge.horizontal != 0 {
            scales.append((startSize.width + edge.horizontal * translation.width - chrome.width) / max(frame.width, 1))
        }
        if down != 0 {
            scales.append((startSize.height + down * translation.height - chrome.height) / max(frame.height, 1))
        }
        let range = scaleRange(for: frame)
        let wanted = scales.max { abs($0 - start.scale) < abs($1 - start.scale) } ?? start.scale
        let scale = min(max(wanted, range.lowerBound), range.upperBound)
        let size = StagePlacement(center: .zero, scale: scale).cardSize(frame: frame, chrome: chrome)
        let anchor = CGPoint(x: edge.horizontal < 0 ? 1 : 0, y: down < 0 ? 1 : 0)
        let fixed = CGPoint(x: start.center.x - startSize.width / 2 + anchor.x * startSize.width,
                            y: start.center.y - startSize.height / 2 + anchor.y * startSize.height)
        return StagePlacement(center: CGPoint(x: fixed.x + (0.5 - anchor.x) * size.width,
                                              y: fixed.y + (0.5 - anchor.y) * size.height),
                              scale: scale)
    }
}

/// The free stage's arrangement. Devices stay tidy until the user moves or scales one; from
/// then on each stays where the user put it, and a device that joins goes beside them.
/// Tidying returns to the arrangement for however many devices there are. The group the stage
/// shows keeps the arrangement, saved as each change ends.
@MainActor
final class StageCanvas: ObservableObject {
    /// Where the user put each device; empty while the stage keeps itself tidy.
    @Published private(set) var placements: [String: StagePlacement]
    /// The arrangement last loaded or saved.
    private(set) var saved: [String: StagePlacement]
    private let save: ([String: StagePlacement]) -> Void
    /// Back to front.
    @Published private(set) var order: [String] = []
    /// The devices and stage last shown, for commands from the toolbar.
    private var shown: (tiles: [StageCanvasTile], size: CGSize, chrome: CGSize)?

    init(placements: [String: StagePlacement] = [:], save: @escaping ([String: StagePlacement]) -> Void = { _ in }) {
        self.placements = placements
        saved = placements
        self.save = save
    }

    var isArrangedByUser: Bool { !placements.isEmpty }

    /// Saves the arrangement once a drag or another change to it has ended.
    func commit() {
        guard placements != saved else { return }
        saved = placements
        save(placements)
    }

    /// Where every device shows on a stage of `size`.
    func layout(_ tiles: [StageCanvasTile], chrome: CGSize, in size: CGSize) -> [String: StagePlacement] {
        guard isArrangedByUser else { return StageArrangement.tidy(tiles, chrome: chrome, in: size) }
        var placed: [(tile: StageCanvasTile, placement: StagePlacement)] = []
        var joining = 0
        for tile in tiles {
            let placement: StagePlacement
            if let stored = placements[tile.id] {
                placement = stored
            } else {
                placement = StageArrangement.joining(tile, beside: placed, chrome: chrome, in: size, cascade: joining)
                joining += 1
            }
            placed.append((tile, placement))
        }
        var layout: [String: StagePlacement] = [:]
        for (tile, placement) in placed {
            let card = placement.cardSize(frame: tile.frame, chrome: chrome)
            layout[tile.id] = StageArrangement.keepingVisible(placement, card: card, in: size)
        }
        return layout
    }

    /// The devices as the compact window's row shows them, to match this stage: once the user
    /// arranged it, at the sizes they have here relative to each other, from left to right. A
    /// device that has no place here yet comes last, at the others' usual scale.
    func row(_ tiles: [StageCanvasTile]) -> [StageCanvasTile] {
        let scales = tiles.compactMap { placements[$0.id]?.scale }.sorted()
        guard !scales.isEmpty else { return tiles }
        let usual = scales[scales.count / 2]
        func x(_ tile: StageCanvasTile) -> CGFloat { placements[tile.id]?.center.x ?? .infinity }
        return tiles.sorted { x($0) < x($1) }.map { tile in
            let scale = placements[tile.id]?.scale ?? usual
            return StageCanvasTile(id: tile.id, frame: CGSize(width: tile.frame.width * scale,
                                                              height: tile.frame.height * scale))
        }
    }

    func didShow(_ tiles: [StageCanvasTile], chrome: CGSize, in size: CGSize) {
        shown = (tiles, size, chrome)
    }

    /// Keeps every device where it shows now, so a change to one leaves the others in place. A
    /// device discovery has lost for now keeps its own.
    func hold(_ layout: [String: StagePlacement]) {
        placements.merge(layout) { $1 }
    }

    func place(_ id: String, at placement: StagePlacement) {
        placements[id] = placement
    }

    func bringToFront(_ id: String) {
        guard order.last != id else { return }
        order.removeAll { $0 == id }
        order.append(id)
    }

    func zIndex(of id: String) -> Double {
        Double(order.firstIndex(of: id) ?? -1)
    }

    /// Returns to the tidy arrangement for however many devices there are.
    func tidy() {
        placements = [:]
        commit()
    }

    /// Scales one device about its center, as the toolbar's zoom buttons do.
    func scale(_ id: String, by factor: CGFloat) {
        guard let current = currentPlacement(of: id) else { return }
        setScale(of: id, to: current.scale * factor)
    }

    /// Shows one device at its actual size, a view point per device point.
    func showActualSize(_ id: String) {
        setScale(of: id, to: 1)
    }

    private func currentPlacement(of id: String) -> StagePlacement? {
        guard let shown else { return nil }
        return layout(shown.tiles, chrome: shown.chrome, in: shown.size)[id]
    }

    private func setScale(of id: String, to scale: CGFloat) {
        guard let shown, let tile = shown.tiles.first(where: { $0.id == id }) else { return }
        let layout = layout(shown.tiles, chrome: shown.chrome, in: shown.size)
        guard var placement = layout[id] else { return }
        hold(layout)
        let range = StageArrangement.scaleRange(for: tile.frame)
        placement.scale = min(max(scale, range.lowerBound), range.upperBound)
        let card = placement.cardSize(frame: tile.frame, chrome: shown.chrome)
        place(id, at: StageArrangement.keepingVisible(placement, card: card, in: shown.size))
        bringToFront(id)
        commit()
    }
}

/// The free stage's arrangement for each group, so switching between groups leaves them as they were.
@MainActor
final class StageCanvases: ObservableObject {
    private var canvases: [DeviceGroup.ID: StageCanvas] = [:]
    /// Stands in while a single device shows.
    private let idle = StageCanvas()

    /// The group's canvas. One whose group changed elsewhere, such as by losing a device, starts
    /// again from what the group has.
    func canvas(for group: DeviceGroup?, in model: DeviceListModel) -> StageCanvas {
        guard let group else { return idle }
        if let canvas = canvases[group.id], canvas.saved == group.placements { return canvas }
        let canvas = StageCanvas(placements: group.placements) { [weak model, id = group.id] in
            model?.setPlacements($0, forGroup: id)
        }
        canvases[group.id] = canvas
        return canvas
    }
}

/// What a card on the free stage reports as the user drags its title bar or its edges.
struct StageCardDrag {
    /// The pointer's travel since the drag began.
    var move: (CGSize) -> Void
    var resize: (CompactFrameEdge, CGSize) -> Void
    var end: () -> Void
}

/// Devices placed freely on the stage: the user drags a card by its title bar and scales it by
/// its edges, and the device in control comes to the front.
struct StageCanvasView<Card: View>: View {
    @ObservedObject var canvas: StageCanvas
    let tiles: [StageCanvasTile]
    let selection: String?
    let activate: (String) -> Void
    @ViewBuilder let card: (String, StageCardDrag) -> Card
    @State private var dragStart: (id: String, placement: StagePlacement)?

    var body: some View {
        GeometryReader { area in
            let size = area.size
            let chrome = StageTile.chrome
            let layout = canvas.layout(tiles, chrome: chrome, in: size)
            ZStack(alignment: .topLeading) {
                Color.clear
                ForEach(tiles) { tile in
                    if let placement = layout[tile.id] {
                        let cardSize = placement.cardSize(frame: tile.frame, chrome: chrome)
                        card(tile.id, drag(tile, layout: layout, in: size))
                            .frame(width: cardSize.width, height: cardSize.height)
                            .position(x: size.width / 2 + placement.center.x, y: size.height / 2 + placement.center.y)
                            .zIndex(canvas.zIndex(of: tile.id))
                    }
                }
            }
            .onChange(of: StageCanvasSnapshot(tiles: tiles, size: size), initial: true) { _, snapshot in
                canvas.didShow(snapshot.tiles, chrome: chrome, in: snapshot.size)
            }
            .onChange(of: tiles.map(\.id)) {
                // A device that joins the user's arrangement keeps the place it first showed in.
                guard canvas.isArrangedByUser else { return }
                canvas.hold(canvas.layout(tiles, chrome: chrome, in: size))
                canvas.commit()
            }
        }
        .onChange(of: selection, initial: true) { _, id in
            if let id { canvas.bringToFront(id) }
        }
    }

    private func drag(_ tile: StageCanvasTile, layout: [String: StagePlacement], in size: CGSize) -> StageCardDrag {
        let chrome = StageTile.chrome
        return StageCardDrag(
            move: { translation in
                let start = begin(tile.id, layout: layout)
                let moved = StagePlacement(center: CGPoint(x: start.center.x + translation.width,
                                                           y: start.center.y + translation.height),
                                           scale: start.scale)
                let card = moved.cardSize(frame: tile.frame, chrome: chrome)
                canvas.place(tile.id, at: StageArrangement.keepingVisible(moved, card: card, in: size))
            },
            resize: { edge, translation in
                let start = begin(tile.id, layout: layout)
                canvas.place(tile.id, at: StageArrangement.resized(start, frame: tile.frame, chrome: chrome,
                                                                   edge: edge, by: translation))
            },
            end: {
                dragStart = nil
                canvas.commit()
            })
    }

    /// The card's placement when the drag began. Starting a drag keeps every device where it
    /// shows, brings this one forward and gives it control, as dragging a window's title bar would.
    private func begin(_ id: String, layout: [String: StagePlacement]) -> StagePlacement {
        if let dragStart, dragStart.id == id { return dragStart.placement }
        let start = layout[id] ?? StagePlacement(center: .zero, scale: 1)
        canvas.hold(layout)
        canvas.bringToFront(id)
        activate(id)
        dragStart = (id, start)
        return start
    }
}

private struct StageCanvasSnapshot: Equatable {
    var tiles: [StageCanvasTile]
    var size: CGSize
}

// MARK: Compact row

/// Several devices side by side in the compact window, sized relative to each other as their
/// frames are, with the window fitted around the row. Dragging the row's border scales them all, as with one device.
struct StageRow<Tile: View>: View {
    let tiles: [StageCanvasTile]
    @ObservedObject var compactWindow: CompactWindowController
    @ViewBuilder let tile: (String) -> Tile

    /// The space between two devices, relative to the tallest frame, so the row keeps its shape
    /// at any size.
    static var gapFraction: CGFloat { 0.06 }

    /// The row's width over its height.
    static func aspectRatio(of frames: [CGSize]) -> CGFloat {
        let height = max(frames.map(\.height).max() ?? 1, 1)
        let width = frames.map(\.width).reduce(0, +) + gapFraction * height * CGFloat(max(frames.count - 1, 0))
        return width / height
    }

    var body: some View {
        GeometryReader { area in
            let height = max(tiles.map(\.frame.height).max() ?? 1, 1)
            let ratio = Self.aspectRatio(of: tiles.map(\.frame))
            let scale = max(min(area.size.width / (ratio * height), area.size.height / height), 0.01)
            HStack(alignment: .center, spacing: Self.gapFraction * height * scale) {
                ForEach(tiles) { item in
                    tile(item.id)
                        .frame(width: item.frame.width * scale, height: item.frame.height * scale)
                }
            }
            .frame(width: ratio * height * scale, height: height * scale)
            .overlay { CompactFrameResizer(controller: compactWindow, frameAspectRatio: ratio) }
            .frame(width: area.size.width, height: area.size.height)
        }
        .padding(CompactLayout.screenInsets)
    }
}

// MARK: Tiles

/// What a tile shows instead of the device frame, such as a hibernated simulator.
struct StageTileStatus {
    /// Nil shows progress.
    var systemImage: String?
    var title: String
    var detail: String?
    var action: (title: String, run: () -> Void)?

    static func progress(_ title: String) -> StageTileStatus {
        StageTileStatus(systemImage: nil, title: title)
    }
}

struct StageTileActions {
    /// Moves control to the device, without sending it the click.
    var activate: () -> Void
    /// Shows the device alone.
    var enlarge: () -> Void
    var remove: () -> Void
    var connect: () -> Void
    var cancel: () -> Void
}

/// One device among several: a card with its name, screen and who is using it on the free
/// stage, or the bare frame in the compact window's row.
struct StageTile: View {
    enum Style: Equatable {
        case card
        case bare
    }

    let device: DeviceSummary
    @ObservedObject var screen: ScreenModel
    let style: Style
    let isActive: Bool
    let allowsInput: Bool
    let occupant: DeviceOccupant?
    let status: StageTileStatus?
    let actions: StageTileActions
    /// Moves and scales the card on the free stage.
    var drag: StageCardDrag?
    @State private var isHovered = false

    static let padding: CGFloat = 10
    static let spacing: CGFloat = 8
    static let headerHeight: CGFloat = 32
    static let footerHeight: CGFloat = 24
    /// The card's room around its device frame.
    static let chrome = CGSize(width: 2 * padding,
                               height: 2 * padding + 2 * spacing + headerHeight + footerHeight)
    private static let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    private var liveStream: (any ScreenStream)? { screen.liveStream(for: device) }

    private var frameStyle: DeviceFrameStyle {
        DeviceFrameStyle(device, showsInnerPanel: screen.showsInnerPanel, showsResizableScene: screen.showsResizableScene)
    }

    var body: some View {
        switch style {
        case .card: card
        case .bare: bare
        }
    }

    // MARK: Card

    private var card: some View {
        VStack(spacing: Self.spacing) {
            header
                .frame(height: Self.headerHeight)
            screenArea(standby: { standby })
            footer
                .frame(height: Self.footerHeight)
        }
        .padding(Self.padding)
        // Opaque, since cards may overlap. Only the background casts the shadow, so the live
        // screen above it is not drawn twice.
        .background {
            ZStack {
                Self.shape.fill(Color(nsColor: .windowBackgroundColor))
                    .shadow(color: .black.opacity(isActive ? 0.28 : 0.18), radius: isActive ? 14 : 8, y: 4)
                Self.shape.fill(isActive ? Color.accentColor.opacity(0.1) : Color.primary.opacity(isHovered ? 0.05 : 0.02))
            }
        }
        .overlay {
            Self.shape.strokeBorder(isActive ? Color.accentColor : Color.primary.opacity(isHovered ? 0.18 : 0.1),
                                    lineWidth: isActive ? 2 : 1)
        }
        .overlay {
            if let drag { StageCardResizer(drag: drag) }
        }
        .contentShape(Self.shape)
        .onHover { isHovered = $0 }
        .animation(.smooth(duration: 0.2), value: isActive)
        .animation(.smooth(duration: 0.15), value: isHovered)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(device.name)
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(.callout.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            ZStack(alignment: .trailing) {
                if isActive {
                    ControlTag()
                        .opacity(isHovered ? 0 : 1)
                }
                HStack(spacing: 4) {
                    TileButton(title: L("Show Alone"), systemImage: "arrow.up.left.and.arrow.down.right", action: actions.enlarge)
                    TileButton(title: L("Remove from Group"), systemImage: "xmark", action: actions.remove)
                }
                .opacity(isHovered ? 1 : 0)
            }
        }
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: actions.activate)
        .simultaneousGesture(TapGesture(count: 2).onEnded(actions.enlarge))
        .simultaneousGesture(moveGesture)
        .help(L("Drag to move; double-click to show alone"))
    }

    /// Drags the card by its title bar or its status line, like a window.
    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { drag?.move($0.translation) }
            .onEnded { _ in drag?.end() }
    }

    /// The system, how the device is connected and, while the screen streams, its frame rate.
    private var subtitle: String {
        let frameRate = liveStream == nil ? nil : screen.framesPerSecond.map { String(format: "%.0f fps", $0) }
        return [device.osDescription ?? device.platformName, device.connectionDescription, frameRate]
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 6) {
            if let occupant {
                AgentBadge(occupant: occupant)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(occupant.expires == nil ? L("In use") : DeviceOccupant.operated(occupant.lastActive, now: context.date))
                }
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .help(occupant.usageDescription)
            } else {
                statusLine
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: actions.activate)
        .simultaneousGesture(moveGesture)
    }

    @ViewBuilder
    private var statusLine: some View {
        if liveStream != nil, screen.lockState == .locked {
            Label(L("Locked"), systemImage: "lock.fill")
                .foregroundStyle(.secondary)
        } else if screen.isConnecting {
            ProgressView().controlSize(.mini)
            Text(screen.status ?? L("Connecting…"))
                .foregroundStyle(.secondary)
        } else if let error = screen.connectionError {
            Label(L("Connection failed"), systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .help(error)
        } else if liveStream == nil, status == nil {
            Text(device.canStartSimulator ? L("Not running") : L("Not connected"))
                .foregroundStyle(.secondary)
        }
    }

    private var standby: some View {
        DeviceStandbyView(device: device,
                          isConnecting: screen.isShowingDevice(device.id) && screen.isConnecting,
                          status: screen.isShowingDevice(device.id) ? screen.status : nil,
                          error: screen.isShowingDevice(device.id) ? screen.connectionError : nil,
                          connect: actions.connect, cancel: actions.cancel)
    }

    // MARK: Bare

    /// The frame alone, outlined while in control, for the compact window's row.
    private var bare: some View {
        GeometryReader { geometry in
            let shortSide = min(geometry.size.width, geometry.size.height)
            let corners = frameStyle.outerCornerFractions
            let radius = max(corners.topLeading, corners.topTrailing, corners.bottomLeading, corners.bottomTrailing)
                * shortSide
            screenArea(standby: { standby })
                .overlay {
                    if isActive {
                        RoundedRectangle(cornerRadius: radius + 5, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2.5)
                            .padding(-5)
                            .allowsHitTesting(false)
                    }
                }
        }
        .onHover { isHovered = $0 }
        .animation(.smooth(duration: 0.2), value: isActive)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(device.name)
    }

    // MARK: Screen

    /// The device frame, or the reason it is not shown. A device not in control shows its screen
    /// behind a cover whose click only moves control to it.
    @ViewBuilder
    private func screenArea<Standby: View>(@ViewBuilder standby: () -> Standby) -> some View {
        let live = liveStream
        let isCovered = !isActive && live != nil
        Group {
            if let status {
                statusView(status)
            } else {
                // Tiles leave no room around the frame, so its shadow would end at the scroll
                // view's square edge; the card already sets the device apart.
                DeviceScreenView(screen: screen, stream: live, allowsInput: allowsInput, isFocused: isActive,
                                 frameStyle: frameStyle, buttons: device.buttons, isCompact: style == .bare,
                                 frameInsets: EdgeInsets()) {
                    standby()
                }
                .environment(\.showsDeviceFrameShadow, false)
                .environment(\.deviceScreenDimming, isCovered && isHovered ? 0.28 : 0)
            }
        }
        .overlay {
            if isCovered {
                focusCover
            }
        }
    }

    /// Takes clicks anywhere on the device. The frame darkens its own screen, so the shade
    /// keeps to the screen's shape instead of this rectangle.
    private var focusCover: some View {
        Color.clear
            .contentShape(Rectangle())
            .overlay {
                if isHovered {
                    VStack(spacing: 6) {
                        Text(style == .bare ? device.name : L("Click to control"))
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .glassCapsule()
                        Text(style == .bare ? L("Click to control") : L("The first click is not sent to the device"))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(8)
                    .environment(\.colorScheme, .dark)
                    .allowsHitTesting(false)
                }
            }
            .onTapGesture(perform: actions.activate)
            .accessibilityLabel(L("Control \(device.name)"))
            .accessibilityAddTraits(.isButton)
    }

    private func statusView(_ status: StageTileStatus) -> some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color.primary.opacity(0.06))
            .overlay {
                VStack(spacing: 8) {
                    if let image = status.systemImage {
                        Image(systemName: image)
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(status.title)
                        .font(.callout.weight(.semibold))
                    if let detail = status.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(4)
                    }
                    if let action = status.action {
                        Button(action.title, action: action.run)
                            .glassButton()
                    }
                }
                .multilineTextAlignment(.center)
                .padding(12)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: actions.activate)
    }
}

/// The edges of a card on the free stage, in its margin around the device: dragging one scales
/// the device and keeps the opposite edge in place.
private struct StageCardResizer: View {
    let drag: StageCardDrag
    private static let band: CGFloat = 7
    private static let corner: CGFloat = 16

    var body: some View {
        GeometryReader { geometry in
            ForEach(CompactFrameEdge.allCases, id: \.self) { edge in
                let rect = Self.rect(for: edge, in: geometry.size)
                Color.clear
                    .contentShape(Rectangle())
                    .pointerStyle(.frameResize(position: edge.pointerPosition))
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag.resize(edge, $0.translation) }
                            .onEnded { _ in drag.end() }
                    )
                    .help(L("Drag an edge to resize the device"))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
        .accessibilityHidden(true)
    }

    static func rect(for edge: CompactFrameEdge, in size: CGSize) -> CGRect {
        let band = Self.band, corner = Self.corner
        let across = max(size.width - 2 * corner, 0), down = max(size.height - 2 * corner, 0)
        switch edge {
        case .top: return CGRect(x: corner, y: 0, width: across, height: band)
        case .bottom: return CGRect(x: corner, y: size.height - band, width: across, height: band)
        case .leading: return CGRect(x: 0, y: corner, width: band, height: down)
        case .trailing: return CGRect(x: size.width - band, y: corner, width: band, height: down)
        case .topLeading: return CGRect(x: 0, y: 0, width: corner, height: corner)
        case .topTrailing: return CGRect(x: size.width - corner, y: 0, width: corner, height: corner)
        case .bottomLeading: return CGRect(x: 0, y: size.height - corner, width: corner, height: corner)
        case .bottomTrailing: return CGRect(x: size.width - corner, y: size.height - corner, width: corner, height: corner)
        }
    }
}

/// Marks the device in control on a multi-device stage.
struct ControlTag: View {
    var body: some View {
        Text(L("Controlling"))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.18), in: Capsule())
            .fixedSize()
    }
}

private struct TileButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(0.1), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
    }
}
