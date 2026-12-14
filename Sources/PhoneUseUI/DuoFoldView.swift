import PhoneUseKit
import SwiftUI

/// The guest changes panels asynchronously. Keep the outgoing pixels on their original
/// face while the hinge moves, even if the guest has already blanked that framebuffer.
struct DuoFoldTransition {
    let from: SimulatorPosture
    let to: SimulatorPosture
    let image: CGImage?
    let start = ContinuousClock.now

    var progress: Double {
        let elapsed = start.duration(to: .now).components
        return min(1, (Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18) / 1.15)
    }
}

/// Looking down the hinge, both angles run from the positive X axis towards the viewer.
/// The left leaf carries the cover, the right leaf carries the rear cameras.
struct DuoPose {
    let left: Double
    let right: Double
    let brightness: Double
    static let flatAspect = 1 / DeviceFrameStyle.foldableInner.outerAspectRatio(
        screenAspectRatio: DeviceFrameStyle.foldableInner.defaultScreenAspectRatio)
    static let foreshortening = cos(Double.pi / 4)
    static let focalLength = 4.5  // in chassis heights
    static let halfOpen = DuoPose(left: .pi * 0.75, right: .pi * 0.25, brightness: 1)

    func extent(_ angle: Double) -> CGFloat {
        let radius = Self.flatAspect / 2
        return radius * cos(angle) / (1 - radius * sin(angle) / Self.focalLength)
    }

    var scale: CGFloat {
        1 - Self.flatAspect / 2 * max(0, sin(left), sin(right)) / Self.focalLength
    }

    var projectedAspect: CGFloat {
        let a = extent(left), b = extent(right)
        return max((max(0, a, b) - min(0, a, b)) * scale, 0.001)
    }

    static func pose(from: SimulatorPosture, to: SimulatorPosture, progress: Double) -> Self {
        func ease(_ start: Double, _ end: Double) -> Double {
            let t = min(max((progress - start) / (end - start), 0), 1)
            return t * t * (3 - 2 * t)
        }

        let flat = Double.pi
        let half = Self.halfOpen
        if from == .closed {
            // Unwrap the camera side behind the cover, then turn the opened book around.
            let opening = to.angle * .pi / 180
            let turn = (to == .openFlat ? flat : half.left) * ease(0.35, 1)
            return Self(left: turn, right: turn - opening * ease(0, 0.59),
                        brightness: 1 - ease(0, 0.24))
        } else if to == .closed {
            // Fold the right leaf over the display. The camera back faces us before
            // the closed device turns over to reveal the cover.
            let a = from == .openFlat ? flat : half.left
            let b = from == .openFlat ? 0 : half.right
            let turn = flat * ease(0.55, 1)
            return Self(left: a + (flat - a) * ease(0, 0.48) - turn,
                        right: b + (flat - b) * ease(0, 0.5) - turn,
                        brightness: 1 - ease(0.08, 0.52))
        }
        let closing = to == .partiallyOpen
        let leftFold = closing ? ease(0.2, 1) : 1 - ease(0, 0.8)
        let rightFold = closing ? ease(0, 0.8) : 1 - ease(0.2, 1)
        return Self(left: flat - leftFold * .pi / 4, right: rightFold * .pi / 4,
                    brightness: 1 - 0.48 * sin(.pi * progress))
    }

    /// The physical hinge is vertical with the cover upright. The inner framebuffer
    /// is mounted a quarter-turn clockwise from that pose.
    static func physicalRotation(_ orientation: DeviceOrientation, inner: Bool) -> Double {
        orientation.radians - (inner ? .pi / 2 : 0)
    }

    static func halfOpenSize(_ flat: CGSize) -> CGSize {
        flat.width > flat.height
            ? CGSize(width: flat.width * foreshortening, height: flat.height)
            : CGSize(width: flat.width, height: flat.height * foreshortening)
    }

