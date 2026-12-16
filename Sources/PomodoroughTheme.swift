import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum PomodoroughTheme {
    // sRGB components double as the contrast-audit source, so the
    // shipped Colors below cannot drift from the pinned values.
    static let platformSRGB = (red: 20.0 / 255, green: 44.0 / 255, blue: 92.0 / 255)
    static let platformDeepSRGB = (red: 12.0 / 255, green: 27.0 / 255, blue: 57.0 / 255)
    static let porcelainSRGB = (red: 247.0 / 255, green: 248.0 / 255, blue: 242.0 / 255)
    static let steelSRGB = (red: 143.0 / 255, green: 168.0 / 255, blue: 184.0 / 255)
    static let dangerSRGB = (red: 195.0 / 255, green: 61.0 / 255, blue: 56.0 / 255)
    static let platform = Color(red: platformSRGB.red, green: platformSRGB.green, blue: platformSRGB.blue)
    static let platformDeep = Color(red: platformDeepSRGB.red, green: platformDeepSRGB.green, blue: platformDeepSRGB.blue)
    static let signalSRGB = (red: 255.0 / 255, green: 96.0 / 255, blue: 79.0 / 255)
    static let mintSRGB = (red: 168.0 / 255, green: 217.0 / 255, blue: 203.0 / 255)
    static let ticketSRGB = (red: 245.0 / 255, green: 208.0 / 255, blue: 91.0 / 255)
    static let signal = Color(red: signalSRGB.red, green: signalSRGB.green, blue: signalSRGB.blue)
    static let ticket = Color(red: ticketSRGB.red, green: ticketSRGB.green, blue: ticketSRGB.blue)
    static let skySRGB = (red: 220.0 / 255, green: 234.0 / 255, blue: 241.0 / 255)
    static let sky = Color(red: skySRGB.red, green: skySRGB.green, blue: skySRGB.blue)
    static let porcelain = Color(red: porcelainSRGB.red, green: porcelainSRGB.green, blue: porcelainSRGB.blue)
    static let track = Color(red: 17 / 255, green: 25 / 255, blue: 35 / 255)
    static let steel = Color(red: steelSRGB.red, green: steelSRGB.green, blue: steelSRGB.blue)
    static let mint = Color(red: mintSRGB.red, green: mintSRGB.green, blue: mintSRGB.blue)
    static let danger = Color(red: dangerSRGB.red, green: dangerSRGB.green, blue: dangerSRGB.blue)
    static let night = Color(red: 13 / 255, green: 23 / 255, blue: 34 / 255)
    static let nightSurface = Color(red: 23 / 255, green: 36 / 255, blue: 48 / 255)

    /// Ring and primary-button accent per phase: focus keeps signal red,
    /// short break goes mint, long break goes ticket gold. Nothing stays
    /// red across phases.
    static func accent(for phase: TimerPhase) -> Color {
        switch phase {
        case .focus: signal
        case .shortBreak: mint
        case .longBreak: ticket
        }
    }

    /// Appearance bucket for scheme-dependent foreground choices. Foundation
    /// only, so unit tests can pin contrast without importing SwiftUI.
    enum Appearance {
        case light
        case dark
    }

    /// sRGB components of the per-phase prominent tint, sourced from the
    /// same tuples as the shipped Colors so the AP116 contrast pins audit
    /// the values on screen.
    static func accentSRGB(for phase: TimerPhase) -> (red: Double, green: Double, blue: Double) {
        switch phase {
        case .focus: signalSRGB
        case .shortBreak: mintSRGB
        case .longBreak: ticketSRGB
        }
    }

    /// Prominent-button label sRGB (AP116): black in both appearances. White
    /// reaches only ~2.9:1 on signal red and ~1.5-1.6:1 on mint/ticket in
    /// dark mode; black clears WCAG AA 4.5:1 on all three tints in both
    /// schemes (signal 7.0, mint 13.5, ticket 14.1).
    static func prominentLabelSRGB(for appearance: Appearance) -> (red: Double, green: Double, blue: Double) {
        switch appearance {
        case .light, .dark: (red: 0, green: 0, blue: 0)
        }
    }

    /// Task composer Add label (R49-U02): derived from the actual signal
    /// fill, not the scheme alone. Black clears AA at ~7.0:1; white is the
    /// 2.98:1 baseline failure. Matches the prominent timer foreground.
    static func taskComposerLabelSRGB() -> (red: Double, green: Double, blue: Double) {
        secondaryLabelSRGB(forFill: signalSRGB)
    }

    static let taskComposerLabel: Color = {
        let label = taskComposerLabelSRGB()
        return Color(red: label.red, green: label.green, blue: label.blue)
    }()

    /// Effective secondary fills (R48-AP08). The pre-iOS-26 fallback fill
    /// is opaque sky, identical in both appearances. The iOS-26 glass
    /// secondary tints porcelain at 16% over the card backdrop: night
    /// surface in dark, porcelain in light. Composites below are the exact
    /// `backdrop * 0.84 + porcelain * 0.16` mixes so the audit pins the
    /// values the label choice is made against.
    static let glassSecondaryDarkFillSRGB = (
        red: (23.0 * 0.84 + 247.0 * 0.16) / 255,
        green: (36.0 * 0.84 + 248.0 * 0.16) / 255,
        blue: (48.0 * 0.84 + 242.0 * 0.16) / 255
    )
    static let glassSecondaryLightFillSRGB = (
        red: 247.0 / 255, green: 248.0 / 255, blue: 242.0 / 255
    )

    /// Label with the higher WCAG contrast against the given fill.
    /// Black wins on sky (~17.1 vs ~1.23) and on the light glass
    /// composite (~19.7 vs ~1.07); white wins on the dark glass
    /// composite (~9.7 vs ~2.2). Margins clear AA 4.5:1 in both
    /// appearances and leave headroom for Increase Contrast shifts.
    static func secondaryLabelSRGB(
        forFill fill: (red: Double, green: Double, blue: Double)
    ) -> (red: Double, green: Double, blue: Double) {
        let fillLuminance = relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue)
        let whiteLuminance = 1.0
        let blackLuminance = 0.0
        let whiteRatio = contrastRatio(
            lighter: max(whiteLuminance, fillLuminance),
            darker: min(whiteLuminance, fillLuminance)
        )
        let blackRatio = contrastRatio(
            lighter: max(blackLuminance, fillLuminance),
            darker: min(blackLuminance, fillLuminance)
        )
        if blackRatio >= whiteRatio {
            return (red: 0, green: 0, blue: 0)
        }
        return (red: 1, green: 1, blue: 1)
    }

    /// Fallback secondary label, chosen from the actual sky fill, not the
    /// scheme alone: black in both appearances. White on sky is the
    /// 1.23:1 baseline failure in iOS 18 dark mode.
    static func secondaryFallbackLabelSRGB(
        for appearance: Appearance
    ) -> (red: Double, green: Double, blue: Double) {
        switch appearance {
        case .light, .dark: secondaryLabelSRGB(forFill: skySRGB)
        }
    }

    /// Glass secondary label, chosen from the actual composite fill per
    /// appearance: white in dark, black in light.
    static func glassSecondaryLabelSRGB(
        for appearance: Appearance
    ) -> (red: Double, green: Double, blue: Double) {
        switch appearance {
        case .light: secondaryLabelSRGB(forFill: glassSecondaryLightFillSRGB)
        case .dark: secondaryLabelSRGB(forFill: glassSecondaryDarkFillSRGB)
        }
    }

    /// sRGB components of the darkened signal red used for small text on light
    /// surfaces. Kept separate so the vivid accent stays for decoration only.
    static let signalTextLightRGB = (red: 172.0 / 255, green: 32.0 / 255, blue: 28.0 / 255)

    /// Small signal text follows its actual fill. Keep the vivid accent when
    /// it clears AA, otherwise use darkened signal or a readable neutral.
    static func signalTextSRGB(
        onFill fill: (red: Double, green: Double, blue: Double)
    ) -> (red: Double, green: Double, blue: Double) {
        let fillLuminance = relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue)
        for foreground in [signalSRGB, signalTextLightRGB] {
            let foregroundLuminance = relativeLuminance(
                red: foreground.red, green: foreground.green, blue: foreground.blue
            )
            if contrastRatio(lighter: max(fillLuminance, foregroundLuminance),
                             darker: min(fillLuminance, foregroundLuminance)) >= 4.5 {
                return foreground
            }
        }
        return secondaryLabelSRGB(forFill: fill)
    }

    static let signalTextOnSky: Color = signalText(onFill: skySRGB)

    static func signalText(onFill fill: (red: Double, green: Double, blue: Double)) -> Color {
        let foreground = signalTextSRGB(onFill: fill)
        return Color(red: foreground.red, green: foreground.green, blue: foreground.blue)
    }

    /// Small-text foreground and the app-wide tint: darkened signal on light
    /// appearances, vivid signal on dark appearances.
    static let signalText: Color = {
#if os(iOS)
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(signal)
                : UIColor(
                    red: signalTextLightRGB.red,
                    green: signalTextLightRGB.green,
                    blue: signalTextLightRGB.blue,
                    alpha: 1
                )
        })
