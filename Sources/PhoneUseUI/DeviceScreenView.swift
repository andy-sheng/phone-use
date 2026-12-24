import PhoneUseKit
import SwiftUI

/// Standby and live content occupy the same fitted device frame.
struct DeviceScreenView<Standby: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var screen: ScreenModel
    let stream: (any ScreenStream)?
    var allowsInput = true
    /// False for a device on a multi-device stage that is not in control: its first click only
    /// moves control to it, so no touch or key reaches it.
    var isFocused = true
    var frameStyle = DeviceFrameStyle.iPhone
    /// The hardware buttons the device has. Clicking one on the frame presses it.
    var buttons: [HardwareButton] = []
    /// Screen points per view point, or nil to fit the window.
    var zoom: CGFloat?
    /// Reports the scale that fits the current window, so zooming can start from it.
    var onFitScale: (CGFloat) -> Void = { _ in }

    /// Space kept around the device frame. The control bar below the stage adds its own spacing.
    var isCompact = false
    /// The compact window, whose device frame scales when its border is dragged.
    var compactWindow: CompactWindowController?
    /// Space around the frame in place of the window's, such as none in a stage tile.
    var frameInsets: EdgeInsets?
    @ViewBuilder var standby: Standby
    private var insets: EdgeInsets {
        frameInsets ?? (isCompact ? CompactLayout.screenInsets : EdgeInsets(top: 32, leading: 32, bottom: 12, trailing: 32))
    }

    var body: some View {
        GeometryReader { area in
            let natural = naturalSize
            let fitScale = scaleToFit(natural, in: area.size)
            let scale = isCompact || screen.previewPointWidth == nil ? fitScale : zoom ?? fitScale
            let size = CGSize(width: natural.width * scale, height: natural.height * scale)
            let fold = reduceMotion || stream == nil ? nil : screen.foldTransition
            // One scroll view for both fitting and zooming, so changing the zoom animates the
            // frame's size instead of swapping views. Like the window's toolbar, it runs under
            // the title bar and the floating controls.
            ScrollView([.horizontal, .vertical]) {
                preview
                    .modifier(PreviewRotation(turns: screen.rotationTurns, size: size))
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        if let compactWindow {
                            CompactFrameResizer(controller: compactWindow,
                                                frameAspectRatio: size.width / size.height)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: screen.rotationTurns)
                    .opacity(fold == nil ? 1 : 0)
                    .overlay {
                        if let fold {
                            folding(fold, in: area.size, from: size)
                        }
                    }
                    .padding(insets)
                    .frame(minWidth: area.size.width, minHeight: area.size.height)
            }
            .scrollIndicators(.never)
            .scrollDisabled(stream != nil && (isCompact || zoom == nil))
            .defaultScrollAnchor(.center, for: .initialOffset)
            .defaultScrollAnchor(.center, for: .sizeChanges)
            .defaultScrollAnchor(.center, for: .alignment)
            .hiddenScrollEdgeEffect()
            .animation(.smooth(duration: 0.35), value: zoom)
            .onChange(of: fitScale, initial: true) { _, scale in onFitScale(screen.previewPointWidth == nil ? 1 : scale) }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 12) {
                if stream != nil && !allowsInput {
                    Label(L("Automation is running. Stop the task to control the device yourself"), systemImage: "lock")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .glassCapsule()
                }
                if stream != nil, let notice = screen.streamError ?? screen.notice ?? screen.fallbackMessage {
                    HStack(spacing: 10) {
                        Text(notice)
                            .font(.callout)
                            .lineLimit(3)
                        if screen.isAndroid && (screen.streamError != nil || screen.fallbackMessage != nil) {
                            Button(L("Reconnect")) {
                                guard allowsInput else { return }
                                Task { await screen.reconnect() }
                            }
                            .glassButton()
                            .disabled(!allowsInput || screen.isReconnecting)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .glassCapsule()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 20)
            .animation(.smooth, value: screen.notice)
        }
    }

    private var showsHalfOpen: Bool {
        stream != nil && frameStyle == .foldableInner && screen.panelMirror != nil
    }

    @ViewBuilder
    private var preview: some View {
        if showsHalfOpen, let stream, let mirror = screen.panelMirror {
            let landscape = screen.aspectRatio > 1
            let angle = DuoPose.physicalRotation(screen.frameOrientation ?? .landscapeRight, inner: true)
            GeometryReader { area in
                let height = landscape ? area.size.height : area.size.width
                let width = (landscape ? area.size.width : area.size.height) / DuoPose.foreshortening
                DuoChassis(pose: .halfOpen, size: CGSize(width: width, height: height), rotation: angle) { _, left in
                    ScreenSurface(screenLayer: left ? stream.layer : mirror, acceptsInput: false, onTouch: { _, _ in })
                }
                .position(x: area.size.width / 2, y: area.size.height / 2)
                ScreenSurface(screenLayer: nil, acceptsInput: acceptsTouches,
                              onTouch: { phase, point in
                                  screen.touch(phase, at: DuoPose.screenPoint(point, landscape: landscape))
                              }, onKey: screen.sendKeystroke, onKeyboardBlur: screen.discardPendingKeystrokes)
            }
        } else {
            frame
        }
    }

    private func folding(_ fold: DuoFoldTransition, in area: CGSize, from size: CGSize) -> some View {
        let angle = DuoPose.physicalRotation(screen.frameOrientation ?? .portrait, inner: fold.from != .closed)
        let turned = abs(sin(angle)) > 0.5
        let initial = turned ? size.width : size.height
        let final = targetHeight(fold.to, in: area, turned: turned)
        return TimelineView(.animation) { _ in
            let t = fold.progress
            let pose = DuoPose.pose(from: fold.from, to: fold.to, progress: t)
            let interpolated = initial + (final - initial) * t * t * (3 - 2 * t)
            let limit = turned ? area.height - insets.top - insets.bottom : area.width - insets.leading - insets.trailing
            let h = !isCompact && zoom != nil ? interpolated : min(interpolated, max(limit, 1) / pose.projectedAspect)
            DuoChassis(pose: pose, size: CGSize(width: h * DuoPose.flatAspect, height: h), rotation: angle) { cover, _ in
                if cover == (fold.from == .closed), let image = fold.image {
                    Image(decorative: image, scale: 1).resizable()
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// Match the destination fit before the guest reports its new panel dimensions.
    private func targetHeight(_ posture: SimulatorPosture, in area: CGSize, turned: Bool) -> CGFloat {
        let cover = posture == .closed
        let style: DeviceFrameStyle = cover ? .foldableCover : .foldableInner
        let ratio = cover ? style.defaultScreenAspectRatio : 1 / style.defaultScreenAspectRatio
        let flat = style.outerSize(screenWidth: cover ? 466 : 951, screenAspectRatio: ratio)
        let natural = posture == .partiallyOpen ? DuoPose.halfOpenSize(flat) : flat
        let oriented = turned ? CGSize(width: natural.height, height: natural.width) : natural
        let fit = scaleToFit(oriented, in: area)
        return natural.height * (isCompact ? fit : zoom ?? fit)
    }

    private var frame: some View {
        let edgeInput = stream != nil && acceptsTouches && !screen.isScreenOff
        return DeviceFrame(screenAspectRatio: screen.aspectRatio, style: frameStyle,
                           orientation: screen.frameOrientation, screenCutouts: screen.screenCutouts,
                           onEdgeTouch: edgeInput ? { phase, point in screen.touch(phase, at: point) } : nil,
                           buttons: buttons,
                           // The side button also turns a dark display back on, so these outlast touches.
                           onPress: stream != nil && allowsInput && isFocused ? { screen.press($0) } : nil) {
            if let stream {
                liveSurface(stream)
            } else {
                standby
            }
        }
    }

    private var acceptsTouches: Bool {
        allowsInput && isFocused && screen.streamError == nil && !screen.isReconnecting && !screen.isChangingGeometry
    }

    private func liveSurface(_ stream: any ScreenStream) -> some View {
        ScreenSurface(
            screenLayer: stream.layer,
            orientation: screen.previewOrientation,
            layerOrientation: screen.streamRotation,
            acceptsInput: acceptsTouches,
            onTouch: { phase, point in screen.touch(phase, at: point) },
            onKey: screen.sendKeystroke, onKeyboardBlur: screen.discardPendingKeystrokes
        )
        .overlay {
            if screen.isScreenOff { ScreenOffCover(screen: screen, allowsInput: allowsInput && isFocused) }
        }
        .animation(.smooth(duration: 0.3), value: screen.isScreenOff)
        .overlay {
            if screen.lockState == .locked && !screen.isScreenOff {
                // Sits below a punch hole or notch, which the frame draws over the screen.
                GeometryReader { area in
                    Label(L("Device locked"), systemImage: "lock.fill")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.78), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 1) }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 12 + area.size.height * screen.screenCutouts.topReach(turnedTo: framePose))
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var naturalSize: CGSize {
        let flat = frameStyle.outerSize(screenWidth: max(screen.previewPointWidth ?? 1, 1),
                                        screenAspectRatio: screen.aspectRatio)
        return showsHalfOpen ? DuoPose.halfOpenSize(flat) : flat
    }

    /// The pose `DeviceFrame` turns its bezel and cutouts into.
    private var framePose: DeviceOrientation {
        screen.frameOrientation ?? (screen.aspectRatio > 1 ? .landscapeRight : .portrait)
    }

    private func scaleToFit(_ frame: CGSize, in area: CGSize) -> CGFloat {
        min(max(area.width - insets.leading - insets.trailing, 1) / frame.width,
            max(area.height - insets.top - insets.bottom, 1) / frame.height)
    }
}

/// The stream and bezel already have their destination orientation. Turn them together
/// through the remaining angle while interpolating the fitted size without stretching.
private struct PreviewRotation: ViewModifier, Animatable {
    let targetTurns: Double
    let aspectRatio: CGFloat
    var turns: Double
    var shortSide: CGFloat

    init(turns: Int, size: CGSize) {
        targetTurns = Double(turns)
        self.turns = targetTurns
        aspectRatio = size.width / size.height
        shortSide = min(size.width, size.height)
    }

    var animatableData: AnimatablePair<Double, CGFloat> {
        get { AnimatablePair(turns, shortSide) }
        set { (turns, shortSide) = (newValue.first, newValue.second) }
    }

    func body(content: Content) -> some View {
        content
            .frame(width: shortSide * max(aspectRatio, 1), height: shortSide / min(aspectRatio, 1))
            .rotationEffect(.degrees((turns - targetTurns) * 90))
            .allowsHitTesting(turns == targetTurns)
            // The interpolated pose above drives the transition, including the bezel buttons.
            .transaction(value: targetTurns) { $0.animation = nil }
    }
}

/// The proportions and hardware buttons of the preview frame.
enum DeviceFrameStyle {
    /// A foldable's outer screen, with the hinge along its leading edge, and its inner panel.
    case iPhone, iPad, android, foldableCover, foldableInner
    /// A simulator app's resizable scene: a window of its own, without a device around it.
    case resizableScene

    init(_ device: DeviceSummary?, showsInnerPanel: Bool = false, showsResizableScene: Bool = false) {
        if showsResizableScene {
            self = .resizableScene
        } else if device?.isAndroid == true {
            self = .android
        } else if device?.isPad == true {
            self = .iPad
        } else if device?.isFoldablePhone == true {
            self = showsInnerPanel ? .foldableInner : .foldableCover
        } else {
            self = .iPhone
        }
    }

    /// The screen's width over its height in the upright pose, until the device reports one.
    var defaultScreenAspectRatio: CGFloat {
        switch self {
        case .iPad: 3.0 / 4.0
        // iPhone Duo: a 1398 × 2034 cover and a 2007 × 2853 inner panel, mounted a quarter-turn.
        case .foldableCover: 1398.0 / 2034.0
        case .foldableInner: 2007.0 / 2853.0
        case .iPhone, .android, .resizableScene: 393.0 / 852.0
        }
    }

    // Use the 11-inch iPad Pro as the reference for tablet frames: an 834-point
    // display with 30-point corners and a 46-point inset on each side.
    private static let padShortSide: CGFloat = 834 + 2 * 46
    // iPhone Duo's cover is 466 points wide with a 16-point bezel. Its corners are 59 points
    // away from the hinge and 8 points along it. The inner panel is 669 points across with
    // 55-point corners and a 14-point bezel.
    private static let coverShortSide: CGFloat = 466 + 2 * 16
    private static let innerShortSide: CGFloat = 669 + 2 * 14

    var bezelFraction: CGFloat {
        switch self {
        case .iPad: 46 / Self.padShortSide
        case .foldableCover: 16 / Self.coverShortSide
        case .foldableInner: 14 / Self.innerShortSide
        case .iPhone, .android: 0.035
        case .resizableScene: 0
        }
    }

    /// Screen corner radii of the upright device, as fractions of the frame's short side.
    var screenCornerFractions: CornerFractions {
        switch self {
        case .iPad: .uniform(30 / Self.padShortSide)
        case .foldableCover:
            CornerFractions(topLeading: 8 / Self.coverShortSide, topTrailing: 59 / Self.coverShortSide,
                            bottomTrailing: 59 / Self.coverShortSide, bottomLeading: 8 / Self.coverShortSide)
        case .foldableInner: .uniform(55 / Self.innerShortSide)
        case .iPhone: .uniform(0.13)
        // Android panels vary too much to share the iPhone's curve; keep a modest one.
        case .android: .uniform(0.04)
        case .resizableScene: .uniform(0.015)
        }
    }

    /// Outer corner radii of the upright device. They follow the screen's corners around the
    /// bezel, except where a hinge keeps the body almost square.
    var outerCornerFractions: CornerFractions {
        var corners = screenCornerFractions
        corners.topLeading += bezelFraction
        corners.topTrailing += bezelFraction
        corners.bottomTrailing += bezelFraction
        corners.bottomLeading += bezelFraction
        if self == .foldableCover {
            corners.topLeading = 6 / Self.coverShortSide
            corners.bottomLeading = 6 / Self.coverShortSide
        }
        return corners
    }

    /// Whether the bezel shows a front camera, which marks the top of a device whose screen
    /// reports no cutout.
    var hasBezelCamera: Bool { self == .android }

    var bandFraction: CGFloat { self == .iPad ? 0.003 : 0.009 }
    var buttonFraction: CGFloat { self == .iPad ? 0.005 : 0.011 }

    /// Where the hinge shows on the upright device.
    enum Hinge { case leadingEdge, horizontalCenter }
    var hinge: Hinge? {
        switch self {
        case .foldableCover: .leadingEdge
        // The inner panel's upright pose is its native portrait one, so the hinge crosses it.
        case .foldableInner: .horizontalCenter
        case .iPhone, .iPad, .android, .resizableScene: nil
        }
    }

    struct CornerFractions: Equatable {
        var topLeading, topTrailing, bottomTrailing, bottomLeading: CGFloat

        static func uniform(_ value: CGFloat) -> Self {
            Self(topLeading: value, topTrailing: value, bottomTrailing: value, bottomLeading: value)
        }

        /// The same corners after the device turns into `orientation`.
        func turned(to orientation: DeviceOrientation) -> Self {
            var corners = [topLeading, topTrailing, bottomTrailing, bottomLeading]
            let turns = (DeviceOrientation.portrait.quarterTurns(to: orientation, preferring: .right) + 4) % 4
            for _ in 0..<turns { corners.insert(corners.removeLast(), at: 0) }
            return Self(topLeading: corners[0], topTrailing: corners[1],
                        bottomTrailing: corners[2], bottomLeading: corners[3])
        }

        func scaled(by length: CGFloat, adding inset: CGFloat = 0) -> RectangleCornerRadii {
            RectangleCornerRadii(topLeading: max(topLeading * length + inset, 0),
                                 bottomLeading: max(bottomLeading * length + inset, 0),
                                 bottomTrailing: max(bottomTrailing * length + inset, 0),
                                 topTrailing: max(topTrailing * length + inset, 0))
        }
    }

    func outerAspectRatio(screenAspectRatio: CGFloat) -> CGFloat {
        let size = outerSize(screenWidth: 1, screenAspectRatio: screenAspectRatio)
        return size.width / size.height
    }

    /// The bezel's size around a screen of the given width.
    func outerSize(screenWidth: CGFloat, screenAspectRatio: CGFloat) -> CGSize {
        let screenHeight = screenWidth / screenAspectRatio
        let shortSide = min(screenWidth, screenHeight) / (1 - 2 * bezelFraction)
        let bezel = shortSide * bezelFraction
        return CGSize(width: screenWidth + 2 * bezel, height: screenHeight + 2 * bezel)
    }

    /// The normalized screen point under a location in a frame of the given size. Locations on
    /// the bezel land on the nearest screen edge.
    func screenPoint(at location: CGPoint, inFrameOf size: CGSize) -> CGPoint {
        let bezel = min(size.width, size.height) * bezelFraction
        let x = (location.x - bezel) / max(size.width - 2 * bezel, 1)
        let y = (location.y - bezel) / max(size.height - 2 * bezel, 1)
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    /// A button on one edge of the upright device, placed by fractions of that edge's length.
    struct SideButton {
        enum Edge { case leading, trailing, top }
        let edge: Edge
        let start: CGFloat
        let length: CGFloat
        /// What it presses. A rocker lists its ends from the top down.
        let presses: [HardwareButton]
        /// Whether it lies level with the band instead of standing out of it.
        var isFlush = false

        /// The part of the button that presses one of `presses`.
        func part(_ index: Int) -> SideButton {
            let share = length / CGFloat(presses.count)
            return SideButton(edge: edge, start: start + share * CGFloat(index), length: share, presses: [presses[index]])
        }
    }

    var sideButtons: [SideButton] {
        switch self {
        case .iPhone:
            // The first is the mute switch on models without an Action button. Camera Control is
            // drawn only on models that have it.
            [.init(edge: .leading, start: 0.17, length: 0.045, presses: [.action]),
             .init(edge: .leading, start: 0.25, length: 0.08, presses: [.volumeUp]),
             .init(edge: .leading, start: 0.35, length: 0.08, presses: [.volumeDown]),
             .init(edge: .trailing, start: 0.28, length: 0.12, presses: [.lock]),
             .init(edge: .trailing, start: 0.57, length: 0.1, presses: [.cameraControl], isFlush: true)]
        case .iPad:
            [.init(edge: .top, start: 0.78, length: 0.08, presses: [.lock]),
             .init(edge: .trailing, start: 0.07, length: 0.05, presses: [.volumeUp]),
             .init(edge: .trailing, start: 0.13, length: 0.05, presses: [.volumeDown])]
        case .android:
            [.init(edge: .trailing, start: 0.2, length: 0.1, presses: [.volumeUp, .volumeDown]),
             .init(edge: .trailing, start: 0.34, length: 0.065, presses: [.lock])]
        case .foldableCover:
            // Simulator's phone15 chrome: both volume buttons on top, the side button opposite the hinge.
            [.init(edge: .top, start: 0.46, length: 0.13, presses: [.volumeDown]),
             .init(edge: .top, start: 0.615, length: 0.13, presses: [.volumeUp]),
             .init(edge: .trailing, start: 0.285, length: 0.16, presses: [.lock])]
        case .foldableInner:
            // The same buttons on the open device, whose top edge is this panel's leading edge
            // and whose side button edge is its top.
            [.init(edge: .leading, start: 0.13, length: 0.065, presses: [.volumeUp]),
             .init(edge: .leading, start: 0.205, length: 0.065, presses: [.volumeDown]),
             .init(edge: .top, start: 0.285, length: 0.16, presses: [.lock])]
        case .resizableScene: []
        }
    }

    /// Each of `buttons` that has a place on the frame, with where it is.
    func pressableParts(of buttons: [HardwareButton]) -> [(button: HardwareButton, shape: SideButton)] {
        sideButtons.flatMap { shape in
            shape.presses.enumerated().filter { buttons.contains($0.element) }.map { ($0.element, shape.part($0.offset)) }
        }
    }
}

extension EnvironmentValues {
    @Entry var showsDeviceFrameShadow = true
    /// How far the device's screen is darkened, following its corners and, on a half-open
    /// foldable, its two halves. The bezel stays as it is.
    @Entry var deviceScreenDimming = 0.0
}

/// A device-like bezel. The inner screen keeps the device's exact aspect ratio, so normalized
/// touch coordinates over it map one-to-one to the framebuffer.
struct DeviceFrame<Content: View>: View {
    @Environment(\.showsDeviceFrameShadow) private var showsShadow
    @Environment(\.deviceScreenDimming) private var screenDimming
    let screenAspectRatio: CGFloat
    var style = DeviceFrameStyle.iPhone
    var orientation: DeviceOrientation?
    /// Punch holes and notches, normalized to the upright screen and drawn over its content.
    var screenCutouts: [CGRect] = []
    /// Receives drags that start on the bezel, so system edge gestures (Home, Back, Control
    /// Center) don't need to begin on the screen's outermost pixel.
    var onEdgeTouch: ((TouchPhase, CGPoint) -> Void)?
    /// The buttons the device has. The frame shows Camera Control only with it here.
    var buttons: [HardwareButton] = []
    /// Presses a button that was clicked on the frame, or nil to only draw them.
    var onPress: ((HardwareButton) -> Void)?
    @ViewBuilder var content: Content
    @State private var hoveredButton: HardwareButton?
    @GestureState private var isEdgeDragging = false
    /// The last point sent for the bezel drag in progress.
    @State private var edgeTouch: CGPoint?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let shortSide = min(size.width, size.height)
            let bezel = shortSide * style.bezelFraction
            let band = max(shortSide * style.bandFraction, 1.5)
            let devicePose = pose(in: size)
            let screenCorners = style.screenCornerFractions.turned(to: devicePose)
            let outerCorners = style.outerCornerFractions.turned(to: devicePose)
            let screen = UnevenRoundedRectangle(cornerRadii: screenCorners.scaled(by: shortSide), style: .continuous)
            let outer = UnevenRoundedRectangle(cornerRadii: outerCorners.scaled(by: shortSide), style: .continuous)
            let inner = UnevenRoundedRectangle(cornerRadii: outerCorners.scaled(by: shortSide, adding: -band),
                                               style: .continuous)
            ZStack {
                // Drawn first, so only the part standing out of the band shows.
                ForEach(Array(shownButtons.enumerated()), id: \.offset) { _, button in
                    let thickness = max(shortSide * style.buttonFraction, 2)
                    let rect = buttonRect(button, in: size, thickness: button.isFlush ? thickness * 0.4 : thickness)
                    let lit = hoveredButton.map(button.presses.contains) == true ? 0.3 : 0
                    RoundedRectangle(cornerRadius: min(rect.width, rect.height) / 2)
                        .fill(LinearGradient(colors: [Color(white: 0.34 + lit), Color(white: 0.2 + lit)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
                outer
                    .fill(LinearGradient(colors: [Color(white: 0.36), Color(white: 0.2), Color(white: 0.3)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: showsShadow ? .black.opacity(0.4) : .clear, radius: 30, y: 14)
                inner
                    .fill(Color(white: 0.04))
                    .padding(band)
                if style.hasBezelCamera && screenCutouts.isEmpty {
                    let diameter = max((bezel - band) * 0.72, 3)
                    let lens = turned(CGRect(x: (shortSide - diameter) / 2, y: (band + bezel - diameter) / 2,
                                             width: diameter, height: diameter), in: size)
                    CameraLens()
                        .frame(width: lens.width, height: lens.height)
                        .position(x: lens.midX, y: lens.midY)
                        .allowsHitTesting(false)
                }
                if let hinge = style.hinge {
                    hingeView(hinge, in: size, bezel: bezel, band: band)
                        .clipShape(outer)
                        .allowsHitTesting(false)
                }
                outer
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
                if let onEdgeTouch {
                    // The screen content sits above this and keeps its own pointer input.
                    outer
                        .fill(.clear)
                        .contentShape(outer)
                        .gesture(edgeDrag(in: size, onTouch: onEdgeTouch))
                }
                if let onPress {
                    ForEach(style.pressableParts(of: buttons), id: \.button) { part in
                        let rect = pressRect(part.shape, in: size, bezel: bezel)
                        Color.clear
                            .frame(width: rect.width, height: rect.height)
                            .contentShape(Rectangle())
                            .onHover { inside in
                                if inside { hoveredButton = part.button }
                                else if hoveredButton == part.button { hoveredButton = nil }
                            }
                            .help(part.button.title)
                            .onTapGesture { onPress(part.button) }
                            // A drag from here is still one from the bezel.
                            .gesture(onEdgeTouch.map { edgeDrag(in: size, onTouch: $0) })
                            .position(x: rect.midX, y: rect.midY)
                    }
                    // The control bar has all of these under the same names.
                    .accessibilityHidden(true)
                }
                content
                    .overlay {
                        if screenDimming > 0 {
                            Color.black.opacity(screenDimming)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay {
                        if !screenCutouts.isEmpty {
                            ScreenCutoutShapes(cutouts: screenCutouts.map { $0.normalizedTurned(to: devicePose) })
                                .allowsHitTesting(false)
                        }
                    }
                    .clipShape(screen)
                    .padding(bezel)
            }
            .coordinateSpace(.named(Self.space))
        }
        .aspectRatio(style.outerAspectRatio(screenAspectRatio: screenAspectRatio), contentMode: .fit)
        .onChange(of: isEdgeDragging) { _, dragging in
            // A cancelled drag never reaches onEnded; release its touch here.
            guard !dragging, let point = edgeTouch else { return }
            edgeTouch = nil
            onEdgeTouch?(.ended, point)
        }
    }

    /// A plain click on the bezel does nothing; a drag starts at the nearest screen edge.
    private func edgeDrag(in size: CGSize, onTouch: @escaping (TouchPhase, CGPoint) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.space))
            .updating($isEdgeDragging) { _, dragging, _ in dragging = true }
            .onChanged { drag in
                if edgeTouch == nil {
                    onTouch(.began, style.screenPoint(at: drag.startLocation, inFrameOf: size))
                }
                let point = style.screenPoint(at: drag.location, inFrameOf: size)
                edgeTouch = point
                onTouch(.moved, point)
            }
            .onEnded { drag in
                guard edgeTouch != nil else { return }
                edgeTouch = nil
                onTouch(.ended, style.screenPoint(at: drag.location, inFrameOf: size))
            }
    }

    /// The upright device's pose in a frame of the given size.
    private func pose(in size: CGSize) -> DeviceOrientation {
        orientation ?? (size.width > size.height ? .landscapeRight : .portrait)
    }

    private static var space: String { "deviceFrame" }

    private var shownButtons: [DeviceFrameStyle.SideButton] {
        style.sideButtons.filter { $0.presses != [.cameraControl] || buttons.contains(.cameraControl) }
    }

    /// Where a click presses the button: wider than it looks, from outside the frame to the screen.
    private func pressRect(_ button: DeviceFrameStyle.SideButton, in size: CGSize, bezel: CGFloat) -> CGRect {
        buttonRect(button, in: size, outside: 10, inside: bezel)
    }

    /// The button's rectangle in frame coordinates. Positions are given for the upright device
    /// and turn with it when the screen is landscape.
    private func buttonRect(_ button: DeviceFrameStyle.SideButton, in size: CGSize, thickness: CGFloat) -> CGRect {
        // Reaches under the band, so the button meets the frame without a gap.
        buttonRect(button, in: size, outside: thickness, inside: thickness)
    }

    private func buttonRect(_ button: DeviceFrameStyle.SideButton, in size: CGSize,
                            outside: CGFloat, inside: CGFloat) -> CGRect {
        let width = min(size.width, size.height)
        let height = max(size.width, size.height)
        let depth = outside + inside
        let upright: CGRect = switch button.edge {
        case .leading: CGRect(x: -outside, y: button.start * height, width: depth, height: button.length * height)
        case .trailing: CGRect(x: width - inside, y: button.start * height, width: depth, height: button.length * height)
        case .top: CGRect(x: button.start * width, y: -outside, width: button.length * width, height: depth)
        }
        return turned(upright, in: size)
    }

    /// A rectangle given on the upright device, in the coordinates of the frame's current pose.
    private func turned(_ upright: CGRect, in size: CGSize) -> CGRect {
        let width = min(size.width, size.height)
        let height = max(size.width, size.height)
        switch pose(in: size) {
        case .portrait: return upright
        case .landscapeRight:
            return CGRect(x: height - upright.maxY, y: upright.minX, width: upright.height, height: upright.width)
        case .portraitUpsideDown:
            return CGRect(x: width - upright.maxX, y: height - upright.maxY, width: upright.width, height: upright.height)
        case .landscapeLeft:
            return CGRect(x: upright.minY, y: width - upright.maxX, width: upright.height, height: upright.width)
        }
    }

    /// A foldable's hinge: a metal spine along the cover's edge, or the seam between the two
    /// halves of the open device, which shows on the bezel while the screen covers the rest.
    @ViewBuilder
    private func hingeView(_ hinge: DeviceFrameStyle.Hinge, in size: CGSize, bezel: CGFloat, band: CGFloat) -> some View {
        let width = min(size.width, size.height)
        let height = max(size.width, size.height)
        switch hinge {
        case .leadingEdge:
            let spine = turned(CGRect(x: 0, y: 0, width: bezel * 0.6, height: height), in: size)
            let seam = turned(CGRect(x: bezel * 0.6, y: 0, width: max(band * 0.5, 1), height: height), in: size)
            ZStack {
                Rectangle()
                    .fill(Color(white: 0.2))
                    .frame(width: spine.width, height: spine.height)
                    .position(x: spine.midX, y: spine.midY)
                Rectangle()
                    .fill(.black.opacity(0.85))
                    .frame(width: seam.width, height: seam.height)
                    .position(x: seam.midX, y: seam.midY)
            }
        case .horizontalCenter:
            let thickness = max(band * 0.6, 1)
            let seam = turned(CGRect(x: 0, y: (height - thickness) / 2, width: width, height: thickness), in: size)
            Rectangle()
                .fill(.black.opacity(0.85))
                .frame(width: seam.width, height: seam.height)
                .position(x: seam.midX, y: seam.midY)
        }
    }
}

extension CGRect {
    /// A rectangle normalized to the upright screen, in the screen's own coordinates once the
    /// device turns into `orientation`. Matches how `DeviceFrame` turns its bezel.
    func normalizedTurned(to orientation: DeviceOrientation) -> CGRect {
        switch orientation {
        case .portrait: self
        case .landscapeRight: CGRect(x: 1 - maxY, y: minX, width: height, height: width)
        case .portraitUpsideDown: CGRect(x: 1 - maxX, y: 1 - maxY, width: width, height: height)
        case .landscapeLeft: CGRect(x: minY, y: 1 - maxX, width: height, height: width)
        }
    }
}

extension [CGRect] {
    /// How far, as a fraction of the screen's height, cutouts near the top reach down once the
    /// device turns into `orientation`.
    func topReach(turnedTo orientation: DeviceOrientation) -> CGFloat {
        map { $0.normalizedTurned(to: orientation) }.filter { $0.maxY < 0.25 }.map(\.maxY).max() ?? 0
    }
}

/// Punch holes and notches, given normalized to the screen in its current pose. A cutout that
/// meets an edge runs past it, so only its inner corners round, as on a notch.
private struct ScreenCutoutShapes: View {
    let cutouts: [CGRect]

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ForEach(Array(cutouts.enumerated()), id: \.offset) { _, cutout in
                let rect = CGRect(x: cutout.minX * size.width, y: cutout.minY * size.height,
                                  width: cutout.width * size.width, height: cutout.height * size.height)
                let radius = min(rect.width, rect.height) / 2
                let shape = rect.inset(by: EdgeInsets(top: cutout.minY < 0.002 ? -radius : 0,
                                                      leading: cutout.minX < 0.002 ? -radius : 0,
                                                      bottom: cutout.maxY > 0.998 ? -radius : 0,
                                                      trailing: cutout.maxX > 0.998 ? -radius : 0))
                let lens = radius * 1.1
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.black)
                    .frame(width: shape.width, height: shape.height)
                    .position(x: shape.midX, y: shape.midY)
                CameraLens()
                    .frame(width: lens, height: lens)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

private extension CGRect {
    func inset(by insets: EdgeInsets) -> CGRect {
        CGRect(x: minX + insets.leading, y: minY + insets.top,
               width: width - insets.leading - insets.trailing, height: height - insets.top - insets.bottom)
    }
}

/// A front camera's lens, behind a punch hole or in the bezel.
private struct CameraLens: View {
    var body: some View {
        GeometryReader { geometry in
            let diameter = min(geometry.size.width, geometry.size.height)
            Circle()
                .fill(RadialGradient(colors: [Color(red: 0.2, green: 0.24, blue: 0.34), Color(white: 0.07)],
                                     center: UnitPoint(x: 0.36, y: 0.34), startRadius: 0, endRadius: diameter * 0.6))
                .overlay { Circle().strokeBorder(Color(white: 0.3), lineWidth: max(diameter * 0.1, 0.5)) }
        }
    }
}

/// Stands in for the last frame while the device's display is off, which would otherwise stay
/// on screen as if it were live.
private struct ScreenOffCover: View {
    @ObservedObject var screen: ScreenModel
    let allowsInput: Bool

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 10) {
                Image(systemName: screen.lockState == .locked ? "lock.fill" : "moon.fill")
                    .font(.system(size: 22, weight: .semibold))
                Text(L("Screen off"))
                    .font(.headline)
                Text(screen.lockState == .locked ? L("Device locked") : L("The device is not sending a picture right now"))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
                Button(L("Wake Screen")) { screen.wakeScreen() }
                    .glassButton()
                    .disabled(!allowsInput)
                    .padding(.top, 6)
            }
            .foregroundStyle(.white)
        }
        .transition(.opacity)
    }
}
