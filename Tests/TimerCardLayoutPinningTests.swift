import Foundation
import SwiftUI
import Testing
@testable import Pomodorough

@Suite("Completed focus chart identity")
struct CompletedFocusChartIdentityTests {
    @Test(arguments: ["Deleted task", "Deep work"])
    func duplicateTitlesKeepSeparateCategories(title: String) {
        let summaries = ["task:a", "task:b"].map {
            CompletedFocusSummary(id: $0, taskTitle: title, completedPomodoros: 1, timeSpentMs: 60_000)
        }
        let entries = CompletedFocusChartEntry.entries(for: summaries)
        #expect(entries.map(\.id) == ["task:a", "task:b"])
        #expect(Set(entries.map(\.id)).count == 2)
        #expect(entries.map(\.summary) == summaries)
        #expect(entries[0].color != entries[1].color)
        assertPaletteParity(entries)
    }

    @Test func reorderedSummariesKeepIdentityAndNumberedPaletteParity() {
        let summaries = (0..<8).map {
            CompletedFocusSummary(id: "task:\($0)", taskTitle: "Deleted task", completedPomodoros: 1, timeSpentMs: 60_000)
        }
        let original = CompletedFocusChartEntry.entries(for: summaries)
        let reordered = CompletedFocusChartEntry.entries(for: Array(summaries.reversed()))
        #expect(reordered.map(\.id) == Array(original.map(\.id).reversed()))
        #expect(reordered.map(\.index) == Array(0..<8))
        #expect(reordered.first?.summary == summaries.last)
        assertPaletteParity(original)
        assertPaletteParity(reordered)
    }

    @Test func titleChangesDoNotChangeCategoryIdentity() {
        let retained = CompletedFocusSummary(id: "task:a", taskTitle: "Deep work", completedPomodoros: 2, timeSpentMs: 120_000)
        let deleted = CompletedFocusSummary(id: retained.id, taskTitle: "Deleted task", completedPomodoros: 2, timeSpentMs: 120_000)
        let before = CompletedFocusChartEntry.entries(for: [retained])
        let after = CompletedFocusChartEntry.entries(for: [deleted])
        #expect(before[0].id == after[0].id)
        #expect(before[0].color == after[0].color)
        #expect(CompletedFocusBreakdownScreen.accessibilityLabel(for: after[0].summary) == "Deleted task")
        #expect(CompletedFocusChartEntry.entries(for: []).isEmpty)
    }

    // Badge 7 onward repeats the six shipped fill/label pairs. A wrap that
    // drifts pairs a dark label with a dark fill (1.25:1 at badge 7).
    @Test func badgeColorsWrapEverySixPositions() {
        for index in 0..<13 {
            #expect(CompletedFocusBreakdownScreen.badgeColor(at: index) == CompletedFocusBreakdownScreen.badgeColor(at: index % 6))
            #expect(CompletedFocusBreakdownScreen.badgeLabelColor(at: index) == CompletedFocusBreakdownScreen.badgeLabelColor(at: index % 6))
        }
    }

    @Test @MainActor func renderedBadgePairsClearAAThroughWraparound() {
        let environment = EnvironmentValues()
        for index in 0..<13 {
            let fill = CompletedFocusBreakdownScreen.badgeColor(at: index).resolve(in: environment)
            let label = CompletedFocusBreakdownScreen.badgeLabelColor(at: index).resolve(in: environment)
            #expect(Self.contrastRatio(fill, label) >= 4.5, "badge \(index + 1)")
        }
    }

    private static func contrastRatio(_ first: Color.Resolved, _ second: Color.Resolved) -> Double {
        let luminances = [first, second].map {
            PomodoroughTheme.relativeLuminance(red: Double($0.red), green: Double($0.green), blue: Double($0.blue))
        }
        return PomodoroughTheme.contrastRatio(lighter: luminances.max() ?? 0, darker: luminances.min() ?? 0)
    }

    private func assertPaletteParity(_ entries: [CompletedFocusChartEntry]) {
        for (index, entry) in entries.enumerated() {
            #expect(entry.index == index)
            #expect(entry.id == entry.summary.id)
            #expect(entry.color == CompletedFocusBreakdownScreen.badgeColor(at: index))
            #expect(entry.labelColor == CompletedFocusBreakdownScreen.badgeLabelColor(at: index))
        }
    }
}

// Pins AP99/AP100 layout decisions: the iOS card stretch rule and the
// portrait top-gap math that keeps the card clear of the toolbar row.
@Suite("Timer card layout pinning")
struct TimerCardLayoutPinningTests {
    @Test func iOSCardStretchesOnlyInLandscape() {
        #expect(TimerMachineCard.iOSCardMaxHeight(for: .landscape) == .infinity)
        #expect(TimerMachineCard.iOSCardMaxHeight(for: .portrait) == nil)
    }

    @Test func portraitTopGapFallsBackWithoutToolbarRow() {
        #expect(TimerScreen.portraitTopGap(syncStatusBottom: 0, globalMinY: 120) == 16)
        #expect(TimerScreen.portraitTopGap(syncStatusBottom: -4, globalMinY: 120) == 16)
    }

