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

#if os(macOS)
/// Keeps `ticket` yellow fill and `platformDeep` label high-contrast on macOS
/// even when the window is inactive in Break Night Mode (`.borderedProminent`
/// and `.glassProminent` desaturate their tint to dark grey while inactive).
struct MacOSPrimaryActionButtonStyle: ButtonStyle {
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let opacity = Self.fillOpacity(
            isEnabled: isEnabled,
            isPressed: configuration.isPressed,
            isInactiveWindow: controlActiveState == .inactive
        )
        configuration.label
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .foregroundStyle(PrimaryActionStyle.label)
            .background(PrimaryActionStyle.fill.opacity(opacity), in: .capsule)
            .contentShape(.capsule)
    }

    static func fillOpacity(isEnabled: Bool, isPressed: Bool, isInactiveWindow: Bool) -> Double {
        if !isEnabled { return 0.55 }
        if isPressed { return 0.85 }
        if isInactiveWindow { return 0.88 }
        return 1.0
    }
}
#endif

extension View {
    /// The bordered prominent primary action in `PrimaryActionStyle` colours.
    @ViewBuilder
    func primaryActionButtonStyle() -> some View {
#if os(macOS)
        buttonStyle(MacOSPrimaryActionButtonStyle())
#else
        buttonStyle(.borderedProminent)
            .tint(PrimaryActionStyle.fill)
            .foregroundStyle(PrimaryActionStyle.label)
#endif
    }
}
