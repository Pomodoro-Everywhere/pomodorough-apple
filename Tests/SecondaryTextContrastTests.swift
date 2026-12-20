import SwiftUI
import Testing
@testable import Pomodorough

// Pins the IOS27-08 decision: secondary text uses an opaque, appearance-
// pinned grey instead of the translucent system `.secondary`, which
// measured 2.27:1 to 4.0:1 on the app's cards and backdrops.
@Suite("Secondary text contrast")
struct SecondaryTextContrastTests {
    typealias RGB = (red: Double, green: Double, blue: Double)

    private static func rgb(_ red: Double, _ green: Double, _ blue: Double) -> RGB {
        (red: red / 255, green: green / 255, blue: blue / 255)
    }

    /// Light fills: white card, grouped grey, porcelain field, sky
    /// backdrop, and the mint backdrop under the 20% signal band.
    static let lightFills: [RGB] = [
        rgb(255, 255, 255), rgb(242, 242, 247), PomodoroughTheme.porcelainSRGB,
        PomodoroughTheme.skySRGB, rgb(198, 198, 185),
    ]

    /// Dark fills: black card, grouped cells, night surface, and the night
    /// surface under the 14% signal band.
    static let darkFills: [RGB] = [
        rgb(0, 0, 0), rgb(28, 28, 30), rgb(44, 44, 46), rgb(23, 36, 48), rgb(56, 44, 52),
    ]

    private func ratio(_ label: RGB, _ fill: RGB) -> Double {
        let labelLuminance = PomodoroughTheme.relativeLuminance(red: label.red, green: label.green, blue: label.blue)
        let fillLuminance = PomodoroughTheme.relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue)
        return PomodoroughTheme.contrastRatio(
            lighter: max(labelLuminance, fillLuminance),
            darker: min(labelLuminance, fillLuminance)
        )
    }

    @Test func systemSecondaryOnWhiteIsBaselineFailure() {
        // `.secondary` (60, 60, 67) at 60% over white composites to
        // (138, 138, 143), the 3.44:1 grey the audit measured.
        let composite = Self.rgb(138, 138, 143)
        #expect(abs(ratio(composite, Self.rgb(255, 255, 255)) - 3.44) < 0.05)
    }

    @Test func secondaryTextClearsAAOnEveryLightFill() {
        let text = PomodoroughTheme.secondaryTextSRGB(for: .light)
        for fill in Self.lightFills {
            #expect(ratio(text, fill) >= 4.5, "light fill \(fill)")
        }
        #expect(abs(ratio(text, Self.rgb(255, 255, 255)) - 9.10) < 0.05)
    }

    @Test func secondaryTextClearsAAOnEveryDarkFill() {
        let text = PomodoroughTheme.secondaryTextSRGB(for: .dark)
        for fill in Self.darkFills {
            #expect(ratio(text, fill) >= 4.5, "dark fill \(fill)")
        }
        #expect(abs(ratio(text, Self.rgb(44, 44, 46)) - 5.89) < 0.05)
    }

    @Test @MainActor func dynamicColorResolvesToPinnedValues() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        let resolvedLight = PomodoroughTheme.secondaryText.resolve(in: light)
        let resolvedDark = PomodoroughTheme.secondaryText.resolve(in: dark)
        #expect(abs(Double(resolvedLight.red) - PomodoroughTheme.secondaryTextLightSRGB.red) < 0.01)
        #expect(abs(Double(resolvedLight.blue) - PomodoroughTheme.secondaryTextLightSRGB.blue) < 0.01)
        #expect(abs(Double(resolvedDark.red) - PomodoroughTheme.secondaryTextDarkSRGB.red) < 0.01)
        #expect(abs(Double(resolvedDark.blue) - PomodoroughTheme.secondaryTextDarkSRGB.blue) < 0.01)
    }
}

// Pins R56-AP11: SyncToolbarStatus (and macOS AccountSyncToolbarButton) use
// adaptive `syncHealthyStatus` instead of static `platform` navy, which falls
// to ~1.0-1.5:1 on Dark Mode navigation bars and Liquid Glass.
@Suite("R56-AP11 SyncToolbarStatus contrast")
struct R56AP11SyncToolbarStatusContrastTests {
    private typealias RGB = (red: Double, green: Double, blue: Double)

    private static func rgb(_ red: Double, _ green: Double, _ blue: Double) -> RGB {
        (red: red / 255, green: green / 255, blue: blue / 255)
    }

    private static let lightToolbarFills: [RGB] = [
        rgb(255, 255, 255),
        rgb(242, 242, 247),
        PomodoroughTheme.porcelainSRGB,
        PomodoroughTheme.skySRGB,
        PomodoroughTheme.stepperLightFillSRGB,
    ]

    private static let darkToolbarFills: [RGB] = [
        rgb(0, 0, 0),
        rgb(13, 23, 34),
        rgb(23, 36, 48),
        rgb(28, 28, 30),
        rgb(44, 44, 46),
        rgb(58, 58, 60),
        PomodoroughTheme.glassSecondaryDarkFillSRGB,
    ]

