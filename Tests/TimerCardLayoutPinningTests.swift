import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

@Suite("Apple HIGH findings")
struct AppleHighFindingsTests {
    @Test func singleRowNeedsRegularWidthOrHingeFree() {
        #expect(TimerControls.shouldUseSingleRow(horizontal: .regular, vertical: .regular))
        #expect(TimerControls.shouldUseSingleRow(horizontal: .regular, vertical: .compact))
        #expect(!TimerControls.shouldUseSingleRow(horizontal: .compact, vertical: .regular))
        #expect(!TimerControls.shouldUseSingleRow(horizontal: .compact, vertical: .compact))
        #expect(!TimerControls.shouldUseSingleRow(horizontal: nil, vertical: .regular))
    }

    @Test func singleRowHingeForcesStacked() {
        #expect(!TimerControls.shouldUseSingleRow(horizontal: .regular, vertical: .regular, spansHinge: true))
        #expect(!TimerControls.shouldUseSingleRow(horizontal: .regular, vertical: .compact, spansHinge: true))
    }

    @Test func pickerSupportsFullDynamicTypeRange() {
        #expect(TimerTaskPicker.pickerLineLimit(for: .large) == 1)
        #expect(TimerTaskPicker.pickerLineLimit(for: .accessibility3) == nil)
        #expect(TimerTaskPicker.pickerScaleFactor(for: .large) == 0.75)
        #expect(TimerTaskPicker.pickerScaleFactor(for: .accessibility3) == 1.0)
    }

    @Test func pickerNeverShrinksBelowReadableFloor() {
        let sizes: [DynamicTypeSize] = [.accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5]
        for size in sizes {
            #expect(TimerTaskPicker.pickerScaleFactor(for: size) >= 0.75)
            #expect(TimerTaskPicker.pickerLineLimit(for: size) == nil)
        }
    }

    @Test func pickerUsesLeadingAlignmentInStackedLayout() {
        #expect(TimerTaskPicker.pickerAlignment(for: .large) == .trailing)
        #expect(TimerTaskPicker.pickerAlignment(for: .accessibility3) == .leading)
        #expect(TimerTaskPicker.pickerMultilineAlignment(for: .large) == .trailing)
        #expect(TimerTaskPicker.pickerMultilineAlignment(for: .accessibility3) == .leading)
    }

    @Test func pickerTitleFloorCoversTwoLinesInsideControl() {
        #if os(iOS)
        #expect(TimerTaskPicker.pickerTitleMinHeight(for: .large) == 0)
        #expect(TimerTaskPicker.pickerTitleMinHeight(for: .accessibility3) > 0)
        let large = TimerTaskPicker.menuFont(for: .large).lineHeight
        let xxxl = TimerTaskPicker.menuFont(for: .accessibility5).lineHeight
        #expect(xxxl > large)
        #expect(TimerTaskPicker.pickerTitleMinHeight(for: .accessibility5) == xxxl * 2)
        #else
        #expect(TimerTaskPicker.pickerTitleMinHeight(for: .large) == 0)
        #expect(TimerTaskPicker.pickerTitleMinHeight(for: .accessibility3) == 0)
        #endif
    }

    @Test func pickerMenuTitleKeepsNoTaskAndLongTitles() {
        #expect(TimerTaskPicker.menuTitle(selectedID: nil, tasks: []) == "No task")
        #expect(TimerTaskPicker.menuTitle(selectedID: UUID(), tasks: []) == "No task")
        guard let short = FocusTask(title: "AP09 short") else {
            Issue.record("short fixture failed")
            return
        }
        #expect(TimerTaskPicker.menuTitle(selectedID: short.id, tasks: [short]) == short.title)
        let longTitle = String(repeating: "AP09 long task ", count: 8)
        guard let long = FocusTask(title: longTitle) else {
            Issue.record("long fixture failed")
            return
        }
        #expect(TimerTaskPicker.menuTitle(selectedID: long.id, tasks: [short, long]) == long.title)
        #expect(TimerTaskPicker.menuTitle(selectedID: UUID(), tasks: [short, long]) == "No task")
    }

    @Test func pickerMenuTriggerMeetsTouchMinimumAtAccessibilitySizes() {
        let accessibilitySizes: [DynamicTypeSize] = [
            .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
        ]
        #if os(iOS)
        #expect(TimerTaskPicker.opensFromWholeRow(for: .large))
        #expect(TimerTaskPicker.menuTriggerMinHeight(for: .large) == 0)
        for size in accessibilitySizes {
            #expect(!TimerTaskPicker.opensFromWholeRow(for: size))
            let floor = TimerTaskPicker.menuTriggerMinHeight(for: size)
            #expect(floor >= TimerTaskPicker.minimumTouchTarget)
            #expect(floor >= TimerTaskPicker.pickerTitleMinHeight(for: size))
        }
        #else
        #expect(!TimerTaskPicker.opensFromWholeRow(for: .large))
        #expect(TimerTaskPicker.menuTriggerMinHeight(for: .large) == 0)
        for size in accessibilitySizes {
            #expect(!TimerTaskPicker.opensFromWholeRow(for: size))
            #expect(TimerTaskPicker.menuTriggerMinHeight(for: size) == 0)
        }
        #endif
    }

