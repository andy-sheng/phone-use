import CoreFoundation
import CoreGraphics
import CoreText
import Foundation

/// One issue or element bounding box drawn onto a top-left-origin screenshot.
public struct AccessibilityAnnotatedBox: Sendable, Equatable {
    public let index: Int
    public let frame: CGRect
    public let severity: String

    public init(index: Int, frame: CGRect, severity: String = "error") {
        self.index = index
        self.frame = frame
        self.severity = severity
    }
}

public struct AnnotatedScreenshot: @unchecked Sendable {
    public let image: CGImage
    public let annotatedIndices: [Int]
    public let rectScaleApplied: Double
}

/// Draws numbered bounding boxes and point-inspection crosshairs onto device screenshots
/// using pure CoreGraphics + CoreText (headless-safe and independent of AppKit).
public enum AccessibilityAnnotation {
    public static func annotate(_ image: CGImage, pointSize: CGSize, pointScale: Double,
                                boxes: [AccessibilityAnnotatedBox]) -> AnnotatedScreenshot? {
        let width = Int(pointSize.width.rounded())
        let height = Int(pointSize.height.rounded())
        guard width > 0, height > 0,
              let context = makeContext(width: width, height: height) else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.draw(image, in: canvas)

        let scaleApplied = rectScale(for: boxes, width: Double(width), height: Double(height), pointScale: pointScale)
        var annotated: [Int] = []
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 11, nil)

        for box in boxes {
            let scaled = CGRect(x: box.frame.origin.x * scaleApplied,
                                y: box.frame.origin.y * scaleApplied,
                                width: box.frame.size.width * scaleApplied,
                                height: box.frame.size.height * scaleApplied)
            guard scaled.width.isFinite, scaled.height.isFinite,
                  scaled.origin.x.isFinite, scaled.origin.y.isFinite,
                  scaled.width > 0, scaled.height > 0 else { continue }
            let clipped = scaled.intersection(canvas)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { continue }

            // Convert top-left origin rect to CoreGraphics bottom-left origin.
            let cgRect = CGRect(x: clipped.origin.x,
                                y: Double(height) - clipped.origin.y - clipped.size.height,
                                width: clipped.size.width,
                                height: clipped.size.height)
            let (r, g, b) = colorComponents(for: box.severity)

            context.saveGState()
            context.setFillColor(red: r, green: g, blue: b, alpha: 0.14)
            context.fill(cgRect)
            context.setStrokeColor(red: r, green: g, blue: b, alpha: 0.95)
            context.setLineWidth(2)
            context.stroke(cgRect.insetBy(dx: 1, dy: 1))
            drawBadge("#\(box.index)", font: font, color: (r, g, b),
                      near: cgRect, canvasWidth: Double(width), canvasHeight: Double(height), in: context)
            context.restoreGState()
            annotated.append(box.index)
        }

        guard let output = context.makeImage() else { return nil }
        return AnnotatedScreenshot(image: output, annotatedIndices: annotated, rectScaleApplied: scaleApplied)
    }

    public static func annotatePoint(_ image: CGImage, pointSize: CGSize, point: CGPoint) -> CGImage? {
        let width = Int(pointSize.width.rounded())
        let height = Int(pointSize.height.rounded())
        guard width > 0, height > 0,
              let context = makeContext(width: width, height: height) else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.draw(image, in: canvas)

        let cx = min(max(point.x, 0), Double(width))
        let cy = Double(height) - min(max(point.y, 0), Double(height))
        let radius: Double = 14
        let arm: Double = 20

        context.saveGState()
        // White outer halo for visibility over dark and light backgrounds.
        context.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.95)
        context.setLineWidth(4)
        strokeCrosshair(cx: cx, cy: cy, radius: radius, arm: arm, in: context)
        // High-contrast crimson inner reticle.
        context.setStrokeColor(red: 0.94, green: 0.16, blue: 0.22, alpha: 1.0)
        context.setLineWidth(2)
        strokeCrosshair(cx: cx, cy: cy, radius: radius, arm: arm, in: context)
        context.setFillColor(red: 0.94, green: 0.16, blue: 0.22, alpha: 1.0)
        context.fillEllipse(in: CGRect(x: cx - 3, y: cy - 3, width: 6, height: 6))
        context.restoreGState()
        return context.makeImage()
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func strokeCrosshair(cx: Double, cy: Double, radius: Double, arm: Double, in context: CGContext) {
        context.strokeEllipse(in: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))
        context.move(to: CGPoint(x: cx - arm, y: cy))
        context.addLine(to: CGPoint(x: cx - 5, y: cy))
        context.move(to: CGPoint(x: cx + 5, y: cy))
        context.addLine(to: CGPoint(x: cx + arm, y: cy))
        context.move(to: CGPoint(x: cx, y: cy - arm))
        context.addLine(to: CGPoint(x: cx, y: cy - 5))
        context.move(to: CGPoint(x: cx, y: cy + 5))
        context.addLine(to: CGPoint(x: cx, y: cy + arm))
        context.strokePath()
    }

    private static func rectScale(for boxes: [AccessibilityAnnotatedBox], width: Double, height: Double, pointScale: Double) -> Double {
        guard pointScale > 1 else { return 1 }
        let finite = boxes.map(\.frame).filter {
            $0.origin.x.isFinite && $0.origin.y.isFinite && $0.size.width.isFinite && $0.size.height.isFinite
        }
        guard !finite.isEmpty else { return 1 }
        let exceedsPoints = finite.contains { $0.maxX > width * 1.15 || $0.maxY > height * 1.15 }
        guard exceedsPoints else { return 1 }
        let fitsWhenScaled = finite.allSatisfy {
            $0.maxX / pointScale <= width * 1.15 && $0.maxY / pointScale <= height * 1.15
        }
        return fitsWhenScaled ? (1.0 / pointScale) : 1.0
    }

    private static func colorComponents(for severity: String) -> (Double, Double, Double) {
        switch severity {
        case "warning": (0.95, 0.56, 0.08)
        case "info": (0.14, 0.52, 0.94)
        default: (0.92, 0.16, 0.18)
        }
    }

    private static func drawBadge(_ text: String, font: CTFont, color: (Double, Double, Double),
                                  near cgRect: CGRect, canvasWidth: Double, canvasHeight: Double,
                                  in context: CGContext) {
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1),
        ]
        guard let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary) else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textWidth = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        let padX: Double = 4
        let badgeW = max(18, ceil(textWidth) + padX * 2)
        let badgeH: Double = 16
        let bx = min(max(cgRect.minX, 0), max(0, canvasWidth - badgeW))
        let preferredY = cgRect.maxY
        let by = preferredY + badgeH <= canvasHeight ? preferredY : max(0, min(cgRect.maxY - badgeH, canvasHeight - badgeH))

        let badgeRect = CGRect(x: bx, y: by, width: badgeW, height: badgeH)
        context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 0.95)
        context.fill(badgeRect)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: bx + (badgeW - textWidth) / 2,
                                       y: by + (badgeH - ascent + descent) / 2)
        CTLineDraw(line, context)
    }
}