    @Test func portraitTopGapClearsReportedToolbarRow() {
        #expect(TimerScreen.portraitTopGap(syncStatusBottom: 200, globalMinY: 100) == 116)
    }

    @Test func portraitTopGapNeverGoesNegative() {
        #expect(TimerScreen.portraitTopGap(syncStatusBottom: 100, globalMinY: 120) == 0)
    }

    @Test func portraitMinimumHeightFloorsAtZero() {
        #expect(TimerScreen.portraitMinimumHeight(availableHeight: 30, topGap: 16) == 0)
        #expect(TimerScreen.portraitMinimumHeight(availableHeight: 0, topGap: 16) == 0)
    }

    @Test func portraitMinimumHeightDefersToConflictBanner() {
        // Caller contract: portraitContent passes nil while a conflict
        // banner is shown so the card sizes to content; the helper covers
        // the stretch branch only (caller mapping is pinned by
        // check_interface_contract.py).
        #expect(TimerScreen.portraitMinimumHeight(availableHeight: 800, topGap: 16) == 761)
    }

    @Test func portraitMinimumHeightFillsTallScreens() {
        #expect(TimerScreen.portraitMinimumHeight(availableHeight: 900, topGap: 16) == 861)
        #expect(TimerScreen.portraitMinimumHeight(availableHeight: 1366, topGap: 16) == 1327)
    }

    // R55-AU01 column form. Control heights follow the rendered rows: large
    // rows 74 pt, compact rows 46 pt, 14 pt between rows. Three rows stack
    // when Finish and Cancel cannot share a row at the column width.
    private static let threeRowHeights: [TimerControlColumnForm: CGFloat] = [
        .regular: 250, .compact: 166, .compactPairRow: 106,
    ]

    @Test func smallPhoneLandscapeChoosesCompactRows() {
        // 12 mini, tabs hidden: 254 pt card row.
        #expect(TimerControlColumnFit.form(availableHeight: 254, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .compact)
    }

    @Test func smallPhoneLandscapeWithTabsAndLargeTextSharesTheFinishCancelRow() {
        // SE with "Show tabs" on at XXXL: 181 pt card row, taller picker.
        #expect(TimerControlColumnFit.form(availableHeight: 181, pickerHeight: 57, controlHeights: Self.threeRowHeights) == .compactPairRow)
    }

    @Test func proMaxLandscapeAndPortraitHeightsKeepRegularRows() {
        let pairHeights: [TimerControlColumnForm: CGFloat] = [.regular: 162, .compact: 106, .compactPairRow: 106]
        #expect(TimerControlColumnFit.form(availableHeight: 319, pickerHeight: 44, controlHeights: pairHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 226, pickerHeight: 44, controlHeights: pairHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 600, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .regular)
    }

    @Test func exactFitKeepsTheRoomierForm() {
        #expect(TimerControlColumnFit.form(availableHeight: 306, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 305.5, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .compact)
    }

    /// The 16 Pro Max at XXXL needs one 3x pixel more than its 319 pt card
    /// and keeps the large rows, as it did before the column measured.
    @Test func subPointOverflowKeepsTheRoomierForm() {
        #expect(TimerControlColumnFit.form(availableHeight: 319, pickerHeight: 57 + 1.0 / 3, controlHeights: Self.threeRowHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 319, pickerHeight: 58, controlHeights: Self.threeRowHeights) == .compact)
    }

    @Test func unmeasuredInputsKeepRegularRows() {
        #expect(TimerControlColumnFit.form(availableHeight: nil, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 181, pickerHeight: nil, controlHeights: Self.threeRowHeights) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 181, pickerHeight: 44, controlHeights: [:]) == .regular)
        #expect(TimerControlColumnFit.form(availableHeight: 181, pickerHeight: 44, controlHeights: [.regular: 250]) == .regular)
    }

    @Test func columnScrollsOnlyWhenNoFormFits() {
        #expect(TimerControlColumnFit.form(availableHeight: 161, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .scrolling)
        #expect(TimerControlColumnFit.form(availableHeight: 162, pickerHeight: 44, controlHeights: Self.threeRowHeights) == .compactPairRow)
    }

    @Test func columnFormsMapToExistingControlOptions() {
        #expect(!TimerControlColumnForm.regular.usesCompactControls)
        #expect(TimerControlColumnForm.compact.usesCompactControls)
        #expect(TimerControlColumnForm.compact.finishCancelArrangement == .fitted)
        #expect(TimerControlColumnForm.compactPairRow.finishCancelArrangement == .oneRow)
        #expect(TimerControlColumnForm.scrolling.finishCancelArrangement == .oneRow)
        #expect(TimerControlColumnForm.measured == [.regular, .compact, .compactPairRow])
    }