    @Test @MainActor func pickerAccessibilityLayoutAvoidsDuplicateHeaderAndChevron() {
        let model = AppModel.preview()
        let selectedTitle = TimerTaskPicker.menuTitle(selectedID: model.selectedTaskID, tasks: model.tasks)
        #expect(selectedTitle != "No task")
        let picker = TimerTaskPicker(model: model, layout: .portrait)
        let sizes: [DynamicTypeSize] = [
            .accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5,
        ]
        for size in sizes {
            let probe = PickerHierarchyProbe.inspect(picker.pickerBody(for: size), selectedTitle: selectedTitle)
            #expect(probe.menuCount == 1, "\(size) must render one Menu")
            #expect(probe.outsideHeaders == 1, "\(size) must keep one FOCUS TASK header outside the Menu")
            #expect(probe.menuLabelHeaders == 0, "\(size) must not duplicate FOCUS TASK inside the Menu label")
            #expect(probe.outsideChevrons == 0, "\(size) must not render a non-tappable chevron above the Menu")
            #expect(probe.menuLabelChevrons == 1, "\(size) must render one chevron inside the Menu label")
            #expect(probe.outsideTitles == 0, "\(size) must not duplicate the selected title outside the Menu")
            #expect(probe.menuLabelTitles == 1, "\(size) must wrap the selected title inside the Menu label")
            #expect(probe.disablesHitTesting == 0, "\(size) must not add a non-tappable faux row")
        }
    }
}

private struct PickerHierarchyProbe {
    var menuCount = 0
    var outsideHeaders = 0
    var menuLabelHeaders = 0
    var outsideChevrons = 0
    var menuLabelChevrons = 0
    var outsideTitles = 0
    var menuLabelTitles = 0
    var disablesHitTesting = 0

    static func inspect(_ root: Any, selectedTitle: String) -> PickerHierarchyProbe {
        var probe = PickerHierarchyProbe()
        probe.walk(root, inMenuLabel: false, selectedTitle: selectedTitle)
        return probe
    }

    private var visited = ViewMirrorVisited()

    private mutating func walk(_ node: Any, inMenuLabel: Bool, selectedTitle: String) {
        let typeName = String(describing: type(of: node))
        if typeName.hasPrefix("Menu<") {
            menuCount += 1
            for child in Mirror(reflecting: node).children where child.label == "label" {
                walk(child.value, inMenuLabel: true, selectedTitle: selectedTitle)
            }
            return
        }
        if node is Image {
            if Self.containsString("chevron.up.chevron.down", in: node) {
                if inMenuLabel { menuLabelChevrons += 1 } else { outsideChevrons += 1 }
            }
            return
        }
        if node is Text {
            if Self.containsString("Focus task", in: node) {
                if inMenuLabel { menuLabelHeaders += 1 } else { outsideHeaders += 1 }
            } else if Self.containsString(selectedTitle, in: node) {
                if inMenuLabel { menuLabelTitles += 1 } else { outsideTitles += 1 }
            }
            return
        }
        if typeName.contains("AllowsHitTesting"),
           Mirror(reflecting: node).children.contains(where: { ($0.value as? Bool) == false }) {
            disablesHitTesting += 1
        }
        guard visited.shouldDescend(into: node) else { return }
        for child in Mirror(reflecting: node).children {
            walk(child.value, inMenuLabel: inMenuLabel, selectedTitle: selectedTitle)
        }
    }

    private static func containsString(_ target: String, in node: Any) -> Bool {
        var visited = ViewMirrorVisited()
        var stack: [Any] = [node]
        while let current = stack.popLast() {
            if let string = current as? String {
                if string == target { return true }
                continue
            }
            guard visited.shouldDescend(into: current) else { continue }
            for child in Mirror(reflecting: current).children {
                stack.append(child.value)
            }
        }
        return false
    }
}

@Suite("Apple medium/low findings")
struct AppleMediumLowFindingsTests {
    @Test func durationRowStacksOnlyAtAccessibilitySizes() {
        #expect(!DurationRow.shouldStackDurations(for: .large))
        #expect(!DurationRow.shouldStackDurations(for: .xxxLarge))
        for size in [DynamicTypeSize.accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5] {
            #expect(DurationRow.shouldStackDurations(for: size))
        }
    }

    @Test func clockMarkRingsStayProportional() {
        #expect(abs(RouteClockMark.outerLineWidth(forDiameter: 88) - 3.96) < 0.01)
        #expect(abs(RouteClockMark.outerLineWidth(forDiameter: 44) - 1.98) < 0.01)
        #expect(abs(RouteClockMark.innerLineWidth(forDiameter: 88) - 7.92) < 0.01)
        #expect(abs(RouteClockMark.ringPadding(forDiameter: 88) - 7.92) < 0.01)
        #expect(RouteClockMark.regularBaseDiameter == 88)
        #expect(RouteClockMark.compactBaseDiameter == 44)
    }

