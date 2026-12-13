import CoreGraphics

/// Spacing the portrait Timer card and the docked primary control share,
/// so the dock lines up with the card instead of repeating its numbers.
enum TimerPortraitSpacing {
    /// Gap between the screen edge and the card or the dock.
    static let screenMargin: CGFloat = 16
    /// Gap between the edge of the card's control panel, or of the dock,
    /// and the controls inside it.
    static let controlInset: CGFloat = 16
    /// Tighter inner card padding used alongside the compact portrait dial.
    static let compactControlInset: CGFloat = 14
    /// Gap above the bottom dock pill so scrolled card content clears its
    /// top border and rounded corners cleanly.
    static let dockTopGap: CGFloat = dockBottomGap
    /// Gap between the bottom dock and the tab bar below it.
    static let dockBottomGap: CGFloat = screenMargin / 2
}
