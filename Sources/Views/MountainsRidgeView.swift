import SwiftUI

struct MountainsRidgeView: View {
    let landscape: CoreLandscapeOutput
    var nowFraction: Double? = nil
    var selectedPeakIndex: Int? = nil
    var interactive = false
    var onSelectPeak: ((Int) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.breakNight) private var breakNight

    private var palette: DialTheme {
        if let breakNight { return breakNight }
        return colorScheme == .dark ? DialSpec.shortBreak : DialSpec.focus
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Canvas { context, canvasSize in
                    drawRidge(landscape.far, in: canvasSize, color: palette.peaks.color, context: &context)
                    drawRidge(landscape.near, in: canvasSize, color: palette.valley.color, context: &context)
                    if let nowFraction {
                        drawNowLine(at: nowFraction, in: canvasSize, context: &context)
                    }
                    if interactive {
                        drawSummitMarkers(in: canvasSize, context: &context)
                    }
                }
            }
            .contentShape(.rect)
            .gesture(
                SpatialTapGesture().onEnded { value in
                    guard interactive, size.width > 0 else { return }
                    let fraction = min(1, max(0, Double(value.location.x / size.width)))
                    if let index = MountainsSpans.nearestPeakIndex(atXFraction: fraction, in: landscape.peaks) {
                        onSelectPeak?(index)
                    }
                },
                isEnabled: interactive
            )
        }
        .accessibilityHidden(true)
    }

    /// Straight-line polygon filled down to the bottom edge: no smoothing, nothing added.
    static func ridgePath(points: [CoreLandscapePoint], in size: CGSize) -> Path {
        var path = Path()
        guard !points.isEmpty, size.width > 0, size.height > 0 else { return path }
        let scaled = points.map { point in
            CGPoint(
                x: CGFloat(point.x) / 10_000 * size.width,
                y: (1 - CGFloat(point.y) / 10_000) * size.height
            )
        }
        path.move(to: CGPoint(x: scaled[0].x, y: size.height))
        for point in scaled {
            path.addLine(to: point)
        }
        path.addLine(to: CGPoint(x: scaled[scaled.count - 1].x, y: size.height))
        path.closeSubpath()
        return path
    }

    private func drawRidge(
        _ points: [CoreLandscapePoint],
        in size: CGSize,
        color: Color,
        context: inout GraphicsContext
    ) {
        let path = Self.ridgePath(points: points, in: size)
        context.fill(path, with: .color(color))
    }

    private func drawNowLine(at fraction: Double, in size: CGSize, context: inout GraphicsContext) {
        let x = CGFloat(fraction) * size.width
        var line = Path()
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: size.height))
        context.stroke(line, with: .color(palette.digits.color.opacity(0.45)), lineWidth: 1.5)
    }

    private func drawSummitMarkers(in size: CGSize, context: inout GraphicsContext) {
        for (index, peak) in landscape.peaks.enumerated() {
            let cx = CGFloat(peak.x) / 10_000 * size.width
            let cy = (1 - CGFloat(peak.y) / 10_000) * size.height
            let isSelected = index == selectedPeakIndex
            let radius: CGFloat = isSelected ? 5 : 3
            let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
            let fill = isSelected ? DialSpec.brandTicket.color : palette.snow.color.opacity(0.85)
            context.fill(Path(ellipseIn: rect), with: .color(fill))
            if isSelected {
                context.stroke(Path(ellipseIn: rect), with: .color(DialSpec.brandPlatformDeep.color), lineWidth: 1.5)
            }
        }
    }
}