    // R55-AU01 pair order pin: Finish and Cancel each have one definition
    // and Finish comes first, so every row that draws the pair, the forced
    // one-row pair included, puts Finish before Cancel. The forced row
    // shows only on the smallest phones with large text and tabs, where a
    // UI test on another phone never reaches it; this source assertion
    // runs on every destination.
    @Test func finishAndCancelHaveOneDefinitionWithFinishFirst() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views/TimerControls.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let aroundFinish = source.components(separatedBy: "glassID: .finish,")
        let aroundCancel = source.components(separatedBy: "glassID: .cancel,")
        #expect(aroundFinish.count == 2)
        #expect(aroundCancel.count == 2)
        #expect(aroundFinish.last?.contains("glassID: .cancel,") == true)
    }

    @Test func countdownDigitsStayCrispWithoutNumericTextBlur() throws {
        let viewsDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views")
        let portraitDial = try String(contentsOf: viewsDirectory.appending(path: "PortraitDialFace.swift"), encoding: .utf8)
        let landscapeDial = try String(contentsOf: viewsDirectory.appending(path: "LandscapeDialFace.swift"), encoding: .utf8)
        #expect(!portraitDial.contains(".numericText("))
        #expect(!portraitDial.contains("value: timeText"))
        #expect(!landscapeDial.contains(".numericText("))
        #expect(!landscapeDial.contains("value: timeText"))
    }
}

