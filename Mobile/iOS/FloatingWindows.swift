import PhoneUseRemote
import SwiftUI

/// Where the stack of small windows rests: against one side, part way down, or tucked past that side.
struct FloatingDeckPlacement: Equatable {
    var trailing = true
    /// How far down the free height the stack rests, from 0 to 1.
    var height = 0.0
    /// Pushed past its side, leaving a tab, like a stashed Picture in Picture window.
    var stashed = false
}

/// The stack of small windows: which device is on top and where the stack rests. Kept apart
/// from the connection, so moving the stack redraws only the stack; the device list and the
/// device screen share it.
@MainActor
final class FloatingDeckState: ObservableObject {
    /// Every shown device, the top of the stack first.
    @Published private(set) var order: [String] = []
    @Published var placement = FloatingDeckPlacement()

    func rank(of deviceID: String) -> Int {
        order.firstIndex(of: deviceID) ?? order.count
    }

    /// Follows the shown devices: closed ones leave, new ones go on top in the order given.
    func sync(_ deviceIDs: [String]) {
        let synced = deviceIDs.filter { !order.contains($0) } + order.filter(deviceIDs.contains)
        if synced != order { order = synced }
    }

    func bringToFront(_ deviceID: String) {
        guard order.first != deviceID, let index = order.firstIndex(of: deviceID) else { return }
        order.remove(at: index)
        order.insert(deviceID, at: 0)
    }

    func reset() {
        order = []
        placement = FloatingDeckPlacement()
    }
}

/// The shown devices that float in small windows, over the device list or over the device in
/// front, stacked like windows on a desk: the one on top plays in full, up to two more show
/// their edges behind it, and a count tells how many there are. Tap the top window to bring it
/// up, its count to see and switch between all of them, drag the stack to either side, or push
/// it a good way off the screen and let go to tuck it away; tap or pull out the tab it leaves
/// to bring it back. Touches between and around the windows pass through.
struct FloatingWindowsLayer: View {
    @ObservedObject var connection: MacConnection
    @ObservedObject private var deck: FloatingDeckState
    /// Tucks the stack to its side for a while, such as while choosing devices in the list.
    let collapsed: Bool
    /// What to keep clear of when the layer spans the whole screen, past its safe area.
    let insets: EdgeInsets
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var translation: CGSize?
    /// How far the tab of the tucked stack is being pulled.
    @State private var tabPull: CGSize?
    @State private var showingSwitcher = false

    init(connection: MacConnection, collapsed: Bool = false, insets: EdgeInsets = EdgeInsets()) {
        self.connection = connection
        deck = connection.deck
        self.collapsed = collapsed
        self.insets = insets
    }

