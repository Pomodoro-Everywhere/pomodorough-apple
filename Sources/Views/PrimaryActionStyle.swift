import SwiftUI

/// DESIGN.md §3: Start, Pause, Resume and Continue fill with `ticket`
/// yellow and carry `platformDeep` text on every platform, day and night.
/// Coral `signal` stays with the progress ring and selection accents, so a
/// coral button never competes with the ring.
enum PrimaryActionStyle {
    static let fillSpec = DialSpec.brandTicket
    static let labelSpec = DialSpec.brandPlatformDeep
    static let fill = fillSpec.color
    static let label = labelSpec.color
}

extension View {
    /// The bordered prominent primary action in `PrimaryActionStyle` colours.
    func primaryActionButtonStyle() -> some View {
        buttonStyle(.borderedProminent)
            .tint(PrimaryActionStyle.fill)
            .foregroundStyle(PrimaryActionStyle.label)
    }
}