// Pins the Apple HIGH-findings fixes: VoiceOver rows, proportional dial,
// size-class control/layout gates, shared board columns, full Dynamic Type.
@Suite("Apple HIGH findings")
struct AppleHighFindingsTests {
    @Test func breakdownRowsExposeTaskLabels() {
        let summary = CompletedFocusSummary(
            id: "task-a",
            taskTitle: "Deep work",
            completedPomodoros: 2,
            timeSpentMs: 3_600_000
        )
        #expect(CompletedFocusBreakdownScreen.accessibilityLabel(for: summary) == "Deep work")
        #expect(
            CompletedFocusBreakdownScreen.accessibilityValue(for: summary)
                == "2 completed pomodoros, \(TaskTimeText.spoken(summary.timeSpentMs))"
        )
        let single = CompletedFocusSummary(id: "task-b", taskTitle: "Deep work", completedPomodoros: 1, timeSpentMs: 60_000)
        #expect(
            CompletedFocusBreakdownScreen.accessibilityValue(for: single)
                == "1 completed pomodoro, \(TaskTimeText.spoken(single.timeSpentMs))"
        )
    }

    @Test func macDialDiameterScalesWithGeometry() {
        let wide = TimerMachineCard.macDialDiameter(for: CGSize(width: 800, height: 500))
        #expect(abs(wide - 400) < 0.01)
        let short = TimerMachineCard.macDialDiameter(for: CGSize(width: 1000, height: 400))
        #expect(abs(short - 400) < 0.01)
    }

    @Test func macDialDiameterAvoidsFixedDeductionCollapse() {
        let narrow = TimerMachineCard.macDialDiameter(for: CGSize(width: 300, height: 400))
        #expect(abs(narrow - 150) < 0.01)
        #expect(TimerMachineCard.macDialDiameter(for: CGSize(width: 0, height: 400)) == 0)
        #expect(TimerMachineCard.macDialDiameter(for: CGSize(width: 300, height: 0)) == 0)
    }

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

    @Test func stackedLandscapeNeedsRegularPair() {
        #expect(TimerScreen.usesStackedLandscape(horizontal: .regular, vertical: .regular))
        #expect(!TimerScreen.usesStackedLandscape(horizontal: .regular, vertical: .compact))
        #expect(!TimerScreen.usesStackedLandscape(horizontal: .compact, vertical: .regular))
        #expect(!TimerScreen.usesStackedLandscape(horizontal: nil, vertical: nil))
    }

    // IOS18-01: sizes measured on iPhone 12 mini, iOS 18.6, in the frame
    // where the tab-switch animation stopped. Hiding the navigation bar
    // moved 44 points from the safe area into the content; a decision
    // that moves with it flips layout and chrome without end.
    @Test func phoneLayoutDecisionIgnoresBarVisibility() {
        let barsShown = TimerScreen.layoutDecisionSize(
            contentSize: CGSize(width: 530, height: 509),
            safeAreaInsets: EdgeInsets(top: 44, leading: 50, bottom: 53, trailing: 50),
            horizontal: .compact, vertical: .compact)
        let barsHidden = TimerScreen.layoutDecisionSize(
            contentSize: CGSize(width: 530, height: 553),
            safeAreaInsets: EdgeInsets(top: 0, leading: 50, bottom: 53, trailing: 50),
            horizontal: .compact, vertical: .compact)
        #expect(barsShown == CGSize(width: 630, height: 606))
        #expect(barsHidden == barsShown)
        #expect(TimerLayout(size: barsShown) == TimerLayout(size: barsHidden))
    }

    @Test func phoneLayoutDecisionKeepsSettledOrientations() {
        let portrait = TimerScreen.layoutDecisionSize(
            contentSize: CGSize(width: 375, height: 635),
            safeAreaInsets: EdgeInsets(top: 94, leading: 0, bottom: 83, trailing: 0),
            horizontal: .compact, vertical: .regular)
        let landscape = TimerScreen.layoutDecisionSize(
            contentSize: CGSize(width: 832, height: 409),
            safeAreaInsets: EdgeInsets(top: 0, leading: 50, bottom: 21, trailing: 50),
            horizontal: .regular, vertical: .compact)
        #expect(portrait == CGSize(width: 375, height: 812))
        #expect(landscape == CGSize(width: 932, height: 430))
    }

    @Test func regularLayoutDecisionKeepsContentSize() {
        let content = CGSize(width: 981, height: 930)
        let size = TimerScreen.layoutDecisionSize(
            contentSize: content,
            safeAreaInsets: EdgeInsets(top: 74, leading: 0, bottom: 20, trailing: 0),
            horizontal: .regular, vertical: .regular)
        #expect(size == content)
    }

    @Test func boardColumnsScaleProportionally() {
        let narrow = TaskBoardColumns.widths(for: 350)
        let wide = TaskBoardColumns.widths(for: 700)
        #expect(abs(wide.finished - narrow.finished * 2) < 0.01)
        #expect(abs(wide.time - narrow.time * 2) < 0.01)
        #expect(narrow.finished + narrow.time < 350)
    }

    @Test func boardColumnsShareOneDefinition() {
        #expect(TaskBoardColumns.finishedSpan == 17)
        #expect(TaskBoardColumns.timeSpan == 19)
        #expect(TaskBoardColumns.widths(for: 0) == TaskBoardColumns.Widths(finished: 0, time: 0))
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
        let duplicated = VStack {
            Label("Focus task", systemImage: "checklist")
            HStack {
                Text(selectedTitle)
                Image(systemName: "chevron.up.chevron.down")
            }
            .allowsHitTesting(false)
            Menu {
                Text("No task")
            } label: {
                Label("Focus task", systemImage: "chevron.up.chevron.down")
            }
        }
        let regression = PickerHierarchyProbe.inspect(duplicated, selectedTitle: selectedTitle)
        #expect(regression.outsideHeaders == 1)
        #expect(regression.menuLabelHeaders == 1)
        #expect(regression.outsideChevrons == 1)
        #expect(regression.menuLabelChevrons == 1)
        #expect(regression.outsideTitles == 1)
        #expect(regression.menuLabelTitles == 0)
        #expect(regression.disablesHitTesting == 1)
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

// Pins the Apple MEDIUM/LOW-findings fixes: proportional breakdown chart
// with a task-list legend, landscape fallback geometry, flexible duration
// minimums, geometry-aware history spacing, scaled clock marks, and the
// proportional backdrop.
@Suite("Apple medium/low findings")
struct AppleMediumLowFindingsTests {
    @Test func breakdownChartHeightScalesWithWidth() {
        let tall: CGFloat = 800
        let height = { CompletedFocusBreakdownScreen.chartHeight(for: CGSize(width: $0, height: tall)) }
        #expect(abs(height(390) - 390 / 1.35) < 0.01)
        #expect(height(400) < height(480))
    }

    @Test func breakdownChartHeightStaysBounded() {
        let tall: CGFloat = 800
        let height = { CompletedFocusBreakdownScreen.chartHeight(for: CGSize(width: $0, height: tall)) }
        #expect(CompletedFocusBreakdownScreen.chartHeight(for: .zero) == 0)
        #expect(CompletedFocusBreakdownScreen.chartHeight(for: CGSize(width: -10, height: tall)) == 0)
        #expect(height(200) == 220)
        #expect(height(2000) == 380)
    }

    /// IOS27-20: a landscape SE shows about 667 x 320 pt below the bar.
    /// Width alone gave a 380 pt pie; the visible height now caps it.
    @Test(arguments: [
        CGSize(width: 667, height: 320), CGSize(width: 932, height: 370), CGSize(width: 568, height: 260)
    ])
    func breakdownChartFitsTheVisibleHeightInLandscape(container: CGSize) {
        let height = CompletedFocusBreakdownScreen.chartHeight(for: container)
        #expect(height <= container.height * 0.8 + 0.01)
        #expect(height > 0)
    }

    @Test func breakdownBadgesClearAAOnEverySlice() {
        for index in 0..<6 {
            let label = CompletedFocusBreakdownScreen.badgeLabelSRGB(at: index)
            let slice = CompletedFocusBreakdownScreen.badgeSliceSRGB(at: index)
            let labelLuminance = PomodoroughTheme.relativeLuminance(red: label.red, green: label.green, blue: label.blue)
            let sliceLuminance = PomodoroughTheme.relativeLuminance(red: slice.red, green: slice.green, blue: slice.blue)
            let ratio = PomodoroughTheme.contrastRatio(
                lighter: max(labelLuminance, sliceLuminance),
                darker: min(labelLuminance, sliceLuminance)
            )
            #expect(ratio >= 4.5)
        }
    }

    @Test func auditSourceMatchesShippedBadgeColors() {
        let porcelain = PomodoroughTheme.porcelainSRGB
        #expect(abs(porcelain.red - 247.0 / 255) < 0.0001)
        #expect(abs(porcelain.green - 248.0 / 255) < 0.0001)
        #expect(abs(porcelain.blue - 242.0 / 255) < 0.0001)
        let danger = PomodoroughTheme.dangerSRGB
        #expect(abs(danger.red - 195.0 / 255) < 0.0001)
        #expect(abs(danger.green - 61.0 / 255) < 0.0001)
        #expect(abs(danger.blue - 56.0 / 255) < 0.0001)
        let platform = PomodoroughTheme.platformSRGB
        #expect(abs(platform.red - 20.0 / 255) < 0.0001)
        #expect(abs(platform.green - 44.0 / 255) < 0.0001)
        #expect(abs(platform.blue - 92.0 / 255) < 0.0001)
        let deep = PomodoroughTheme.platformDeepSRGB
        #expect(abs(deep.red - 12.0 / 255) < 0.0001)
        #expect(abs(deep.green - 27.0 / 255) < 0.0001)
        #expect(abs(deep.blue - 57.0 / 255) < 0.0001)
        let steel = PomodoroughTheme.steelSRGB
        #expect(abs(steel.red - 143.0 / 255) < 0.0001)
        #expect(abs(steel.green - 168.0 / 255) < 0.0001)
        #expect(abs(steel.blue - 184.0 / 255) < 0.0001)
    }

    @Test func landscapeCardHeightKeepsShortScreensUsable() {
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 667, height: 375)) == 323)
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 712, height: 278)) == 226)
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 932, height: 430)) == 378)
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 832, height: 326)) == 274)
    }

    // R55-AU01: SE landscape with "Show tabs" on leaves 233 pt between the
    // bars. Leaving out both paddings keeps the card above the tab bar.
    @Test func landscapeCardHeightFloorStaysAboveTheTabBar() {
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 667, height: 233)) == 181)
        #expect(TimerScreen.landscapeCardHeight(for: CGSize(width: 800, height: 200)) == 148)
        #expect(TimerScreen.landscapeCardHeight(for: .zero) == 0)
    }

    @Test func landscapeContentWidthReclaimsTrailingSafeArea() {
        let insets = EdgeInsets(top: 0, leading: 62, bottom: 20, trailing: 62)
        #expect(TimerScreen.landscapeContentWidth(for: CGSize(width: 750, height: 382), safeAreaInsets: insets) == 812)
        #expect(TimerScreen.landscapeContentWidth(for: CGSize(width: 667, height: 375), safeAreaInsets: EdgeInsets()) == 667)
    }

    @Test func landscapeColumnWidensOnNarrowCards() {
        let narrow = TimerScreen.landscapeColumnWidth(for: 667)
        #expect(narrow != nil)
        #expect(abs(narrow! - 667 * 0.42) < 0.01)
        #expect(narrow! > 667 / 3)
    }

    @Test func landscapeColumnKeepsThirdOnWideCards() {
        #expect(abs(TimerScreen.landscapeColumnWidth(for: 844)! - 844 / 3) < 0.01)
        #expect(abs(TimerScreen.landscapeColumnWidth(for: 700)! - 700 / 3) < 0.01)
        #expect(TimerScreen.landscapeColumnWidth(for: 0) == nil)
        #expect(TimerScreen.landscapeColumnWidth(for: -5) == nil)
    }

    @Test func durationRowStacksOnlyAtAccessibilitySizes() {
        #expect(!DurationRow.shouldStackDurations(for: .large))
        #expect(!DurationRow.shouldStackDurations(for: .xxxLarge))
        for size in [DynamicTypeSize.accessibility1, .accessibility2, .accessibility3, .accessibility4, .accessibility5] {
            #expect(DurationRow.shouldStackDurations(for: size))
        }
    }

    @Test func historyEmptySpacingFollowsHeight() {
        #expect(HistoryScreen.emptyTopPadding(forHeight: 800) == 96)
        #expect(HistoryScreen.emptyTopPadding(forHeight: 300) == 36)
        #expect(HistoryScreen.emptyTopPadding(forHeight: 100) == 24)
        #expect(HistoryScreen.emptyTopPadding(forHeight: 0) == 24)
        #expect(HistoryScreen.emptyTopPadding(forHeight: -5) == 24)
        #expect(HistoryScreen.emptyTopPadding(forHeight: 2000) == 120)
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

// Pins the AP116 decision: the prominent Start/Pause/Resume label must
// clear WCAG AA 4.5:1 on every phase tint in both appearances. White
// reached only ~2.9:1 on signal red and ~1.5-1.6:1 on mint/ticket in dark
// mode, so the shipped label is black (7.0/13.5/14.1:1).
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

// Pins the R49-U02 decision: the Task composer Add label is derived from
// the actual signal fill, not the scheme alone. White on signal is the
// 2.98:1 baseline failure; the shipped label is black at ~7.0:1 and
// matches the prominent timer foreground in both appearances.
@Suite("Task composer contrast")
struct TaskComposerContrastTests {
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

    @Test func composerLabelDerivesBlackFromSignalFill() {
        #expect(PomodoroughTheme.taskComposerLabelSRGB() == (red: 0.0, green: 0.0, blue: 0.0))
    }

    @Test func composerLabelClearsAAOnSignalFill() {
        #expect(ratio(label: PomodoroughTheme.taskComposerLabelSRGB(), fill: PomodoroughTheme.signalSRGB) >= 4.5)
    }

    @Test func composerLabelMatchesProminentTimerForeground() {
        for appearance in [PomodoroughTheme.Appearance.light, .dark] {
            #expect(PomodoroughTheme.taskComposerLabelSRGB() == PomodoroughTheme.prominentLabelSRGB(for: appearance))
        }
    }

    @Test func whiteOnSignalIsBaselineFailure() {
        let white = (red: 1.0, green: 1.0, blue: 1.0)
        #expect(ratio(label: white, fill: PomodoroughTheme.signalSRGB) < 4.5)
    }
}

// Pins the R48-AP08 decision: secondary labels are chosen from the actual
// button fill, not the scheme alone. The iOS 18 dark fallback was white on
// sky at 1.23:1; the shipped fallback label is black in both appearances.
// Glass secondaries keep white in dark and black in light, each picked
// from the measured composite fill. Increase Contrast headroom comes from
// the 9:1+ margins, and large text keeps the same pairs.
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

    @Test func fallbackSelectorPicksBlackFromSkyFill() {
        for appearance in [PomodoroughTheme.Appearance.light, .dark] {
            let label = PomodoroughTheme.secondaryFallbackLabelSRGB(for: appearance)
            #expect(label == (red: 0.0, green: 0.0, blue: 0.0))
        }
    }

    @Test func glassLabelsClearAAOnCompositeFills() {
        let darkLabel = PomodoroughTheme.glassSecondaryLabelSRGB(for: .dark)
        #expect(darkLabel == (red: 1.0, green: 1.0, blue: 1.0))
        #expect(ratio(label: darkLabel, fill: PomodoroughTheme.glassSecondaryDarkFillSRGB) >= 4.5)
        let lightLabel = PomodoroughTheme.glassSecondaryLabelSRGB(for: .light)
        #expect(lightLabel == (red: 0.0, green: 0.0, blue: 0.0))
        #expect(ratio(label: lightLabel, fill: PomodoroughTheme.glassSecondaryLightFillSRGB) >= 4.5)
    }

    @Test func auditSourceMatchesShippedSecondaryFills() {
        #expect(abs(PomodoroughTheme.skySRGB.red - 220.0 / 255) < 0.0001)
        #expect(abs(PomodoroughTheme.skySRGB.green - 234.0 / 255) < 0.0001)
        #expect(abs(PomodoroughTheme.skySRGB.blue - 241.0 / 255) < 0.0001)
        let dark = PomodoroughTheme.glassSecondaryDarkFillSRGB
        #expect(abs(dark.red - (23.0 * 0.84 + 247.0 * 0.16) / 255) < 0.0001)
        #expect(abs(dark.green - (36.0 * 0.84 + 248.0 * 0.16) / 255) < 0.0001)
        #expect(abs(dark.blue - (48.0 * 0.84 + 242.0 * 0.16) / 255) < 0.0001)
        let light = PomodoroughTheme.glassSecondaryLightFillSRGB
        #expect(light == PomodoroughTheme.porcelainSRGB)
    }
}