    @Test func backdropScalesWithContainer() {
        let phone = CGSize(width: 390, height: 844)
        #expect(abs(TimerBackdrop.glowDiameter(for: phone) - 273) < 0.01)
        let glowOffset = TimerBackdrop.glowOffset(for: phone)
        #expect(abs(glowOffset.width - -148.2) < 0.01)
        #expect(abs(glowOffset.height - -219.44) < 0.01)
        let band = TimerBackdrop.bandSize(for: phone)
        #expect(abs(band.width - 358.8) < 0.01)
        #expect(abs(band.height - 151.92) < 0.01)
        let bandOffset = TimerBackdrop.bandOffset(for: phone)
        #expect(abs(bandOffset.width - 171.6) < 0.01)
        #expect(abs(bandOffset.height - 261.64) < 0.01)
    }

    @Test func backdropNeverCollapsesOrExplodes() {
        let wide = CGSize(width: 1400, height: 900)
        #expect(TimerBackdrop.glowDiameter(for: wide) > TimerBackdrop.glowDiameter(for: CGSize(width: 390, height: 844)))
        #expect(TimerBackdrop.glowDiameter(for: .zero) == 0)
        #expect(TimerBackdrop.bandSize(for: .zero).width == 0)
        #expect(TimerBackdrop.bandSize(for: .zero).height == 120)
    }
}

@Suite("Prominent button contrast")
struct ProminentButtonContrastTests {
    @Test(arguments: [TimerPhase.focus, .shortBreak, .longBreak])
    func prominentLabelClearsAAOnPhaseTintInBothAppearances(phase: TimerPhase) {
        for appearance in [PomodoroughTheme.Appearance.light, .dark] {
            let label = PomodoroughTheme.prominentLabelSRGB(for: appearance)
            let tint = PomodoroughTheme.accentSRGB(for: phase)
            let labelLuminance = PomodoroughTheme.relativeLuminance(red: label.red, green: label.green, blue: label.blue)
            let tintLuminance = PomodoroughTheme.relativeLuminance(red: tint.red, green: tint.green, blue: tint.blue)
            let ratio = PomodoroughTheme.contrastRatio(
                lighter: max(labelLuminance, tintLuminance),
                darker: min(labelLuminance, tintLuminance)
            )
            #expect(ratio >= 4.5)
        }
    }

    @Test func auditSourceMatchesShippedAccentColors() {
        #expect(PomodoroughTheme.accentSRGB(for: .focus) == PomodoroughTheme.signalSRGB)
        #expect(PomodoroughTheme.accentSRGB(for: .shortBreak) == PomodoroughTheme.mintSRGB)
        #expect(PomodoroughTheme.accentSRGB(for: .longBreak) == PomodoroughTheme.ticketSRGB)
    }
}

@Suite("Secondary button contrast")
struct SecondaryButtonContrastTests {
    private func ratio(
        label: (red: Double, green: Double, blue: Double),
        fill: (red: Double, green: Double, blue: Double)
    ) -> Double {
        let labelLuminance = PomodoroughTheme.relativeLuminance(red: label.red, green: label.green, blue: label.blue)
        let fillLuminance = PomodoroughTheme.relativeLuminance(red: fill.red, green: fill.green, blue: fill.blue)
        return PomodoroughTheme.contrastRatio(
            lighter: max(labelLuminance, fillLuminance),
            darker: min(labelLuminance, fillLuminance)
        )
    }

    @Test func fallbackLabelClearsAAOnSkyInBothAppearances() {
        for appearance in [PomodoroughTheme.Appearance.light, .dark] {
            let label = PomodoroughTheme.secondaryFallbackLabelSRGB(for: appearance)
            #expect(ratio(label: label, fill: PomodoroughTheme.skySRGB) >= 4.5)
        }
    }

    @Test func whiteOnSkyIsTheBaselineFailure() {
        let white = (red: 1.0, green: 1.0, blue: 1.0)
        #expect(ratio(label: white, fill: PomodoroughTheme.skySRGB) < 3.0)
    }

    @Test func glassLabelsClearAAOnCompositeFills() {
        let darkLabel = PomodoroughTheme.glassSecondaryLabelSRGB(for: .dark)
        #expect(darkLabel == (red: 1.0, green: 1.0, blue: 1.0))
        #expect(ratio(label: darkLabel, fill: PomodoroughTheme.glassSecondaryDarkFillSRGB) >= 4.5)
        let lightLabel = PomodoroughTheme.glassSecondaryLabelSRGB(for: .light)
        #expect(lightLabel == (red: 0.0, green: 0.0, blue: 0.0))
        #expect(ratio(label: lightLabel, fill: PomodoroughTheme.glassSecondaryLightFillSRGB) >= 4.5)
    }
}
