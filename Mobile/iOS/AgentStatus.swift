import PhoneUseRemote
import SwiftUI
import UIKit

/// How the Mac shows an AI agent operating a device, repeated here so the person on the iPhone
/// knows before touching it.
extension RemoteOccupant {
    private static let neutral = Brand(mark: nil, background: 0x5E5E66, foreground: 0xFFFFFF,
                                       darkBackground: 0x5E5E66, darkForeground: 0xFFFFFF)

    /// The agent's brand color, following light or dark appearance.
    var fill: Color {
        let brand = brand ?? Self.neutral
        return .adaptive(light: brand.background, dark: brand.darkBackground)
    }

    /// Text and symbols drawn on `fill`.
    var onFill: Color {
        let brand = brand ?? Self.neutral
        return .adaptive(light: brand.foreground, dark: brand.darkForeground)
    }

    /// "In use by Claude Code" while an operation runs, "Recently used by Claude Code" after it.
    var title: String { isOperating ? L("In use by \(name)") : L("Recently used by \(name)") }

    /// "phone-use · Active 8 sec ago", or "phone-use · Operation in progress" while one runs.
    func status(now: Date) -> String {
        [detail, isOperating ? L("Operation in progress") : L("Active \(Self.ago(lastActive, now: now))")]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// "just now", "8 sec ago", "3 min ago". The Mac's clock may run slightly ahead, so the future reads as now.
    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<3: return L("just now")
        case ..<60: return L("\(seconds) sec ago")
        case ..<3600: return L("\(seconds / 60) min ago")
        default: return L("\(seconds / 3600) hr ago")
        }
    }
}

private extension Color {
    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        func color(_ rgb: UInt32) -> UIColor {
            UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                    blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
        }
        return Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? color(dark) : color(light) })
    }
}

/// The agent's logo, or a sparkle for agents without one.
struct AgentMark: View {
    let occupant: RemoteOccupant

    var body: some View {
        if let mark = occupant.brand?.mark, let image = UIImage(named: "AgentMark-" + mark) {
            Image(uiImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "sparkle")
                .resizable()
                .scaledToFit()
        }
    }
}

/// The agent's name on a solid label in its brand color.
struct AgentBadge: View {
    let occupant: RemoteOccupant
    @ScaledMetric(relativeTo: .caption) private var markSize = 10

    var body: some View {
        HStack(spacing: 4) {
            AgentMark(occupant: occupant)
                .frame(width: markSize, height: markSize)
            Text(occupant.name)
                .font(.caption.weight(.semibold))
        }
        .lineLimit(1)
        .foregroundStyle(occupant.onFill)
        .padding(.leading, 7)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(occupant.fill, in: Capsule())
        .overlay(Capsule().strokeBorder(
            LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)], startPoint: .top, endPoint: .bottom),
            lineWidth: 0.75))
        .fixedSize()
    }
}

/// A device row's line saying which agent uses the device, for which project, and how recently.
struct AgentTag: View {
    let occupant: RemoteOccupant

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 6) {
                AgentBadge(occupant: occupant)
                Text(occupant.isOperating ? L("In use") : RemoteOccupant.ago(occupant.lastActive, now: context.date))
                    .monospacedDigit()
                    .foregroundStyle(occupant.isOperating ? Color(.label) : Color(.secondaryLabel))
                if let detail = occupant.detail {
                    Text(detail)
                        .foregroundStyle(Color(.secondaryLabel))
                        .truncationMode(.middle)
                }
            }
            .font(.footnote)
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L("\(occupant.title), \(occupant.status(now: context.date))"))
        }
    }
}

/// Floats over the device's picture while an agent uses it. Touches pass through to the device.
struct AgentBanner: View {
    let occupant: RemoteOccupant
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 9) {
            AgentMark(occupant: occupant)
                .frame(width: 13, height: 13)
                .foregroundStyle(occupant.onFill)
                .frame(width: 28, height: 28)
                .background(occupant.fill, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.75))
                .overlay {
                    if occupant.isOperating && !reduceMotion {
                        // A ring that breathes while the agent acts on the device.
                        Circle()
                            .stroke(occupant.fill, lineWidth: 2)
                            .padding(-3)
                            .phaseAnimator([0.15, 0.9]) { ring, opacity in
                                ring.opacity(opacity)
                            } animation: { _ in .easeInOut(duration: 0.8) }
                    }
                }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(alignment: .leading, spacing: 1) {
                    Text(occupant.title)
                        .font(.footnote.weight(.semibold))
                    Text(occupant.status(now: context.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .lineLimit(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L("\(occupant.title), \(occupant.status(now: context.date))"))
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 5)
        .padding(.trailing, 14)
        .padding(.vertical, 5)
        .floatingGlass(in: Capsule())
        .allowsHitTesting(false)
    }
}