// Pins the R56-AP05 decision: compact portrait dial width and compact
// landscape/macOS dial height derive proportionally from measured container
// geometry instead of hardcoded 270pt / 120pt constants.
@Suite("Compact dial sizing")
struct CompactDialSizingTests {
    private static let horizontalInsets =
        2 * (TimerPortraitSpacing.screenMargin + TimerPortraitSpacing.compactControlInset)

    @Test(arguments: [
        CGSize(width: 320, height: 568),
        CGSize(width: 320, height: 500),
        CGSize(width: 320, height: 420),
    ])
    func narrow320ptWidthsNeverExceedInnerCardWidth(container: CGSize) {
        let innerWidth = container.width - Self.horizontalInsets
        let maxWidth = TimerMachineCard.compactPortraitDialMaxWidth(for: container)
        #expect(maxWidth != nil)
        #expect(maxWidth! > 0)
        #expect(maxWidth! <= innerWidth)
        #expect(maxWidth! <= container.height * TimerMachineCard.compactPortraitDialHeightFraction + 0.01)
    }

    @Test func narrow320ptClampsToInnerWidthInsteadOfOverflowing() {
        // 320 - 2 * (16 + 14) = 260pt inner width; 568 * 0.48 = 272.64pt,
        // so the bound clamps to 260pt instead of the old 270pt overflow.
        let clamped = TimerMachineCard.compactPortraitDialMaxWidth(for: CGSize(width: 320, height: 568))
        #expect(clamped == 260)
        // Ultra-narrow containers below the insets floor at zero.
        let ultraNarrow = TimerMachineCard.compactPortraitDialMaxWidth(for: CGSize(width: 50, height: 400))
        #expect(ultraNarrow == 0)
    }

