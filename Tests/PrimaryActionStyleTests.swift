import Foundation
import Testing
@testable import Pomodorough

/// DESIGN.md §3: the primary action is ticket yellow with platformDeep text
/// on every platform, day and night; coral stays with the ring.
@Suite("Primary action style")
struct PrimaryActionStyleTests {
    @Test func primaryActionIsTicketWithPlatformDeepText() {
        #expect(PrimaryActionStyle.fillSpec == DialSpec.brandTicket)
        #expect(PrimaryActionStyle.labelSpec == DialSpec.brandPlatformDeep)
        #expect(PrimaryActionStyle.fillSpec != DialSpec.brandSignal)
    }

    @Test func primaryLabelClearsAAOnItsFill() {
        let fill = PrimaryActionStyle.fillSpec
        let label = PrimaryActionStyle.labelSpec
        let ratio = PomodoroughTheme.contrastRatio(
            lighter: PomodoroughTheme.relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue),
            darker: PomodoroughTheme.relativeLuminance(red: label.red, green: label.green, blue: label.blue)
        )
        #expect(ratio >= 4.5)
    }

    /// Every primary control in the app, Watch and widget sources uses the
    /// shared style, never a phase tint or a bare black label.
    @Test(arguments: [
        "Sources/Views/TimerControls.swift",
        "Sources/Views/DeviceRoleScreens.swift",
        "Sources/Views/MiniTimer.swift",
        "Sources/Views/BackToItPrompt.swift",
        "Sources/Views/PermissionIntroductionView.swift",
        "Watch/WatchTimerView.swift",
        "LiveActivity/TimerStandByWidget.swift",
    ])
    func primaryControlsUseTheSharedStyle(path: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        #expect(source.contains("PrimaryActionStyle") || source.contains("primaryActionButtonStyle()"))
        #expect(!source.contains("Color.black"))
        #expect(!source.contains(".tint(phaseAccent)"))
    }

#if os(macOS)
    @Test func macOSPrimaryActionKeepsHighContrastFillWhenWindowIsInactive() {
        let inactiveOpacity = MacOSPrimaryActionButtonStyle.fillOpacity(
            isEnabled: true, isPressed: false, isInactiveWindow: true
        )
        #expect(inactiveOpacity >= 0.85)
        let activeOpacity = MacOSPrimaryActionButtonStyle.fillOpacity(
            isEnabled: true, isPressed: false, isInactiveWindow: false
        )
        #expect(activeOpacity == 1.0)
    }
#endif
}
