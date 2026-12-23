import PhoneUseRemote
import SwiftUI

/// What fills the screen while devices are shown, named the same in every menu that offers it.
enum RemoteLayoutChoice: String, CaseIterable, Identifiable {
    /// One device large, the others in the stack of small windows.
    case focused
    /// The stage with one device large and the others in a strip of previews.
    case primary
    /// The stage with every device the same size.
    case grid

    var id: Self { self }

    var title: String {
        switch self {
        case .focused: L("Single")
        case .primary: L("Stage · Main Screen")
        case .grid: L("Stage · Equal Size")
        }
    }

    var symbol: String {
        switch self {
        case .focused: "rectangle.portrait"
        case .primary: "squares.below.rectangle"
        case .grid: "square.grid.2x2"
        }
    }
}

/// The layout choices as a menu's checked items.
struct LayoutChoices: View {
    let current: RemoteLayoutChoice
    let choose: (RemoteLayoutChoice) -> Void

    var body: some View {
        Picker(L("Layout"), selection: Binding(get: { current }, set: { choose($0) })) {
            ForEach(RemoteLayoutChoice.allCases) { choice in
                Label(choice.title, systemImage: choice.symbol).tag(choice)
            }
        }
        .pickerStyle(.inline)
    }
}

// MARK: Equal stage

/// Every shown device the same size, as large as the screen allows them all to be. When that
/// would make them too small to touch accurately, they go onto pages, turned with buttons so a
/// swipe on a picture still reaches its device.
struct EqualStage: View {
    @ObservedObject var connection: MacConnection
    @Binding var keyboard: Bool
    /// Each pane's picture size, once it has one.
    @Binding var sizes: [String: CGSize]
    /// How much taller than wide the cells are.
    let aspect: Double
    @State private var page = 0

    private static let spacing: CGFloat = 4
    private static let pageBarHeight: CGFloat = 44
    /// The narrowest cell a finger still hits reliably.
    private static let minimumCellWidth = 64.0

    var body: some View {
        GeometryReader { geometry in
            let screens = connection.screens
            let paging = pages(for: screens.count, in: geometry.size)
            let current = min(page, paging.count - 1)
            let shown = Array(screens.dropFirst(current * paging.size).prefix(paging.size))
            VStack(spacing: Self.spacing) {
                PaneGrid(aspect: aspect, spacing: Self.spacing) {
                    ForEach(shown) { screen in
                        DevicePane(connection: connection, screen: screen,
                                   focused: screen.deviceID == connection.screen?.deviceID,
                                   keyboard: $keyboard,
                                   videoSize: Binding(get: { sizes[screen.deviceID] ?? .zero },
                                                      set: { sizes[screen.deviceID] = $0 }))
                    }
                }
                if paging.count > 1 {
                    PageBar(page: current, count: paging.count) { turn(to: $0, size: paging.size) }
                        .frame(height: Self.pageBarHeight)
                }
            }
            .onChange(of: connection.screen?.deviceID, initial: true) { _, deviceID in
                // The page follows the device being controlled, such as one chosen from the menu.
                guard let deviceID, let index = screens.firstIndex(where: { $0.deviceID == deviceID }) else { return }
                page = index / paging.size
            }
        }
    }

    /// How many devices a page shows, and how many pages there are.
    private func pages(for count: Int, in size: CGSize) -> (size: Int, count: Int) {
        let width = Double(size.width), height = Double(size.height)
        let all = RemoteGrid.pageCapacity(count, aspect: aspect, width: width, height: height,
                                          spacing: Double(Self.spacing), minimumWidth: Self.minimumCellWidth)
        guard all < count else { return (max(count, 1), 1) }
        let perPage = RemoteGrid.pageCapacity(count, aspect: aspect, width: width,
                                              height: height - Double(Self.pageBarHeight + Self.spacing),
                                              spacing: Double(Self.spacing), minimumWidth: Self.minimumCellWidth)
        return (perPage, (count + perPage - 1) / perPage)
    }

    /// Turning the page controls its first device that shows a picture.
    private func turn(to newPage: Int, size: Int) {
        page = newPage
        let onPage = connection.screens.dropFirst(newPage * size).prefix(size)
        if let first = onPage.first(where: \.isOpen) ?? onPage.first {
            connection.focus(first.deviceID)
        }
    }
}

private struct PageBar: View {
    let page: Int
    let count: Int
    let turn: (Int) -> Void