    @Test func iPhoneSE2PortraitUsesProportionalCompactDial() {
        // iPhone SE 2 (375x667) leaves ~547pt visible between nav and tab bars.
        let visibleSE2 = CGSize(width: 375, height: 547)
        #expect(TimerScreen.usesCompactDial(for: visibleSE2))
        #expect(!TimerScreen.usesCompactDial(for: visibleSE2, usesAccessibleLayout: true))
        let maxWidth = TimerMachineCard.compactPortraitDialMaxWidth(for: visibleSE2)
        #expect(maxWidth != nil)
        #expect(abs(maxWidth! - 547 * TimerMachineCard.compactPortraitDialHeightFraction) < 0.01)
        #expect(maxWidth! < visibleSE2.width - Self.horizontalInsets)

        // Even at full 375x667 bounds, width stays capped at the 315pt inner card width.
        let fullSE2 = CGSize(width: 375, height: 667)
        #expect(TimerMachineCard.compactPortraitDialMaxWidth(for: fullSE2) == 315)
    }

    @Test func iPhone12MiniPortraitKeepsFullDialUnlessHeightDrops() {
        // iPhone 12 mini (375x812) has ~635pt visible portrait height.
        let visible12Mini = CGSize(width: 375, height: 635)
        #expect(!TimerScreen.usesCompactDial(for: visible12Mini))
        #expect(!TimerScreen.usesCompactDial(for: CGSize(width: 375, height: 812)))

        // When docked controls or split view drop height under 600pt, sizing scales proportionally.
        let shortened = CGSize(width: 375, height: 580)
        #expect(TimerScreen.usesCompactDial(for: shortened))
        let maxWidth = TimerMachineCard.compactPortraitDialMaxWidth(for: shortened)
        #expect(maxWidth != nil)
        #expect(abs(maxWidth! - 580 * TimerMachineCard.compactPortraitDialHeightFraction) < 0.01)
        #expect(maxWidth! <= shortened.width - Self.horizontalInsets)
    }

