import SwiftUI

struct RouteClockMark: View {
    @ScaledMetric(relativeTo: .body) private var regularDiameter: CGFloat = 88
    @ScaledMetric(relativeTo: .body) private var compactDiameter: CGFloat = 44

    /// Base diameters before Dynamic Type scaling; kept static so layout
    /// pins can verify the compact/regular pair without rendering.
    static let regularBaseDiameter: CGFloat = 88
    static let compactBaseDiameter: CGFloat = 44

    /// Outer ring width stays ~4.5% of the diameter at any scale, matching
    /// the shipped 4pt at 88 and 2pt at 44.
    static func outerLineWidth(forDiameter diameter: CGFloat) -> CGFloat {
        diameter * 0.045
    }

    /// Inner ring width stays ~9% of the diameter, matching the shipped
    /// 8pt at 88 and 4pt at 44.
    static func innerLineWidth(forDiameter diameter: CGFloat) -> CGFloat {
        diameter * 0.09
    }

    /// Inner ring inset stays ~9% of the diameter, matching the shipped
    /// 8pt at 88 and 4pt at 44.
    static func ringPadding(forDiameter diameter: CGFloat) -> CGFloat {
        diameter * 0.09
    }

    var compact = false

    private var diameter: CGFloat {
        compact ? compactDiameter : regularDiameter
    }

    var body: some View {
        let diameter = diameter
        ZStack {
            Circle().fill(PomodoroughTheme.ticket)
            Circle().stroke(PomodoroughTheme.porcelain, lineWidth: Self.outerLineWidth(forDiameter: diameter))
            Circle().stroke(PomodoroughTheme.platform, lineWidth: Self.innerLineWidth(forDiameter: diameter))
                .padding(Self.ringPadding(forDiameter: diameter))
            RouteMonogram()
                .fill(PomodoroughTheme.platform, style: FillStyle(eoFill: true))
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}

/// Match the web mark's optical center without relying on font side bearings.
private struct RouteMonogram: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        var path = Path()
        path.move(to: point(0.34, 0.76))
        path.addLine(to: point(0.34, 0.28))
        path.addLine(to: point(0.54, 0.28))
        path.addCurve(to: point(0.54, 0.60), control1: point(0.77, 0.28), control2: point(0.77, 0.60))
        path.addLine(to: point(0.47, 0.60))
        path.addLine(to: point(0.47, 0.76))
        path.closeSubpath()
        path.move(to: point(0.47, 0.39))
        path.addLine(to: point(0.47, 0.49))
        path.addLine(to: point(0.53, 0.49))
        path.addCurve(to: point(0.53, 0.39), control1: point(0.61, 0.49), control2: point(0.61, 0.39))
        path.closeSubpath()
        return path
    }
}

#if DEBUG
#Preview {
    RouteClockMark()
        .padding()
}
#endif
