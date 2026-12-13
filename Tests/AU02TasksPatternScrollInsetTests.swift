import Foundation
import Testing
@testable import Pomodorough

// Pins R53-AU02 (F2): Tasks and Pattern scroll clearance goes through the
// AU02/AU03-shared tab-bar-measured helper, never the old fixed 80pt. SE2
// evidence pins the ruler: the XXXL tab bar measures 83pt portrait and 64pt
// landscape — both must clear content through the measured value, where the
// fixed inset covered the Tasks date row and the Pattern lower card only by
// luck. Also pins the helper's generic contract (zero at standard sizes,
// touch-minimum fallback unmeasured) since this is its only test suite.
@Suite("AU02 tasks pattern scroll inset")
struct AU02TasksPatternScrollInsetTests {
    @Test func standardSizesNeedNoInset() {
        #expect(TabBarScrollInset.bottom(safeBottom: 83, isAccessibilitySize: false) == 0)
        #expect(TabBarScrollInset.bottom(safeBottom: 0, isAccessibilitySize: false) == 0)
    }

    @Test func xxxlPortraitClearsMeasuredBar() {
        #expect(TabBarScrollInset.bottom(safeBottom: 83, isAccessibilitySize: true) == 83)
    }

    @Test func xxxlLandscapeClearsMeasuredBar() {
        #expect(TabBarScrollInset.bottom(safeBottom: 64, isAccessibilitySize: true) == 64)
    }

    @Test func unmeasuredBarFallsBackToTouchMinimum() {
        #expect(TabBarScrollInset.bottom(safeBottom: 0, isAccessibilitySize: true) == 44)
        #expect(TabBarScrollInset.minimumClearance == 44)
    }

    @Test func arrivalsEmptyBottomForwardsToSharedHelper() {
        #expect(HistoryScreen.emptyBottomInset(safeBottom: 83, isAccessibilitySize: true) == 83)
        #expect(HistoryScreen.emptyBottomInset(safeBottom: 64, isAccessibilitySize: true) == 64)
        #expect(HistoryScreen.emptyBottomInset(safeBottom: 0, isAccessibilitySize: true) == 44)
        #expect(HistoryScreen.emptyBottomInset(safeBottom: 83, isAccessibilitySize: false) == 0)
    }

    // R56-AP07: CompletedFocusBreakdownScreen is pushed inside the Arrivals
    // tab's NavigationStack under the floating tab bar, so it must wire the
    // same measured TabBarScrollInset.bottom helper as Tasks and Pattern.
    @Test func tabHostedScrollScreensWireMeasuredBottomInset() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Views")
        let expectedArgs = [
            "safeBottom:proxy.safeAreaInsets.bottom",
            "isAccessibilitySize:dynamicTypeSize.isAccessibilitySize",
        ]
        for fileName in ["TasksScreen.swift", "ServicePatternScreen.swift", "CompletedFocusBreakdownScreen.swift"] {
            let source = try String(contentsOf: views.appending(path: fileName), encoding: .utf8)
            let code = CompactSwiftCode(source: source)
            let envCalls = code.calls(to: "Environment(").filter { $0.arguments == ["\\.dynamicTypeSize"] }
            #expect(!envCalls.isEmpty, "\(fileName) must read @Environment(\\.dynamicTypeSize)")
            let insetCalls = code.calls(to: "TabBarScrollInset.bottom(")
            #expect(insetCalls.count == 1, "\(fileName) must apply TabBarScrollInset.bottom")
            #expect(insetCalls.first?.arguments == expectedArgs, "\(fileName) must pass measured safe area and AX flag")
        }
        let historySource = try String(contentsOf: views.appending(path: "HistoryScreen.swift"), encoding: .utf8)
        let historyCode = CompactSwiftCode(source: historySource)
        #expect(historyCode.calls(to: "TabBarScrollInset.bottom(").count == 1)
    }
}
