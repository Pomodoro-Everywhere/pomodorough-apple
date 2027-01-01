import SwiftUI

/// Keeps a screen's content off an active display division, such as the
/// fold of a half-open iPhone Duo (IOS27-22, R56-AP07). Timer splits its
/// card around the fold. Tasks, Pattern, Arrivals, Completed focus
/// breakdown, and Network have no second pane, so their content moves into
/// the reading-leading panel beside a vertical fold, or the top panel above
/// a horizontal one, and the backdrop fills the rest.
/// The panels come from the same measured geometry as the Timer
/// (`TimerHingeLayout.usablePanels`). Without an active division every
/// inset is zero and the layout is unchanged.
struct DisplayDivisionAvoidance: ViewModifier {
    private struct MeasuredHinge: Equatable {
        var hinge = TimerHingeLayout(containerSize: .zero, divisions: [])
        var globalOrigin = CGPoint.zero
    }

    @Environment(\.layoutDirection) private var layoutDirection
    @State private var measured = MeasuredHinge()

    func body(content: Content) -> some View {
        content
            // Padding, not safe-area padding: list row backgrounds extend
            // into the safe area and would still cross the fold.
            .padding(Self.contentInsets(for: measured.hinge, layoutDirection: layoutDirection))
            // Measured outside the padding, so the insets never feed back
            // into the geometry they come from.
            .onGeometryChange(for: MeasuredHinge.self) { proxy in
                MeasuredHinge(
                    hinge: TimerHingeLayout.measured(in: proxy),
                    globalOrigin: proxy.frame(in: .global).origin
                )
            } action: { next in
                measured = next
            }
            .overlay(alignment: .topLeading) { hingeTestProbe }
    }

    @ViewBuilder
    private var hingeTestProbe: some View {
        if ProcessInfo.processInfo.environment["POMODOROUGH_UI_TEST_HINGE"] == "1" {
            Text(verbatim: "AP07")
                .font(.caption2)
                .accessibilityIdentifier("AP07-divisions")
                .accessibilityValue(Text(verbatim: measured.hinge.divisions.map {
                    let frame = $0.offsetBy(dx: measured.globalOrigin.x, dy: measured.globalOrigin.y)
                    return [frame.minX, frame.minY, frame.width, frame.height]
                        .map { String(Double($0)) }.joined(separator: ",")
                }.joined(separator: "|")))
                .allowsHitTesting(false)
        }
    }

    /// Insets that confine content to one usable panel. Division frames
    /// are physical (they do not mirror in right-to-left layouts), so the
    /// physical left and right insets swap onto leading and trailing there.
    static func contentInsets(for hinge: TimerHingeLayout, layoutDirection: LayoutDirection) -> EdgeInsets {
        let panels = TimerHingeLayout.usablePanels(containerSize: hinge.containerSize, divisions: hinge.divisions)
        guard let first = panels.first, let last = panels.last, panels.count > 1 else { return EdgeInsets() }
        let isRightToLeft = layoutDirection == .rightToLeft
        let sideBySide = first.minY == last.minY
        let panel = sideBySide && isRightToLeft ? last : first
        let physicalLeft = panel.minX
        let physicalRight = hinge.containerSize.width - panel.maxX
        return EdgeInsets(
            top: panel.minY,
            leading: isRightToLeft ? physicalRight : physicalLeft,
            bottom: hinge.containerSize.height - panel.maxY,
            trailing: isRightToLeft ? physicalLeft : physicalRight
        )
    }
}

extension View {
    func avoidsDisplayDivisions() -> some View {
        modifier(DisplayDivisionAvoidance())
    }
}