    /// Invert the perspective divide about the spine, then remove the bezel. Mapping
    /// the whole frame at once lets a drag continue across the hinge without lifting.
    static func screenPoint(_ point: CGPoint, landscape: Bool) -> CGPoint {
        let style = DeviceFrameStyle.foldableInner
        let depth = flatAspect / 2 * foreshortening / focalLength
        let distance = abs((landscape ? point.x : point.y) - 0.5) * 2
        let scale = 1 - depth * (1 - distance)
        let size = style.outerSize(screenWidth: landscape ? 951 : 669,
                                   screenAspectRatio: landscape ? 1 / style.defaultScreenAspectRatio
                                                               : style.defaultScreenAspectRatio)
        let unprojected = CGPoint(x: (0.5 + (point.x - 0.5) / scale) * size.width,
                                  y: (0.5 + (point.y - 0.5) / scale) * size.height)
        return style.screenPoint(at: unprojected, inFrameOf: size)
    }
}

struct DuoChassis<Display: View>: View {
    let pose: DuoPose
    /// Size of the two leaves laid flat, in physical upright coordinates.
    let size: CGSize
    let rotation: Double
    @ViewBuilder var display: (_ cover: Bool, _ left: Bool) -> Display

    private var width: CGFloat { size.width / 2 }
    private var height: CGFloat { size.height }
    private var focal: CGFloat { height * DuoPose.focalLength }
    private func extent(_ angle: Double) -> CGFloat {
        height * pose.extent(angle)
    }

    var body: some View {
        let x1 = extent(pose.left), x2 = extent(pose.right)
        let center = (max(0, x1, x2) + min(0, x1, x2)) / 2
        let leftOnTop = sin(pose.left) > sin(pose.right) || pose.left == 0
        // While both halves of the display face the viewer, the lower one reaches under the
        // upper one so their edges never leave a hairline at the hinge.
        let open = cos(pose.left) < 0 && cos(pose.right) >= 0
        // The outer edges come towards the viewer. Leave room for their magnification.
        ZStack {
            leaf(left: true, angle: pose.left, center: center, tucked: open && !leftOnTop)
                .zIndex(leftOnTop ? 1 : 0)
            leaf(left: false, angle: pose.right, center: center, tucked: open && leftOnTop)
        }
        .frame(width: size.width, height: height)
        .scaleEffect(pose.scale)
        .rotationEffect(.radians(rotation))
        .environment(\.showsDeviceFrameShadow, false)
        .allowsHitTesting(false)
    }

    /// Width of the rim that stands in for a leaf's thickness. It only shows while the
    /// leaf is within 30° of edge-on, never on a leaf at rest.
    static func rimWidth(angle: Double, height: CGFloat) -> CGFloat {
        height * 0.027 * max(0, 1 - 2 * abs(cos(angle)))
    }

