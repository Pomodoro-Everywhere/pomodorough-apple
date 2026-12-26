import SwiftUI

/// R54-AU05: at accessibility text sizes the portrait Timer card is taller
/// than the screen, and Start sat a full scroll below the countdown. The
/// screen then docks the primary control (Start, Pause or Resume) outside
/// the scrolling card, so it is visible with the countdown. The rest of the
/// card scrolls beside the dock.
struct TimerPrimaryControlDock: View {
    static let accessibilityIdentifier = "timer-primary-control-dock"

    /// The screen edge that holds the dock.
    enum Placement: Sendable {
        /// Above the tab bar. The countdown stays visible at the top.
        case bottom
        /// Beside the card. A short screen has no room for the dock under
        /// the countdown.
        case trailing
    }

    /// Share of the screen width a trailing dock takes.
    static let trailingWidthShare: CGFloat = 0.4

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.breakNight) private var breakNight

    let model: AppModel
    let placement: Placement

    /// Accessibility text sizes dock the primary control; other sizes keep
    /// it in the card. A Book fold also keeps it in the card's aside panel:
    /// a dock along a screen edge would span the fold.
    static func placement(
        usesAccessibleLayout: Bool,
        hinge: TimerHingeLayout,
        isVerticallyCompact: Bool
    ) -> Placement? {
        guard usesAccessibleLayout else { return nil }
        let foldPlacesControlsAside = TimerHingeLayout.shouldPlaceDialAsideControls(
            containerSize: hinge.containerSize,
            divisions: hinge.divisions
        )
        guard !foldPlacesControlsAside else { return nil }
        return isVerticallyCompact ? .trailing : .bottom
    }

    /// R55-AU11: a bottom dock covers the end of the visible content, so
    /// while the sync conflict banner shows, Start focus docks only if the
    /// whole banner fits above the dock at rest. A taller banner keeps Start
    /// focus in the card below it, as at the smaller text sizes, until the
    /// banner is dismissed. The heights come from the laid-out banner and
    /// dock; the screen keeps the dock's last height while it is hidden, so
    /// hiding the dock does not change the answer.
    static func placement(
        _ placement: Placement?,
        clearingBannerOfHeight bannerHeight: CGFloat?,
        dockHeight: CGFloat,
        visibleHeight: CGFloat,
        topGap: CGFloat
    ) -> Placement? {
        guard placement == .bottom, let bannerHeight else { return placement }
        return topGap + bannerHeight <= visibleHeight - dockHeight ? placement : nil
    }

    /// R56-AP16: opaque full-bleed backing behind a bottom-docked control,
    /// matching the bottom edge of `TimerBackdrop` in both appearances so
    /// scrolled card content cannot peek through the dock's outer padding,
    /// rounded corners, or behind the translucent tab bar below.
    static func backingColor(
        for colorScheme: ColorScheme,
        placement: Placement,
        night: DialTheme? = nil
    ) -> Color? {
        guard placement == .bottom else { return nil }
        return TimerBackdrop.bottomEdgeColor(for: colorScheme, night: night)
    }

    var body: some View {
        controlPill
            .padding(
                placement == .bottom ? [.horizontal] : [.trailing],
                TimerPortraitSpacing.screenMargin
            )
            .padding(.top, placement == .bottom ? TimerPortraitSpacing.dockTopGap : 0)
            .padding(.bottom, placement == .bottom ? TimerPortraitSpacing.dockBottomGap : 0)
            .frame(maxWidth: placement == .bottom ? .infinity : nil)
            .background(
                Self.backingColor(for: colorScheme, placement: placement, night: breakNight) ?? .clear,
                ignoresSafeAreaEdges: [.horizontal, .bottom]
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(Self.accessibilityIdentifier)
    }

    private var controlPill: some View {
        TimerControls(model: model, layout: .portrait, group: .primaryOnly)
            .padding(TimerPortraitSpacing.controlInset)
            .foregroundStyle(PomodoroughTheme.panelInk)
            .background(PomodoroughTheme.panelRaised, in: .rect(cornerRadius: 24))
            .overlay {
                RoundedRectangle(cornerRadius: 24)
                    .stroke(.white.opacity(0.18), lineWidth: 1)
            }
    }
}

#if DEBUG
#Preview {
    TimerPrimaryControlDock(model: AppModel.preview(.running), placement: .bottom)
        .background(TimerBackdrop())
        .environment(\.dynamicTypeSize, .accessibility5)
}
#endif