    private func ratio(_ foreground: RGB, on fill: RGB) -> Double {
        let fgLum = PomodoroughTheme.relativeLuminance(
            red: foreground.red, green: foreground.green, blue: foreground.blue
        )
        let bgLum = PomodoroughTheme.relativeLuminance(
            red: fill.red, green: fill.green, blue: fill.blue
        )
        return PomodoroughTheme.contrastRatio(lighter: max(fgLum, bgLum), darker: min(fgLum, bgLum))
    }

    @MainActor
    private func resolve(_ color: Color, scheme: ColorScheme) -> RGB {
        var env = EnvironmentValues()
        env.colorScheme = scheme
        let resolved = color.resolve(in: env)
        return (red: Double(resolved.red), green: Double(resolved.green), blue: Double(resolved.blue))
    }

    private func expectClose(_ actual: RGB, _ expected: RGB) {
        #expect(abs(actual.red - expected.red) < 0.01)
        #expect(abs(actual.green - expected.green) < 0.01)
        #expect(abs(actual.blue - expected.blue) < 0.01)
    }

    private static func firstColor(in root: Any) -> Color? {
        var visited = ViewMirrorVisited()
        var stack: [Any] = [root]
        while let current = stack.popLast() {
            if let color = current as? Color { return color }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return nil
    }

    @Test func staticPlatformNavyOnDarkToolbarIsBaselineFailure() {
        for fill in Self.darkToolbarFills {
            let contrast = ratio(PomodoroughTheme.platformSRGB, on: fill)
            #expect(contrast < 3.0)
            #expect(contrast < 1.6)
        }
    }

    @Test func syncHealthyStatusSRGBClearsAAInBothAppearances() {
        let light = PomodoroughTheme.syncHealthyStatusSRGB(for: .light)
        let dark = PomodoroughTheme.syncHealthyStatusSRGB(for: .dark)
        #expect(light == PomodoroughTheme.platformSRGB)
        #expect(dark == PomodoroughTheme.skySRGB)
        for fill in Self.lightToolbarFills {
            #expect(ratio(light, on: fill) >= 4.5)
        }
        for fill in Self.darkToolbarFills {
            #expect(ratio(dark, on: fill) >= 4.5)
        }
    }

    @Test @MainActor func syncToolbarStatusHealthyIconResolvesAdaptiveColorAndClearsAA() throws {
        let view = SyncToolbarStatus(model: AppModel.preview(.signedIn))
        let bodyColor = try #require(Self.firstColor(in: view.body))
        for color in [view.statusIconColor, bodyColor] {
            let lightRGB = resolve(color, scheme: .light)
            let darkRGB = resolve(color, scheme: .dark)
            expectClose(lightRGB, PomodoroughTheme.platformSRGB)
            expectClose(darkRGB, PomodoroughTheme.skySRGB)
            #expect(abs(darkRGB.red - lightRGB.red) > 0.5)
            for fill in Self.lightToolbarFills {
                #expect(ratio(lightRGB, on: fill) >= 4.5)
            }
            for fill in Self.darkToolbarFills {
                #expect(ratio(darkRGB, on: fill) >= 4.5)
            }
        }
    }

    @Test @MainActor func syncToolbarStatusUnhealthyIconResolvesAdaptiveSignalText() {
        let view = SyncToolbarStatus(model: AppModel.preview(.resolving))
        let lightRGB = resolve(view.statusIconColor, scheme: .light)
        let darkRGB = resolve(view.statusIconColor, scheme: .dark)
        expectClose(lightRGB, PomodoroughTheme.signalTextLightRGB)
        expectClose(darkRGB, PomodoroughTheme.signalSRGB)
        for fill in Self.lightToolbarFills {
            #expect(ratio(lightRGB, on: fill) >= 4.5)
        }
        for fill in Self.darkToolbarFills {
            #expect(ratio(darkRGB, on: fill) >= 3.0)
        }
    }

    @Test @MainActor func syncToolbarStatusKeepsStableIdentityAndBlocksBarAnimation() {
        let view = SyncToolbarStatus(model: AppModel.preview(.signedIn))
        let bodyType = String(reflecting: type(of: view.body))
        #expect(!bodyType.contains("StateChangeAnimation"))
        #expect(!bodyType.contains("_ConditionalContent"))
        #expect(bodyType.contains("_TransactionModifier"))
    }

#if os(macOS)
    @Test @MainActor func macAccountSyncToolbarHealthyCheckmarkResolvesAdaptiveColor() throws {
        let view = AccountSyncToolbarButton(
            model: AppModel.preview(.signedIn),
            showsAccount: .constant(false)
        )
        let bodyColor = try #require(Self.firstColor(in: view.body))
        for color in [view.statusColor, bodyColor] {
            let lightRGB = resolve(color, scheme: .light)
            let darkRGB = resolve(color, scheme: .dark)
            expectClose(lightRGB, PomodoroughTheme.platformSRGB)
            expectClose(darkRGB, PomodoroughTheme.skySRGB)
            for fill in Self.lightToolbarFills {
                #expect(ratio(lightRGB, on: fill) >= 4.5)
            }
            for fill in Self.darkToolbarFills {
                #expect(ratio(darkRGB, on: fill) >= 4.5)
            }
        }
    }
#endif
}