    var body: some View {
        HStack(spacing: 18) {
            Button { turn(page - 1) } label: {
                Image(systemName: "chevron.backward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(page == 0)
            .accessibilityLabel(L("Previous page"))
            Text("\(page + 1) / \(count)")
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityLabel(L("Page \(page + 1) of \(count)"))
            Button { turn(page + 1) } label: {
                Image(systemName: "chevron.forward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(page >= count - 1)
            .accessibilityLabel(L("Next page"))
        }
        .font(.body.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 6)
        .background(.white.opacity(0.09), in: Capsule())
    }
}

/// Places the shown devices in the grid that makes them largest, row by row with a short last
/// row centered, and the grid centered in the space. One layout for every count keeps each
/// device's video view, and its decoder, when devices come and go.
struct PaneGrid: Layout {
    /// How much taller than wide each cell is.
    let aspect: Double
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let grid = RemoteGrid.fitting(subviews.count, aspect: aspect, width: bounds.width, height: bounds.height,
                                      spacing: spacing)
        let cell = grid.cell(width: bounds.width, height: bounds.height, spacing: spacing, aspect: aspect)
        let width = CGFloat(cell.width), height = CGFloat(cell.height)
        let rows = (subviews.count + grid.columns - 1) / grid.columns
        let gridHeight = CGFloat(rows) * height + CGFloat(rows - 1) * spacing
        let top = bounds.minY + (bounds.height - gridHeight) / 2
        for (index, subview) in subviews.enumerated() {
            let row = index / grid.columns, column = index % grid.columns
            let inRow = min(grid.columns, subviews.count - row * grid.columns)
            let rowWidth = CGFloat(inRow) * width + CGFloat(inRow - 1) * spacing
            let left = bounds.minX + (bounds.width - rowWidth) / 2
            subview.place(at: CGPoint(x: left + CGFloat(column) * (width + spacing), y: top + CGFloat(row) * (height + spacing)),
                          proposal: ProposedViewSize(width: width, height: height))
        }
    }
}

/// One of several devices shown at once, outlined while it receives input. Like an inactive
/// window, the first touch on another device's picture only makes it the one input goes to.
struct DevicePane: View {
    @ObservedObject var connection: MacConnection
    let screen: MacConnection.Screen
    let focused: Bool
    @Binding var keyboard: Bool
    @Binding var videoSize: CGSize

    /// A picture to show: none yet, or an out-of-date one while the display is off, leaves the status.
    private var hasPicture: Bool { screen.isOpen && videoSize != .zero && !connection.isDisplayOff(screen.deviceID) }

    var body: some View {
        ZStack {
            Color.black
            VideoSurface(connection: connection, deviceID: screen.deviceID,
                         keyboard: focused ? $keyboard : .constant(false), videoSize: $videoSize,
                         capturesHardwareKeyboard: focused, receivesInput: focused)
                .opacity(hasPicture ? 1 : 0)
                .allowsHitTesting(hasPicture)
                // Text dragged from another app goes into this device's focused field.
                .dropDestination(for: String.self) { texts, _ in
                    guard hasPicture else { return false }
                    connection.focus(screen.deviceID)
                    connection.paste(texts.joined(separator: "\n"))
                    return true
                }
            if !hasPicture {
                // The picture focuses its device on touch; without one, a tap does.
                PaneStatus(connection: connection, screen: screen)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { connection.focus(screen.deviceID) }
            }
        }
        .overlay(alignment: .topLeading) {
            if hasPicture && connection.audioDeviceID == screen.deviceID {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.caption2)
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.black.opacity(0.55), in: Circle())
                    .padding(6)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if hasPicture && connection.isLocked(screen.deviceID) { LockedBadge(compact: true).padding(6) }
        }
        .overlay(alignment: .bottomLeading) {
            if hasPicture, let occupant = connection.occupant(of: screen.deviceID) {
                // Leaves the pane's picture to touches.
                AgentBadge(occupant: occupant)
                    .padding(6)
                    .allowsHitTesting(false)
                    .accessibilityLabel(occupant.title)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(focused ? MobileTheme.mint : .white.opacity(0.12), lineWidth: focused ? 2 : 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(screen.name)
        .accessibilityValue(focused ? L("Controlling") : "")
    }
}

/// A pane's state while it has no picture to show: opening, the device's display off with a way
/// to wake it, or closed with a way to open it again.
private struct PaneStatus: View {
    @ObservedObject var connection: MacConnection
    let screen: MacConnection.Screen
    var compact = false

    var body: some View {
        VStack(spacing: compact ? 4 : 8) {
            if let reason = screen.closedReason {
                Image(systemName: "rectangle.slash").font(compact ? .callout : .title3).foregroundStyle(MobileTheme.accent)
                if !compact {
                    Text(reason.isEmpty ? L("Closed") : reason)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    Button(L("Reopen")) { connection.reopen(screen.deviceID) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else if screen.isOpen && connection.isDisplayOff(screen.deviceID) {
                Image(systemName: connection.isLocked(screen.deviceID) ? "lock.fill" : "moon.fill")
                    .font(compact ? .callout : .title3).foregroundStyle(MobileTheme.accent)
                if !compact {
                    Text(L("Screen off")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if screen.capabilities?.wake == true {
                        Button(L("Wake Screen")) { connection.wake(screen.deviceID) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
            } else {
                ProgressView().controlSize(compact ? .small : .regular).tint(MobileTheme.accent)
                if !compact {
                    Text(screen.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .multilineTextAlignment(.center)
        .padding(compact ? 4 : 8)
    }
}

/// Says a device's lock screen is up, over its picture, as the Mac's preview does.
struct LockedBadge: View {
    /// Only the lock, for a pane among several.
    var compact = false

    var body: some View {
        Group {
            if compact {
                Image(systemName: "lock.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(6)
                    .background(.black.opacity(0.55), in: Circle())
            } else {
                Label(L("Device locked"), systemImage: "lock.fill")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.78), in: Capsule())
                    .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
            }
        }
        .foregroundStyle(.white)
        // Leaves the picture to touches.
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("Device locked"))
    }
}

// MARK: Primary stage

/// The focused device large, with the others in a strip of live previews, like a video call's
/// speaker view. Tapping a preview swaps it with the large device; only the large one takes
/// input. The strip goes beside or below the large device, wherever it takes less from it.
struct PrimaryStage: View {
    @ObservedObject var connection: MacConnection
    /// The large device's picture and status, as the screen draws a device alone.
    let main: AnyView
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private static let gap: CGFloat = 8

    var body: some View {
        GeometryReader { geometry in
            let arrangement = arrangement(in: geometry.size)
            PrimaryStageLayout(beside: arrangement.beside, thickness: arrangement.thickness, gap: Self.gap) {
                main
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                PreviewStrip(connection: connection, vertical: arrangement.beside, thickness: arrangement.thickness)
            }
        }
        .padding(4)
    }

    /// On an iPhone the strip goes below an upright screen and beside a turned one. On iPad it
    /// goes beside the large device when that leaves it clearly larger than the strip below
    /// would, as for a phone's tall picture.
    private func arrangement(in size: CGSize) -> (beside: Bool, thickness: CGFloat) {
        let regular = horizontalSizeClass == .regular
        let side = min(max(size.width * (regular ? 0.18 : 0.15), regular ? 144 : 88), regular ? 208 : 124)
        let below = min(max(size.height * 0.22, 100), 156)
        guard regular else { return size.width > size.height ? (true, side) : (false, below) }
        let picture = connection.screen.flatMap { connection.videoSizes[$0.deviceID] }
        let aspect = picture.flatMap { $0.width > 0 && $0.height > 0 ? Double($0.height / $0.width) : nil } ?? 2.16
        func width(_ width: CGFloat, _ height: CGFloat) -> Double { min(Double(width), Double(height) / aspect) }
        let besideWidth = width(size.width - side - Self.gap, size.height)
        let belowWidth = width(size.width, size.height - below - Self.gap)
        return besideWidth > belowWidth * 1.1 ? (true, side) : (false, below)
    }
}

/// The large device in the remaining space, and the strip of previews along the trailing edge
/// or the bottom. One layout either way keeps the large device's video view when the screen turns.
private struct PrimaryStageLayout: Layout {
    let beside: Bool
    let thickness: CGFloat
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let strip = beside ? min(thickness, bounds.width / 2) : min(thickness, bounds.height / 2)
        let main = beside
            ? CGRect(x: bounds.minX, y: bounds.minY, width: max(0, bounds.width - strip - gap), height: bounds.height)
            : CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, bounds.height - strip - gap))
        let rest = beside
            ? CGRect(x: bounds.maxX - strip, y: bounds.minY, width: strip, height: bounds.height)
            : CGRect(x: bounds.minX, y: bounds.maxY - strip, width: bounds.width, height: strip)
        subviews[0].place(at: main.origin, proposal: ProposedViewSize(main.size))
        subviews[1].place(at: rest.origin, proposal: ProposedViewSize(rest.size))
    }
}

/// The devices beside the large one, scrolling along the strip, centered while they fit.
private struct PreviewStrip: View {
    @ObservedObject var connection: MacConnection
    let vertical: Bool
    let thickness: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private static let spacing: CGFloat = 8

    var body: some View {
        let previews = connection.stagePreviews
        GeometryReader { geometry in
            if vertical {
                ScrollView(.vertical) {
                    LazyVStack(spacing: Self.spacing) { items(previews) }
                        .frame(minHeight: geometry.size.height)
                }
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: Self.spacing) { items(previews) }
                        .frame(minWidth: geometry.size.width)
                }
            }
        }
        .scrollIndicators(.automatic)
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Other devices"))
    }

    private func items(_ previews: [MacConnection.Screen]) -> some View {
        ForEach(previews) { screen in
            StagePreview(connection: connection, screen: screen)
                .frame(width: size(of: screen).width, height: size(of: screen).height)
        }
    }

    /// A preview keeps its picture's shape inside the strip, never too long to see the next one.
    private func size(of screen: MacConnection.Screen) -> CGSize {
        let video = connection.videoSizes[screen.deviceID].flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            ?? CGSize(width: 9, height: 19.5)
        let ratio = video.height / video.width
        if vertical {
            let longest: CGFloat = horizontalSizeClass == .regular ? 224 : 144
            let width = thickness
            return CGSize(width: width, height: min(max(width * ratio, 68), longest))
        }
        let height = thickness
        return CGSize(width: min(max(height / ratio, 56), height * 1.8), height: height)
    }
}

/// A device beside the large one: its live picture to watch. A tap makes it the large device;
/// it never sends the tap to the device.
private struct StagePreview: View {
    @ObservedObject var connection: MacConnection
    let screen: MacConnection.Screen
    @State private var videoSize = CGSize.zero

    /// A picture to show: none yet, or an out-of-date one while the display is off, leaves the status.
    private var hasPicture: Bool { screen.isOpen && videoSize != .zero && !connection.isDisplayOff(screen.deviceID) }

    var body: some View {
        ZStack {
            Color.black
            VideoSurface(connection: connection, deviceID: screen.deviceID, keyboard: .constant(false),
                         videoSize: $videoSize, capturesHardwareKeyboard: false)
                .opacity(hasPicture ? 1 : 0)
                .allowsHitTesting(false)
            if !hasPicture { PaneStatus(connection: connection, screen: screen, compact: true) }
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 3) {
                if connection.isLocked(screen.deviceID) { Image(systemName: "lock.fill") }
                if connection.audioDeviceID == screen.deviceID { Image(systemName: "speaker.wave.2.fill") }
                if connection.occupant(of: screen.deviceID) != nil { Image(systemName: "sparkles") }
                Text(screen.name).lineLimit(1)
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.top, 12)
            .padding(.bottom, 5)
            .frame(maxWidth: .infinity)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture { connection.focus(screen.deviceID) }
        .contextMenu {
            Button(L("Make Main Screen"), systemImage: RemoteLayoutChoice.primary.symbol) { connection.focus(screen.deviceID) }
            Button(L("Single"), systemImage: RemoteLayoutChoice.focused.symbol) { connection.expand(screen.deviceID) }
            if screen.closedReason != nil {
                Button(L("Reopen"), systemImage: "arrow.clockwise") { connection.reopen(screen.deviceID) }
            }
            Section {
                Button(L("Close “\(screen.name)”"), systemImage: "xmark") { connection.stopShowing(screen.deviceID) }
            }
        }
        .hoverEffect(.highlight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("\(screen.name), preview"))
        .accessibilityValue(screen.closedReason != nil ? L("Screen closed") : "")
        .accessibilityHint(L("Double-tap to make it the main screen"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { connection.focus(screen.deviceID) }
        .accessibilityAction(named: L("Single")) { connection.expand(screen.deviceID) }
        .accessibilityAction(named: L("Close this screen")) { connection.stopShowing(screen.deviceID) }
    }
}
