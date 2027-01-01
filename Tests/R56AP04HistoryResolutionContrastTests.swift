import SwiftUI
import Testing
@testable import Pomodorough

// Navigation titles and controls must follow the same scheme as the adaptive backdrop.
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

    @Test @MainActor func panelsUseSkyAndNavyInLightModeAndKeepDarkColors() {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        func rgb(_ color: Color, _ environment: EnvironmentValues) -> RGB {
            let resolved = color.resolve(in: environment)
            return (Double(resolved.red), Double(resolved.green), Double(resolved.blue))
        }
        let sky = rgb(PomodoroughTheme.panel, light)
        #expect(abs(sky.red - 215.0 / 255) < 0.005)
        #expect(abs(sky.green - 239.0 / 255) < 0.005)
        #expect(abs(sky.blue - 1) < 0.005)
        for ink in [PomodoroughTheme.panelInk, PomodoroughTheme.panelDetail, PomodoroughTheme.panelAccent] {
            for fill in [PomodoroughTheme.panel, PomodoroughTheme.panelEdge, PomodoroughTheme.panelEnd] {
                #expect(ratio(rgb(ink, light), on: rgb(fill, light)) >= 4.5)
                #expect(ratio(rgb(ink, dark), on: rgb(fill, dark)) >= 4.5)
            }
        }
        // Bridging through UIColor and NSColor can change the final float bit.
        for (adaptive, original) in [(PomodoroughTheme.panel, PomodoroughTheme.platform),
                                     (PomodoroughTheme.panelEdge, PomodoroughTheme.platformDeep),
                                     (PomodoroughTheme.panelAccent, PomodoroughTheme.ticket)] {
            let actual = rgb(adaptive, dark)
            let expected = rgb(original, dark)
            #expect(abs(actual.red - expected.red) < 0.0001)
            #expect(abs(actual.green - expected.green) < 0.0001)
            #expect(abs(actual.blue - expected.blue) < 0.0001)
        }
    }

    @Test @MainActor func historyConflictPreviewUsesAdaptivePanelInkAndClearsAA() throws {
        var light = EnvironmentValues()
        light.colorScheme = .light
        var dark = EnvironmentValues()
        dark.colorScheme = .dark
        func rgb(_ color: Color, _ environment: EnvironmentValues) -> RGB {
            let resolved = color.resolve(in: environment)
            return (Double(resolved.red), Double(resolved.green), Double(resolved.blue))
        }
        for ink in [HistoryConflictPreview.headingForeground, HistoryConflictPreview.detailForeground] {
            for fill in [PomodoroughTheme.panel, PomodoroughTheme.panelEdge, PomodoroughTheme.panelEnd] {
                #expect(ratio(rgb(ink, light), on: rgb(fill, light)) >= 4.5)
                #expect(ratio(rgb(ink, dark), on: rgb(fill, dark)) >= 4.5)
            }
        }
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views/HistoryConflictPreview.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        #expect(!source.contains("PomodoroughTheme.porcelain"))
    }

    @Test @MainActor func historyResolutionInheritsSchemeOutsideNavigationStack() {
        let view = HistoryResolutionView(model: AppModel.preview(.resolving))
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: true, in: view.body))
        #expect(!Self.writesColorScheme(.light, outsideNavigationStack: true, in: view.body))
    }

    @Test @MainActor func permissionIntroductionInheritsSchemeOverRailwayBackdrop() {
        let view = PermissionIntroductionView(model: AppModel.preview(.local))
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: false, in: view.body))
    }

#if os(iOS)
    @Test @MainActor func joinIrohRoomInheritsSchemeOutsideNavigationStack() {
        let view = JoinIrohRoomView(model: AppModel.preview(.local))
        #expect(!Self.writesColorScheme(.dark, outsideNavigationStack: true, in: view.body))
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