    private static let margin: CGFloat = 10
    private static let tab = CGSize(width: 28, height: 68)
    /// Windows behind the top one that show their edges.
    private static let visibleLayers = 3
    /// How much of the top window has to hang past a side of the screen when let go for the
    /// stack to tuck away. Flinging toward a side only moves the stack there.
    private static let stashShare: CGFloat = 0.35
    /// How far the tab has to come out of its side to bring the stack back.
    private static let unstashPull: CGFloat = 24

    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.84)
    }

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(x: insets.leading + Self.margin, y: insets.top + Self.margin,
                                width: max(0, geometry.size.width - insets.leading - insets.trailing - 2 * Self.margin),
                                height: max(0, geometry.size.height - insets.top - insets.bottom - 2 * Self.margin))
            let members = connection.windowed
            let stack = stackGeometry(members, in: bounds)
            let tucked = deck.placement.stashed || collapsed
            let tabRect = tabRect(for: stack, in: bounds)
            // Pushed far enough past a side to tuck away when let go there.
            let pushed = translation.flatMap { overhang(of: stack.front, by: $0.width, in: bounds) }
                .flatMap { $0.share >= Self.stashShare ? $0.trailing : nil }
            ZStack(alignment: .topLeading) {
                if tucked {
                    if !members.isEmpty {
                        tab(count: members.count, at: tabRect, stack: stack, in: bounds)
                    }
                } else {
                    ForEach(Array(members.prefix(Self.visibleLayers).enumerated()), id: \.element.id) { depth, screen in
                        card(screen, depth: depth, count: members.count, stack: stack, in: bounds,
                             exit: pushed ?? deck.placement.trailing, tucking: pushed != nil,
                             width: geometry.size.width)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
            .sensoryFeedback(.impact(flexibility: .soft), trigger: pushed != nil) { _, armed in armed }
            .popover(isPresented: $showingSwitcher,
                     attachmentAnchor: .rect(.rect(tucked ? tabRect : stack.badge)),
                     arrowEdge: deck.placement.trailing ? .trailing : .leading) {
                DeckSwitcher(connection: connection)
            }
        }
        // Inside the safe area: clear of the status bar, the navigation bar and the Home indicator.
        .animation(settle, value: deck.placement)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .easeInOut(duration: 0.22),
                   value: connection.windowed.map(\.deviceID))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: collapsed)
    }

    /// What shows of the tucked stack: tap it or pull it out of its side to bring the stack
    /// back, slide it along the side to move it, or hold it to see every window.
    private func tab(count: Int, at rect: CGRect, stack: StackGeometry, in bounds: CGRect) -> some View {
        let trailing = deck.placement.trailing
        let pull = tabPull ?? .zero
        // Follows the finger into the screen and along the side, never past the edge.
        let outward = trailing ? min(0, pull.width) : max(0, pull.width)
        let drag = DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { tabPull = $0.translation }
            .onEnded { value in
                let pulled = trailing ? -value.translation.width : value.translation.width
                let flung = trailing ? -value.predictedEndTranslation.width : value.predictedEndTranslation.width
                let free = bounds.height - stack.box.height
                let top = min(max(stack.box.minY + value.translation.height, bounds.minY), bounds.minY + max(0, free))
                withAnimation(settle) {
                    deck.placement = FloatingDeckPlacement(
                        trailing: trailing, height: free > 0 ? Double((top - bounds.minY) / free) : 0,
                        stashed: pulled < Self.unstashPull && flung < 4 * Self.unstashPull)
                    tabPull = nil
                }
            }
        return StashedDeckTab(trailing: trailing, count: count)
            .offset(x: rect.minX + outward, y: rect.minY + pull.height)
            .onTapGesture {
                if collapsed { showingSwitcher = true } else { deck.placement.stashed = false }
            }
            .onLongPressGesture { showingSwitcher = true }
            // Choosing devices in the list keeps the stack tucked; the tab only lists the windows then.
            .gesture(drag, including: collapsed ? .none : .all)
            .transition(.move(edge: trailing ? .trailing : .leading))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("Floating window tucked away"))
            .accessibilityValue(L("\(count) devices"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { deck.placement.stashed = false }
            .accessibilityAction(named: L("Show All Floating Windows")) { showingSwitcher = true }
    }

    /// One window of the stack where it rests or follows the finger, sliding past `exit`, the
    /// side of the screen it tucks behind, when it leaves or comes back. Fades while `tucking`,
    /// pushed far enough past that side to tuck away when let go.
    private func card(_ screen: MacConnection.Screen, depth: Int, count: Int, stack: StackGeometry,
                      in bounds: CGRect, exit trailing: Bool, tucking: Bool, width: CGFloat) -> some View {
        let frame = depth == 0 ? stack.front : stack.backs[depth - 1]
        let moved = translation ?? .zero
        // Clear of the screen, shadow and all.
        let away = trailing ? width - (frame.minX + moved.width) + 24 : -(frame.maxX + moved.width) - 24
        return accessible(interactive(screen, depth: depth, count: count, stack: stack, in: bounds),
                          screen: screen, depth: depth, count: count)
            .opacity(tucking ? 0.6 : 1)
            .offset(x: frame.minX + moved.width, y: frame.minY + moved.height)
            .zIndex(Double(-depth))
            .transition(.offset(x: away))
    }

    private func interactive(_ screen: MacConnection.Screen, depth: Int, count: Int, stack: StackGeometry,
                             in bounds: CGRect) -> some View {
        let frame = depth == 0 ? stack.front : stack.backs[depth - 1]
        // Measured on the screen, not on the card: the card moves under the finger, and a
        // translation read in its own space would chase that move and shake.
        let drag = DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { translation = $0.translation }
            .onEnded { value in
                withAnimation(settle) {
                    deck.placement = rest(stack, in: bounds, translation: value.translation,
                                          predicted: value.predictedEndTranslation)
                    translation = nil
                }
            }
        return DeckCard(connection: connection, screen: screen, depth: depth, count: count) {
            showingSwitcher = true
        }
        .frame(width: frame.width, height: frame.height)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: DeckCard.cornerRadius, style: .continuous))
        .contextMenu { actions(for: screen, count: count) }
        .onTapGesture { connection.expand(screen.deviceID) }
        .gesture(drag)
        // Only the top window takes touches; the edges behind it are for show.
        .allowsHitTesting(depth == 0)
    }

    /// The top window reads as one button with its actions; the edges behind it are hidden.
    private func accessible(_ card: some View, screen: MacConnection.Screen, depth: Int, count: Int) -> some View {
        let id = screen.deviceID
        let label = L("\(screen.name), floating window")
        let value = accessibilityValue(screen, count: count)
        let side = deck.placement.trailing ? L("Move to left side") : L("Move to right side")
        return card
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityHint(L("Double-tap to enlarge the device screen"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { connection.expand(id) }
            .accessibilityAction(named: L("Show All Floating Windows")) { showingSwitcher = true }
            .accessibilityAction(named: side) { deck.placement.trailing.toggle() }
            .accessibilityAction(named: L("Tuck to Edge")) { deck.placement.stashed = true }
            .accessibilityAction(named: L("Close this screen")) { connection.stopShowing(id) }
            .accessibilityHidden(depth > 0)
    }

    private func accessibilityValue(_ screen: MacConnection.Screen, count: Int) -> String {
        var parts = count > 1 ? [L("\(count) in all")] : []
        if connection.audioDeviceID == screen.deviceID { parts.append(L("Playing sound")) }
        if screen.closedReason != nil { parts.append(L("Screen closed")) }
        return parts.joined(separator: L(", "))
    }

    @ViewBuilder
    private func actions(for screen: MacConnection.Screen, count: Int) -> some View {
        let id = screen.deviceID
        Button(L("Enlarge"), systemImage: "arrow.up.left.and.arrow.down.right") { connection.expand(id) }
        if connection.showsSeveral {
            Button(L("Make Main Screen"), systemImage: RemoteLayoutChoice.primary.symbol) {
                connection.setLayout(.primary, primaryID: id)
            }
            Button(L("Show at Equal Size"), systemImage: RemoteLayoutChoice.grid.symbol) {
                connection.setLayout(.grid, primaryID: id)
            }
        }
        if count > 1 {
            Button(L("Show All Floating Windows"), systemImage: "rectangle.stack") { showingSwitcher = true }
        }
        Button(L("Tuck to Edge"), systemImage: deck.placement.trailing ? "arrow.right.to.line" : "arrow.left.to.line") {
            deck.placement.stashed = true
        }
        if screen.closedReason != nil {
            Button(L("Reopen"), systemImage: "arrow.clockwise") { connection.reopen(id) }
        }
        Section {
            Button(L("Close “\(screen.name)”"), systemImage: "xmark") { connection.stopShowing(id) }
        }
    }

    // MARK: Geometry

    struct StackGeometry {
        var front: CGRect
        /// The windows behind, nearest first.
        var backs: [CGRect]
        /// Everything the stack covers.
        var box: CGRect
        /// Where the count sits, for the switcher to point at.
        var badge: CGRect
    }

    /// The top window against its side, and the ones behind it stepping out toward the middle of
    /// the screen and down, or up when the stack rests in the lower half.
    private func stackGeometry(_ members: [MacConnection.Screen], in bounds: CGRect) -> StackGeometry {
        let regular = horizontalSizeClass == .regular
        let layers = min(members.count, Self.visibleLayers)
        let step = regular ? CGSize(width: 16, height: 12) : CGSize(width: 12, height: 10)
        let size = cardSize(of: members.first?.deviceID, in: bounds, behind: CGSize(
            width: step.width * CGFloat(max(0, layers - 1)), height: step.height * CGFloat(max(0, layers - 1))))
        let placement = deck.placement
        let boxSize = CGSize(width: size.width + step.width * CGFloat(max(0, layers - 1)),
                             height: size.height + step.height * CGFloat(max(0, layers - 1)))
        let top = bounds.minY + CGFloat(min(max(placement.height, 0), 1)) * max(0, bounds.height - boxSize.height)
        let upward = placement.height > 0.5
        let front = CGRect(x: placement.trailing ? bounds.maxX - size.width : bounds.minX,
                           y: upward ? top + boxSize.height - size.height : top,
                           width: size.width, height: size.height)
        let backs = (1..<max(layers, 1)).map { depth -> CGRect in
            let scale = 1 - 0.04 * CGFloat(depth)
            let width = size.width * scale, height = size.height * scale
            let outward = CGFloat(depth)
            let x = placement.trailing ? front.minX - outward * step.width : front.maxX + outward * step.width - width
            let y = upward ? front.minY - outward * step.height : front.maxY + outward * step.height - height
            return CGRect(x: x, y: y, width: width, height: height)
        }
        let box = backs.reduce(front) { $0.union($1) }
        let badge = CGRect(x: front.maxX - 44, y: front.minY, width: 44, height: 44)
        return StackGeometry(front: front, backs: backs, box: box, badge: badge)
    }

    /// The top window's size: a phone's tall and thin, a tablet's or a turned phone's wide, a
    /// part of the room either way, leaving space for the edges behind it.
    private func cardSize(of deviceID: String?, in bounds: CGRect, behind: CGSize) -> CGSize {
        let video = deviceID.flatMap { connection.videoSizes[$0] }.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
            ?? CGSize(width: 9, height: 19.5)
        let longest: CGFloat = horizontalSizeClass == .regular ? 248 : 178
        let ratio = video.height / video.width
        var size: CGSize
        if ratio >= 1 {
            size = CGSize(width: 0, height: min(longest, bounds.height * 0.42 - behind.height))
            size.width = size.height / ratio
            let widest = bounds.width * 0.4 - behind.width
            if size.width > widest { size = CGSize(width: widest, height: widest * ratio) }
        } else {
            size = CGSize(width: min(longest, bounds.width * 0.55 - behind.width), height: 0)
            size.height = size.width * ratio
            let tallest = bounds.height * 0.42 - behind.height
            if size.height > tallest { size = CGSize(width: tallest / ratio, height: tallest) }
        }
        return CGSize(width: max(44, size.width), height: max(44, size.height))
    }

    private func tabRect(for stack: StackGeometry, in bounds: CGRect) -> CGRect {
        let trailing = deck.placement.trailing
        let x = trailing ? bounds.maxX + Self.margin - 44 : bounds.minX - Self.margin
        let y = min(max(stack.front.midY - Self.tab.height / 2, bounds.minY), bounds.maxY - Self.tab.height)
        return CGRect(x: x, y: y, width: 44, height: Self.tab.height)
    }

    /// Where the dropped stack settles: against the side it was flung or dropped toward, keeping
    /// the height it was dropped at. It tucks away only when let go with the top window pushed
    /// well past a side of the screen, never for a fling alone.
    private func rest(_ stack: StackGeometry, in bounds: CGRect, translation: CGSize,
                      predicted: CGSize) -> FloatingDeckPlacement {
        let free = bounds.height - stack.box.height
        let top = min(max(stack.box.minY + translation.height, bounds.minY), bounds.minY + max(0, free))
        let height = free > 0 ? Double((top - bounds.minY) / free) : 0
        if let pushed = overhang(of: stack.front, by: translation.width, in: bounds), pushed.share >= Self.stashShare {
            return FloatingDeckPlacement(trailing: pushed.trailing, height: height, stashed: true)
        }
        return FloatingDeckPlacement(trailing: stack.box.midX + predicted.width > bounds.midX, height: height)
    }

    /// The side of the screen the top window, moved across by `dx`, hangs past, and how much of
    /// its width does.
    private func overhang(of front: CGRect, by dx: CGFloat, in bounds: CGRect) -> (trailing: Bool, share: CGFloat)? {
        let leading = bounds.minX - Self.margin - (front.minX + dx)
        let trailing = front.maxX + dx - (bounds.maxX + Self.margin)
        guard front.width > 0, max(leading, trailing) > 0 else { return nil }
        return trailing > leading ? (true, trailing / front.width) : (false, leading / front.width)
    }
}

/// One device in the stack: its live picture, and on top of the stack also its name, a button
/// that stops showing it, and how many windows the stack has.
private struct DeckCard: View {
    @ObservedObject var connection: MacConnection
    let screen: MacConnection.Screen
    /// 0 for the window on top.
    let depth: Int
    let count: Int
    let showSwitcher: () -> Void
    @State private var videoSize = CGSize.zero

    static let cornerRadius: CGFloat = 14

    /// A picture to show: none yet, or an out-of-date one while the display is off, leaves the status.
    private var hasPicture: Bool { screen.isOpen && videoSize != .zero && !connection.isDisplayOff(screen.deviceID) }
    private var onTop: Bool { depth == 0 }

    var body: some View {
        ZStack {
            Color.black
            // Input goes to devices brought up; a window only shows its device.
            VideoSurface(connection: connection, deviceID: screen.deviceID, keyboard: .constant(false),
                         videoSize: $videoSize, capturesHardwareKeyboard: false)
                .opacity(hasPicture ? 1 : 0)
                .allowsHitTesting(false)
            if !hasPicture && onTop { status }
            if !onTop {
                Color.black.opacity(depth == 1 ? 0.18 : 0.32)
            }
        }
        .overlay(alignment: .bottom) {
            if onTop { nameLabel }
        }
        .overlay(alignment: .top) {
            if onTop {
                HStack(spacing: 0) {
                    closeButton
                    Spacer(minLength: 0)
                    if count > 1 { countButton }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(onTop ? 0.24 : 0.16), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.32), radius: 12, y: 5)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var status: some View {
        Group {
            if screen.closedReason != nil {
                Image(systemName: "rectangle.slash")
            } else if case .failed = connection.state {
                Image(systemName: "wifi.slash")
            } else if screen.isOpen && connection.isDisplayOff(screen.deviceID) {
                Image(systemName: connection.isLocked(screen.deviceID) ? "lock.fill" : "moon.fill")
            } else {
                ProgressView().controlSize(.small).tint(.white)
            }
        }
        .font(.callout)
        .foregroundStyle(.white.opacity(0.7))
    }

    private var nameLabel: some View {
        HStack(spacing: 3) {
            if connection.isLocked(screen.deviceID) { Image(systemName: "lock.fill") }
            if connection.audioDeviceID == screen.deviceID { Image(systemName: "speaker.wave.2.fill") }
            if connection.occupant(of: screen.deviceID) != nil { Image(systemName: "sparkles") }
            Text(screen.name).lineLimit(1)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
    }

    private var closeButton: some View {
        Button {
            connection.stopShowing(screen.deviceID)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.black.opacity(0.55), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var countButton: some View {
        Button(action: showSwitcher) {
            HStack(spacing: 3) {
                Image(systemName: "rectangle.stack")
                Text("\(count)").monospacedDigit()
            }
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(.black.opacity(0.55), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// What shows of the tucked stack, pointing back into the screen, with how many windows it holds.
private struct StashedDeckTab: View {
    let trailing: Bool
    let count: Int

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: trailing ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 18, weight: .semibold))
            if count > 1 {
                Text("\(count)").font(.caption2.weight(.bold)).monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .frame(width: 28, height: 68)
        .background(.ultraThinMaterial,
                    in: UnevenRoundedRectangle(topLeadingRadius: trailing ? 12 : 0, bottomLeadingRadius: trailing ? 12 : 0,
                                               bottomTrailingRadius: trailing ? 0 : 12, topTrailingRadius: trailing ? 0 : 12,
                                               style: .continuous))
        .environment(\.colorScheme, .dark)
        .frame(width: 44, height: 68, alignment: trailing ? .trailing : .leading)
        .contentShape(Rectangle())
    }
}

/// Every window in the stack by name: bring one to the top, bring it up, put it on the stage or
/// close it, without dragging anything.
private struct DeckSwitcher: View {
    @ObservedObject var connection: MacConnection
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        let members = connection.windowed
        let shown = query.isEmpty ? members : members.filter { $0.name.localizedCaseInsensitiveContains(query) }
        NavigationStack {
            Group {
                if members.count >= 10 {
                    list(shown, top: members.first?.deviceID)
                        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: L("Search Devices"))
                } else {
                    list(shown, top: members.first?.deviceID)
                }
            }
            .navigationTitle(L("Floating Windows · \(members.count)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Done")) { dismiss() }
                }
            }
        }
        .frame(minWidth: 320, idealWidth: 380, minHeight: 320, idealHeight: 460)
        .presentationDetents([.medium, .large])
        .onChange(of: members.count) { _, count in
            if count <= 1 { dismiss() }
        }
    }

    private func list(_ screens: [MacConnection.Screen], top: String?) -> some View {
        List(screens) { screen in
            DeckSwitcherRow(connection: connection, screen: screen, onTop: screen.deviceID == top) {
                dismiss()
            }
        }
        .listStyle(.plain)
    }
}

private struct DeckSwitcherRow: View {
    @ObservedObject var connection: MacConnection
    let screen: MacConnection.Screen
    let onTop: Bool
    let done: () -> Void

    var body: some View {
        let id = screen.deviceID
        HStack(spacing: 10) {
            Button {
                connection.bringToFront(id)
                done()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(MobileTheme.accent)
                        .opacity(onTop ? 1 : 0)
                        .accessibilityHidden(true)
                    if let device = connection.devices.first(where: { $0.id == id }) {
                        DeviceIcon(device: device, size: 34)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(screen.name).font(.headline).lineLimit(2)
                        if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(onTop ? L("On top") : "")
            .accessibilityHint(L("Brings it to the top of the floating window"))
            Button(L("Enlarge")) {
                done()
                connection.expand(id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Menu {
                if connection.showsSeveral {
                    Button(L("Make Main Screen"), systemImage: RemoteLayoutChoice.primary.symbol) {
                        done()
                        connection.setLayout(.primary, primaryID: id)
                    }
                    Button(L("Show at Equal Size"), systemImage: RemoteLayoutChoice.grid.symbol) {
                        done()
                        connection.setLayout(.grid, primaryID: id)
                    }
                }
                if screen.closedReason != nil {
                    Button(L("Reopen"), systemImage: "arrow.clockwise") { connection.reopen(id) }
                }
                Section {
                    Button(L("Close “\(screen.name)”"), systemImage: "xmark") { connection.stopShowing(id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L("More actions for \(screen.name)"))
            .systemMenuColors()
        }
    }

    private var detail: String? {
        if screen.closedReason != nil { return L("Screen closed") }
        if screen.isOpening { return L("Opening") }
        if connection.audioDeviceID == screen.deviceID { return L("Playing sound") }
        return connection.occupant(of: screen.deviceID).map { $0.title }
    }
}
