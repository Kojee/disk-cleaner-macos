import DiskCleanerKit
import SwiftUI

enum Palette {
    static let background = Color(red: 0.110, green: 0.114, blue: 0.125)
    static let panel = Color(red: 0.152, green: 0.158, blue: 0.174)
    static let raised = Color(red: 0.210, green: 0.218, blue: 0.240)
    static let line = Color.white.opacity(0.08)
    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.58)
    static let textTertiary = Color.white.opacity(0.36)
    static let accent = Color(red: 0.45, green: 0.62, blue: 1.0)
    static let danger = Color(red: 1.0, green: 0.42, blue: 0.40)
    static let agent = Color(red: 0.84, green: 0.56, blue: 0.40)

    /// Blue at twelve o'clock, then violet, red, orange and yellow round to green.
    static func hue(at fraction: Double) -> Double {
        (0.57 + 0.86 * fraction).truncatingRemainder(dividingBy: 1)
    }

    /// Folders take their hue from where they sit on the wheel, so neighbours shade into
    /// each other and a slice keeps its colour family down through the rings.
    /// Files are grey, and the "small items" remainder is a darker grey.
    static func slice(_ s: SunburstSegment, highlighted: Bool = false) -> Color {
        if s.isAggregate {
            return Color(white: highlighted ? 0.44 : 0.30)
        }
        if !s.isDirectory {
            let white = max(0.56 - Double(s.depth - 1) * 0.025, 0.42)
            return Color(white: highlighted ? white + 0.18 : white)
        }
        let mid = (s.start + s.end) / 2
        let hue = Self.hue(at: mid)
        let saturation = max(0.60 - Double(s.depth - 1) * 0.055, 0.30)
        return Color(hue: hue, saturation: highlighted ? saturation * 0.55 : saturation, brightness: highlighted ? 1.0 : 0.95)
    }
}

/// Where the rings are. Shared by drawing and hit-testing so they cannot disagree.
struct SunburstGeometry {
    static let maxDepth = 6
    /// Inner rings are thicker than outer ones.
    private static let weights: [CGFloat] = [1.0, 0.9, 0.8, 0.7, 0.62, 0.55]

    let center: CGPoint
    /// `radii[0]` is the hole in the middle; `radii[d]` is the outer edge of ring `d`.
    let radii: [CGFloat]

    init(size: CGSize) {
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        let outer = max(min(size.width, size.height) / 2 - 18, 40)
        let hole = outer * 0.2
        let total = Self.weights.reduce(0, +)
        var list = [hole]
        var r = hole
        for w in Self.weights {
            r += (outer - hole) * w / total
            list.append(r)
        }
        radii = list
    }

    /// Fraction of the circle, clockwise from twelve o'clock, to an angle in radians.
    static func angle(_ fraction: Double) -> Angle {
        .radians(fraction * 2 * .pi - .pi / 2)
    }

    func path(for s: SunburstSegment) -> Path {
        let inner = radii[s.depth - 1], outer = radii[s.depth]
        var path = Path()
        // Slightly inset, so neighbouring slices are separated by a hairline of background.
        let a0 = Self.angle(s.start), a1 = Self.angle(s.end)
        path.addArc(center: center, radius: outer - 0.5, startAngle: a0, endAngle: a1, clockwise: false)
        path.addArc(center: center, radius: inner + 0.5, startAngle: a1, endAngle: a0, clockwise: true)
        path.closeSubpath()
        return path
    }

    /// The ring under a point (0 for the hole) and its position round the circle.
    func locate(_ point: CGPoint) -> (ring: Int, fraction: Double)? {
        let dx = point.x - center.x, dy = point.y - center.y
        let r = hypot(dx, dy)
        guard let ring = radii.firstIndex(where: { r <= $0 }) else { return nil }
        var fraction = (Double(atan2(dy, dx)) + .pi / 2) / (2 * .pi)
        if fraction < 0 { fraction += 1 }
        return (ring, fraction)
    }
}

struct Dot: View {
    var color: Color
    var size: CGFloat = 9

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}