    @Test func proMaxPortraitKeepsFullDialAndScalesProportionallyWhenBound() {
        let visibleProMax = CGSize(width: 430, height: 755)
        #expect(!TimerScreen.usesCompactDial(for: visibleProMax))
        #expect(!TimerScreen.usesCompactDial(for: CGSize(width: 430, height: 932)))

        let proMaxBound = TimerMachineCard.compactPortraitDialMaxWidth(for: visibleProMax)
        let se2Bound = TimerMachineCard.compactPortraitDialMaxWidth(for: CGSize(width: 375, height: 547))
        #expect(proMaxBound != nil && se2Bound != nil)
        #expect(proMaxBound! > se2Bound!)
        #expect(proMaxBound! <= visibleProMax.width - Self.horizontalInsets)
    }

    @Test func compactMacOSDialHeightScalesWithHeightAndRespectsAspectRatio() {
        let compactWindow = TimerMachineCard.compactDialHeight(for: CGSize(width: 600, height: 320))
        let tallerWindow = TimerMachineCard.compactDialHeight(for: CGSize(width: 800, height: 500))
        #expect(abs(compactWindow - 120) < 0.01)
        #expect(abs(tallerWindow - 187.5) < 0.01)
        #expect(tallerWindow > compactWindow)

        // Narrow window caps height by width / compactDialAspectRatio so the dial stays wide.
        let narrowTall = TimerMachineCard.compactDialHeight(for: CGSize(width: 270, height: 500))
        #expect(abs(narrowTall - 270 / TimerMachineCard.compactDialAspectRatio) < 0.01)
        #expect(narrowTall < 500 * TimerMachineCard.compactDialHeightFraction)
    }

    @Test(arguments: [
        CGSize.zero,
        CGSize(width: 0, height: 547),
        CGSize(width: 375, height: 0),
        CGSize(width: -10, height: 547),
        CGSize(width: 375, height: -10),
    ])
    func unmeasuredContainerSizesReturnNilPortraitBoundAndZeroCompactHeight(size: CGSize) {
        #expect(TimerMachineCard.compactPortraitDialMaxWidth(for: size) == nil)
        #expect(TimerMachineCard.compactDialHeight(for: size) == 0)
    }
}

