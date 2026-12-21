import SwiftUI

/// Where the floating ball rests.
enum FloatingBallPlacement {
    static let leadingKey = "floatingBallLeading"
    /// How far down the available height the ball rests, from 0 to 1.
    static let heightKey = "floatingBallHeight"
    static let defaultHeight = 0.62
}

/// A round button over the device picture that the user can drag anywhere, so it never stays
/// on what they need to touch. Like AssistiveTouch it rests against the nearer side and fades
/// while idle. The rest of its area passes touches through.
///
/// It opens into `menu` as one piece of glass: the ball's glass stretches into a panel in the
/// middle and shrinks back, revealing the menu inside it, as Liquid Glass controls open
/// theirs. The menu stays laid out while closed so the glass knows how far to stretch.
struct FloatingBall<Label: View, Menu: View>: View {
    let title: String
    var hint: String?
    var isOpen = false
    let action: () -> Void
    @ViewBuilder var label: Label
    @ViewBuilder var menu: Menu

    @AppStorage(FloatingBallPlacement.leadingKey) private var leading = false
    @AppStorage(FloatingBallPlacement.heightKey) private var height = FloatingBallPlacement.defaultHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var translation = CGSize.zero
    @State private var dragging = false
    @State private var idle = false
    @State private var lastUsed = Date()
    @State private var menuSize = CGSize.zero

    private static var diameter: CGFloat { 54 }
    private static var margin: CGFloat { 6 }
    /// Room left around the open menu.
    private static var menuMargin: CGFloat { 12 }
    /// The ball's radius, so the same shape is a circle closed and a rounded panel open.
    private static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: diameter / 2, style: .continuous) }

    var body: some View {
        GeometryReader { geometry in
            let rest = Self.restingCenter(leading: leading, height: height, in: geometry.size)
            let ball = Self.clamped(CGPoint(x: rest.x + translation.width, y: rest.y + translation.height),
                                    in: geometry.size)
            let panel = CGRect(x: (geometry.size.width - menuSize.width) / 2,
                               y: (geometry.size.height - menuSize.height) / 2,
                               width: menuSize.width, height: menuSize.height)
            let glass = isOpen && menuSize != .zero ? panel : Self.ballFrame(at: ball)
            ZStack {
                glassLayer(in: glass)
                menuLayer(in: geometry.size, panel: panel, glass: glass)
                ballLabel(rest: rest, at: ball, in: geometry.size)
            }
        }
        .task(id: lastUsed) {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.4)) { idle = true }
        }
        .onChange(of: isOpen) { _, open in
            if !open { wake() }
        }
    }

    /// The glass, at the ball or stretched over the open menu, where it keeps taps off the picture.
    private func glassLayer(in frame: CGRect) -> some View {
        Color.clear
            .frame(width: frame.width, height: frame.height)
            .ballGlass(open: isOpen, in: Self.shape)
            .contentShape(Self.shape)
            .allowsHitTesting(isOpen)
            .scaleEffect(dragging ? 1.08 : 1)
            .opacity(idle && !dragging && !isOpen ? 0.45 : 1)
            .position(x: frame.midX, y: frame.midY)
            .accessibilityHidden(true)
    }

    /// The menu, shown only as far as the glass reaches.
    private func menuLayer(in size: CGSize, panel: CGRect, glass: CGRect) -> some View {
        menu
            .onGeometryChange(for: CGSize.self) { $0.size } action: { menuSize = $0 }
            .mask {
                Self.shape
                    .frame(width: glass.width, height: glass.height)
                    .position(x: glass.midX - panel.minX, y: glass.midY - panel.minY)
            }
            .opacity(isOpen ? 1 : 0)
            .allowsHitTesting(isOpen)
            .accessibilityHidden(!isOpen)
            .frame(maxWidth: max(0, size.width - 2 * Self.menuMargin),
                   maxHeight: max(0, size.height - 2 * Self.menuMargin))
            .position(x: size.width / 2, y: size.height / 2)
    }

    private func ballLabel(rest: CGPoint, at center: CGPoint, in size: CGSize) -> some View {
        label
            .frame(width: Self.diameter, height: Self.diameter)
            .contentShape(Circle())
            .scaleEffect(dragging ? 1.08 : 1)
            .opacity(isOpen ? 0 : idle && !dragging ? 0.45 : 1)
            // Measure in screen space: the ball moves under the finger.
            .highPriorityGesture(drag(from: rest, in: size))
            .onTapGesture(perform: activate)
            .allowsHitTesting(!isOpen)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityHint(hint ?? "")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activate() }
            .accessibilityHidden(isOpen)
            .position(center)
    }

    private static func ballFrame(at center: CGPoint) -> CGRect {
        CGRect(x: center.x - diameter / 2, y: center.y - diameter / 2, width: diameter, height: diameter)
    }

    private func activate() {
        wake()
        action()
    }

    private func wake() {
        idle = false
        lastUsed = .now
    }

    private func drag(from rest: CGPoint, in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                if !dragging {
                    idle = false
                    withAnimation(.easeOut(duration: 0.12)) { dragging = true }
                }
                translation = value.translation
            }
            .onEnded { value in
                let end = Self.clamped(CGPoint(x: rest.x + value.translation.width, y: rest.y + value.translation.height),
                                       in: size)
                // A flick toward a side sends the ball there.
                let landing = rest.x + value.predictedEndTranslation.width
                withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.8)) {
                    leading = landing < size.width / 2
                    height = Double(end.y / max(size.height, 1))
                    translation = .zero
                    dragging = false
                }
                wake()
            }
    }

    private static func clamped(_ point: CGPoint, in size: CGSize) -> CGPoint {
        let inset = diameter / 2 + margin
        return CGPoint(x: min(max(point.x, inset), max(inset, size.width - inset)),
                       y: min(max(point.y, inset), max(inset, size.height - inset)))
    }

    private static func restingCenter(leading: Bool, height: Double, in size: CGSize) -> CGPoint {
        let inset = diameter / 2 + margin
        return clamped(CGPoint(x: leading ? inset : size.width - inset, y: height * size.height), in: size)
    }
}