    private func leaf(left: Bool, angle: Double, center: CGFloat, tucked: Bool) -> some View {
        let extendsRight = cos(angle) >= 0
        let inner = left != extendsRight
        let edge = Self.rimWidth(angle: angle, height: height)
        let reach: CGFloat = tucked ? 2 : 0
        let outerSide: Alignment = left ? .leading : .trailing
        // Project both leaves with a common vanishing point and exactly the same
        // hinge endpoints. A local rotation3DEffect would separate them at the seam.
        var projection = CATransform3DIdentity
        projection.m11 = max(abs(cos(angle)), 0.0001)
        projection.m14 = (extendsRight ? -1 : 1) * sin(angle) / focal
        projection = CATransform3DTranslate(projection, extendsRight ? 0 : -width, -height / 2, 0)
        projection = CATransform3DConcat(projection,
            CATransform3DMakeTranslation(width / 2 - center, height / 2, 0))
        return ZStack {
            let end = extent(angle) - center
            let depth = 1 - width * sin(angle) / focal
            // A machined rim remains visible when a panel passes edge-on.
            if edge > 0 {
                RoundedRectangle(cornerRadius: edge / 2)
                    .fill(LinearGradient(colors: [.gray, .white, .gray, Color(white: 0.22), .gray, .white, .gray],
                                         startPoint: .top, endPoint: .bottom))
                    .frame(width: edge, height: height * 0.91 / depth)
                    .offset(x: end)
            }
            Group {
                if inner {
                    // The shading runs past the hinge so it ends on the same edge as the screen.
                    // Flatten the leaf before trimming it. Under the perspective, Core Animation
                    // otherwise trims the screen's own rounded clip and the shading's mask about a
                    // pixel past the hinge, and that darkened sliver shows as a line.
                    let strength = abs(sin(angle))
                    panel(cover: false, left: left)
                        .frame(width: width + reach, height: height, alignment: outerSide)
                        .overlay(alignment: outerSide) {
                            LinearGradient(colors: [.black.opacity(strength * 0.48), .black.opacity(strength * 0.12),
                                                    .white.opacity(strength * 0.06)],
                                           startPoint: left ? .trailing : .leading,
                                           endPoint: left ? .leading : .trailing)
                                .mask(leafShape(left: left))
                                .frame(width: width + reach + 2)
                        }
                        .compositingGroup()
                        .clipped()
                        .frame(width: width, height: height, alignment: outerSide)
                } else if left {
                    panel(cover: true, left: true)
                } else {
                    DuoCameraBack()
                }
            }
            .frame(width: width, height: height)
            .projectionEffect(ProjectionTransform(projection))
        }
        .frame(width: width, height: height)
    }

    private func leafShape(left: Bool) -> some Shape {
        let r = height * 0.1
        return UnevenRoundedRectangle(topLeadingRadius: left ? r : 0, bottomLeadingRadius: left ? r : 0,
                                      bottomTrailingRadius: left ? 0 : r, topTrailingRadius: left ? 0 : r)
    }

    private func panel(cover: Bool, left: Bool) -> some View {
        let style: DeviceFrameStyle = cover ? .foldableCover : .foldableInner
        let ratio = cover ? style.defaultScreenAspectRatio : 1 / style.defaultScreenAspectRatio
        return DeviceFrame(screenAspectRatio: ratio, style: style,
                           orientation: cover ? .portrait : .landscapeRight) {
            GeometryReader { area in
                let turned = abs(sin(rotation)) > 0.5
                Color.black.overlay {
                    display(cover, left)
                        .frame(width: turned ? area.size.height : area.size.width,
                               height: turned ? area.size.width : area.size.height)
                        .rotationEffect(.radians(-rotation))
                        .opacity(pose.brightness)
                }
            }
        }
        .frame(width: cover ? width : size.width, height: height)
    }
}

private struct DuoCameraBack: View {
    var body: some View {
        GeometryReader { area in
            let w = area.size.width
            let shape = UnevenRoundedRectangle(topLeadingRadius: w * 0.14, bottomLeadingRadius: w * 0.14,
                                               bottomTrailingRadius: w * 0.012, topTrailingRadius: w * 0.012)
            shape.fill(LinearGradient(colors: [Color(white: 0.94), Color(white: 0.76), Color(white: 0.88)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay { shape.strokeBorder(Color(white: 0.55), lineWidth: w * 0.012) }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: w * 0.025) {
                        ForEach(0..<2) { _ in
                            Circle()
                                .fill(RadialGradient(colors: [Color(red: 0.15, green: 0.18, blue: 0.26), .black,
                                                              Color(white: 0.12), .black],
                                                     center: .center, startRadius: 0, endRadius: w * 0.095))
                                .overlay { Circle().strokeBorder(Color(white: 0.56), lineWidth: w * 0.012) }
                                .frame(width: w * 0.19, height: w * 0.19)
                        }
                        Circle().fill(.white).frame(width: w * 0.069)
                    }
                    .padding(w * 0.029)
                    .background(Color(white: 0.89), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: w * 0.025, y: w * 0.013)
                    .padding(w * 0.04)
                }
        }
    }
}