// Pins the R56-AP08 fixes: portrait tab hiding never attaches a competing
// simultaneous TapGesture to the ScrollView (only the non-interactive dial and
// leading Show tabs button reveal tabs), and narrow 375pt iOS toolbars swap the
// leading `.navigation` slot to an icon-only Show tabs button instead of
// crowding `.topBarTrailing` beside Account.
@Suite("Portrait timer tabs and toolbar")
struct PortraitTimerTabsAndToolbarTests {
    @Test func eligibilityRequiresPortraitCompactWidthFullDialAndHealthyStandardUI() {
        #expect(PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .regular,
            usesCompactDial: false, voiceOverEnabled: false,
            usesAccessibleType: false, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .regular, vertical: .regular,
            usesCompactDial: false, voiceOverEnabled: false,
            usesAccessibleType: false, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .compact,
            usesCompactDial: false, voiceOverEnabled: false,
            usesAccessibleType: false, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .regular,
            usesCompactDial: true, voiceOverEnabled: false,
            usesAccessibleType: false, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .regular,
            usesCompactDial: false, voiceOverEnabled: true,
            usesAccessibleType: false, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .regular,
            usesCompactDial: false, voiceOverEnabled: false,
            usesAccessibleType: true, hasSyncAlert: false
        ))
        #expect(!PortraitTimerTabsState.isEligible(
            horizontal: .compact, vertical: .regular,
            usesCompactDial: false, voiceOverEnabled: false,
            usesAccessibleType: false, hasSyncAlert: true
        ))
    }

    @Test func focusStateTransitionsPreservePortraitTabToggling() {
        var state = PortraitTimerTabsState()
        #expect(!state.isTabBarHidden(running: false, eligible: true))
        #expect(!state.isTabBarHidden(running: true, eligible: true))

        state.handleRunningChange(running: true, eligible: true)
        #expect(state.isTabBarHidden(running: true, eligible: true))
        #expect(!state.isTabBarHidden(running: true, eligible: false))

        state.revealTabs()
        #expect(!state.isTabBarHidden(running: true, eligible: true))

        state.handleRunningChange(running: true, eligible: true)
        #expect(state.isTabBarHidden(running: true, eligible: true))
        state.resetForDisappear()
        #expect(!state.isTabBarHidden(running: true, eligible: true))

        state.handleRunningChange(running: true, eligible: false)
        #expect(!state.isTabBarHidden(running: true, eligible: true))
    }

    @Test @MainActor func leadingToolbarSwapsToCompactShowTabsWithoutCrowdingTrailing() {
        #expect(PrimaryRouteToolbarLayout.leadingItem(hasShowTabsAction: false) == .syncStatus)
        #expect(PrimaryRouteToolbarLayout.leadingItem(hasShowTabsAction: true) == .showTabs)
        #expect(PrimaryRouteShowTabsAction.accessibilityIdentifier == "timer.show-tabs")
        #expect(PrimaryRouteShowTabsAction.symbolName == "menubar.dock.rectangle")
        #expect(PrimaryRouteShowTabsAction.accessibilityLabel == "Show tabs")

        var revealed = false
        let action = PrimaryRouteShowTabsAction { revealed = true }
        action.perform()
        #expect(revealed)
    }

    @Test func portraitScrollRemovesCompetingSimultaneousTapAndTrailingToolbarItem() throws {
        let timerScreen = try sourceFile("Sources/Views/TimerScreen.swift")
        #expect(!timerScreen.contains(".simultaneousGesture("))
        #expect(!timerScreen.contains("ToolbarItem(placement: .topBarTrailing)"))
        #expect(timerScreen.contains(".environment(\\.primaryRouteShowTabsAction, portraitShowTabsAction)"))
        #expect(timerScreen.contains("onDialTap: tabsHidden ? { portraitTabs.revealTabs() } : nil"))
    }

    @Test func dialRevealGestureLivesOnlyOnNonInteractiveDialSection() throws {
        let timerCard = try sourceFile("Sources/Views/TimerMachineCard.swift")
        #expect(!timerCard.contains(".simultaneousGesture("))
        #expect(timerCard.contains("TapGesture().onEnded { onTap?() }"))
        #expect(timerCard.contains("isEnabled: onTap != nil"))
    }

    @Test func primaryRouteToolbarUsesLeadingIconOnlyShowTabsAndSingleTrailingAccount() throws {
        let toolbar = try sourceFile("Sources/Views/PrimaryRouteAccountToolbar.swift")
        #expect(!toolbar.contains("ToolbarItem(placement: .topBarTrailing)"))
        #expect(toolbar.components(separatedBy: "ToolbarItem(placement: .navigation)").count == 2)
        #expect(toolbar.components(separatedBy: "ToolbarItem(placement: .primaryAction)").count == 2)
        #expect(toolbar.contains(".labelStyle(.iconOnly)"))
        #expect(toolbar.contains(".accessibilityIdentifier(PrimaryRouteShowTabsAction.accessibilityIdentifier)"))
    }

    @Test func landscapeShowTabsLivesInsideControlColumn() throws {
        let timerScreen = try sourceFile("Sources/Views/TimerScreen.swift")
        let timerControls = try sourceFile("Sources/Views/TimerControls.swift")
        #expect(!timerScreen.contains("TimerShowChromeButton"))
        #expect(timerScreen.contains("onShowTabs: showsChrome ? nil : { showsChrome = true }"))
        #expect(timerScreen.contains("static let hideTabsIdentifier = \"timer.hide-tabs\""))
        #expect(timerScreen.contains(".padding(.trailing, -trailingSafeArea)"))
        #expect(timerControls.contains("showTabsButton(glass: glass, action: onShowTabs)"))
        #expect(timerControls.contains(".accessibilityIdentifier(PrimaryRouteShowTabsAction.accessibilityIdentifier)"))
    }

    private func sourceFile(_ relativePath: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }
}
