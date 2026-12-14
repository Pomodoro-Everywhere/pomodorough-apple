import SwiftUI
import Testing
@testable import Pomodorough

// Pins R56-AP04: sheets and full-screen views rendered over the always-navy
// RailwayBackdrop must enforce `.environment(\.colorScheme, .dark)` outside
// any NavigationStack so Light Mode never draws black-on-navy navigation
// titles (~1.3:1) or light-surface `.bordered` controls on dark cards.
@Suite("R56-AP04 HistoryResolutionView contrast")
struct R56AP04HistoryResolutionContrastTests {
    private typealias RGB = (red: Double, green: Double, blue: Double)

    private func ratio(_ label: RGB, on fill: RGB) -> Double {
        let labelLuminance = PomodoroughTheme.relativeLuminance(
            red: label.red, green: label.green, blue: label.blue
        )
        let fillLuminance = PomodoroughTheme.relativeLuminance(
            red: fill.red, green: fill.green, blue: fill.blue
        )
        return PomodoroughTheme.contrastRatio(
            lighter: max(labelLuminance, fillLuminance),
            darker: min(labelLuminance, fillLuminance)
        )
    }

    @Test func lightModeBlackTitleOnRailwayBackdropIsBaselineFailure() {
        let black: RGB = (red: 0, green: 0, blue: 0)
        let deepRatio = ratio(black, on: PomodoroughTheme.platformDeepSRGB)
        let platformRatio = ratio(black, on: PomodoroughTheme.platformSRGB)
        #expect(deepRatio < 4.5)
        #expect(platformRatio < 4.5)
        #expect(deepRatio < 1.5)
    }

    @Test func darkModeLightTitleOnRailwayBackdropClearsAA() {
        let white: RGB = (red: 1, green: 1, blue: 1)
        for fill in [PomodoroughTheme.platformDeepSRGB, PomodoroughTheme.platformSRGB] {
            #expect(ratio(white, on: fill) >= 4.5)
            #expect(ratio(PomodoroughTheme.porcelainSRGB, on: fill) >= 4.5)
        }
    }

    @Test @MainActor func signalTintNeedsDarkSchemeOnPlatformCards() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        let lightTint = PomodoroughTheme.signalText.resolve(in: light)
        let darkTint = PomodoroughTheme.signalText.resolve(in: dark)
        let lightRGB: RGB = (Double(lightTint.red), Double(lightTint.green), Double(lightTint.blue))
        let darkRGB: RGB = (Double(darkTint.red), Double(darkTint.green), Double(darkTint.blue))
        #expect(ratio(lightRGB, on: PomodoroughTheme.platformSRGB) < 4.5)
        #expect(ratio(darkRGB, on: PomodoroughTheme.platformSRGB) >= 4.5)
        #expect(ratio(darkRGB, on: PomodoroughTheme.platformDeepSRGB) >= 4.5)
    }

    @Test @MainActor func historyResolutionEnforcesDarkSchemeOutsideNavigationStack() {
        let view = HistoryResolutionView(model: AppModel.preview(.resolving))
        #expect(Self.writesColorScheme(.dark, outsideNavigationStack: true, in: view.body))
        #expect(!Self.writesColorScheme(.light, outsideNavigationStack: true, in: view.body))
    }

    @Test @MainActor func permissionIntroductionEnforcesDarkSchemeOverRailwayBackdrop() {
        let view = PermissionIntroductionView(model: AppModel.preview(.local))
        #expect(Self.writesColorScheme(.dark, outsideNavigationStack: false, in: view.body))
    }

#if os(iOS)
    @Test @MainActor func joinIrohRoomEnforcesDarkSchemeOutsideNavigationStack() {
        let view = JoinIrohRoomView(model: AppModel.preview(.local))
        #expect(Self.writesColorScheme(.dark, outsideNavigationStack: true, in: view.body))
    }
#endif

    @Test @MainActor func colorSchemePinRejectsMissingLightOrInnerSchemeOverrides() {
        let plain = NavigationStack { Text("Choose synchronized state") }
        let light = NavigationStack { Text("Choose synchronized state") }
            .environment(\.colorScheme, .light)
        let innerOnly = NavigationStack {
            Text("Choose synchronized state").environment(\.colorScheme, .dark)
        }
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: true, in: plain))
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: true, in: light))
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: true, in: innerOnly))
    }

    @Test @MainActor func writesColorSchemeTerminatesOnCyclicReference() {
        let cycle = CyclicModifierPayload()
        cycle.peer = cycle
        defer { cycle.peer = nil }
        let plain = Text("Choose synchronized state")
            .modifier(CyclicPayloadModifier(payload: cycle))
        let dark = plain.environment(\.colorScheme, .dark)
        #expect(!Self.writesColorScheme(.light, outsideNavigationStack: true, in: plain))
        #expect(Self.writesColorScheme(.dark, outsideNavigationStack: true, in: dark))
    }

    private static func writesColorScheme(
        _ expected: ColorScheme,
        outsideNavigationStack: Bool,
        in root: Any
    ) -> Bool {
        var visited = ViewMirrorVisited()
        var stack: [Any] = [root]
        while let current = stack.popLast() {
            if matchesColorSchemeModifier(current, expected: expected) {
                return true
            }
            if outsideNavigationStack && isNavigationStack(current) {
                continue
            }
            guard visited.shouldDescend(into: current) else {
                continue
            }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return false
    }

    private static func matchesColorSchemeModifier(
        _ value: Any,
        expected: ColorScheme
    ) -> Bool {
        var keyPathMatched = false
        var valueMatched = false
        for child in Mirror(reflecting: value).children {
            if let keyPath = child.value as? WritableKeyPath<EnvironmentValues, ColorScheme>,
               keyPath == \EnvironmentValues.colorScheme {
                keyPathMatched = true
            } else if let scheme = child.value as? ColorScheme, scheme == expected {
                valueMatched = true
            }
        }
        return keyPathMatched && valueMatched
    }

    private static func isNavigationStack(_ value: Any) -> Bool {
        String(describing: type(of: value)).hasPrefix("NavigationStack<")
    }
}

private final class CyclicModifierPayload {
    var peer: CyclicModifierPayload?
}

private struct CyclicPayloadModifier: ViewModifier {
    let payload: CyclicModifierPayload

    func body(content: Content) -> some View {
        content
    }
}