#elseif os(macOS)
        Color(NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(signal)
                : NSColor(
                    srgbRed: signalTextLightRGB.red,
                    green: signalTextLightRGB.green,
                    blue: signalTextLightRGB.blue,
                    alpha: 1
                )
        })
#endif
    }()

    /// Healthy sync toolbar checkmark (R56-AP11): railway navy on light
    /// toolbars, pale sky on dark toolbars and Liquid Glass. Static
    /// `platform` navy drops to ~1.0-1.5:1 in Dark Mode.
    static func syncHealthyStatusSRGB(
        for appearance: Appearance
    ) -> (red: Double, green: Double, blue: Double) {
        switch appearance {
        case .light: platformSRGB
        case .dark: skySRGB
        }
    }

    /// Adaptive healthy sync toolbar foreground matching `syncHealthyStatusSRGB(for:)`.
    static let syncHealthyStatus: Color = {
#if os(iOS)
        Color(UIColor { traits in
            let appearance: Appearance = traits.userInterfaceStyle == .dark ? .dark : .light
            let tint = syncHealthyStatusSRGB(for: appearance)
            return UIColor(red: tint.red, green: tint.green, blue: tint.blue, alpha: 1)
        })
#elseif os(macOS)
        Color(NSColor(name: nil) { appearance in
            let resolved: Appearance =
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
            let tint = syncHealthyStatusSRGB(for: resolved)
            return NSColor(srgbRed: tint.red, green: tint.green, blue: tint.blue, alpha: 1)
        })
#endif
    }()

    /// Pattern guidance fill (R50-U01): opaque system background behind
    /// the ServicePatternCard callout. White in light, black in dark.
    /// The card uses `.background` on both OS branches, so unlike the
    /// glass secondaries there is no iOS-18/iOS-26 fill divergence here.
    static func patternGuidanceFillSRGB(
        for appearance: Appearance
    ) -> (red: Double, green: Double, blue: Double) {
        switch appearance {
        case .light: (red: 1, green: 1, blue: 1)
        case .dark: (red: 0, green: 0, blue: 0)
        }
    }

    /// Pattern guidance label (R50-U01): small signal text chosen from
    /// the actual card fill. Darkened signal in light (~7.05:1 on
    /// white); vivid signal in dark (~7.04:1 on black). The old vivid
    /// on white pair is the 2.98:1 baseline failure.
    static func patternGuidanceSRGB(
        for appearance: Appearance
    ) -> (red: Double, green: Double, blue: Double) {
        signalTextSRGB(onFill: patternGuidanceFillSRGB(for: appearance))
    }

    /// WCAG relative luminance for an sRGB color with components in 0...1.
    static func relativeLuminance(red: Double, green: Double, blue: Double) -> Double {
        func linear(_ component: Double) -> Double {
            component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// WCAG contrast ratio between two relative luminances.
    static func contrastRatio(lighter: Double, darker: Double) -> Double {
        (lighter + 0.05) / (darker + 0.05)
    }
}

extension PomodoroughTheme {
    // The surfaces inherit the system appearance. Keep the fixed palette for
    // accents and artwork with their own opaque backgrounds.
    private static let daylight = Color(red: 215 / 255, green: 239 / 255, blue: 1)
    private static let haze = Color(red: 236 / 255, green: 249 / 255, blue: 1)
    static let panel = adaptive(light: daylight, dark: platform)
    static let panelEdge = adaptive(light: haze, dark: platformDeep)
    static let panelEnd = adaptive(light: daylight, dark: night)
    static let panelInset = adaptive(light: .white, dark: track)
    static let panelInk = adaptive(light: platform, dark: porcelain)
    static let panelDetail = adaptive(light: platform, dark: sky)
    static let panelAccent = adaptive(light: platform, dark: ticket)
    static let panelMuted = adaptive(light: platform, dark: steel)
    static let panelHealthy = adaptive(light: platform, dark: mint)

    private static func adaptive(light: Color, dark: Color) -> Color {
#if os(iOS)
        Color(UIColor { traits in
            UIColor(traits.userInterfaceStyle == .dark ? dark : light)
        })
#elseif os(macOS)
        Color(NSColor(name: nil) { appearance in
            NSColor(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
#endif
    }
}
