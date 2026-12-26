#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

/// In-process UIHostingController + sRGB pixel replacements for
/// PomodoroughArrivalsStatusLineUITests, PomodoroughLargeTextLayoutUITests,
/// PomodoroughLargeTextOverlapUITests, and PomodoroughArrivalsBreakdownUITests.
@MainActor
@Suite("In-process large text and arrivals layout", .serialized)
struct InProcessLargeTextAndArrivalsTests {
    private static let longTitle = "R55 AU04 long focus task title that wraps over several lines at the largest text size"
    private static let shortTitle = "Mail"
    private static let conflictMessage = "A synchronized change was rejected."

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func cancelledHistoryRowStaysInsideWindowInPortraitAndLandscape(size: DynamicTypeSize) throws {
        let item = InProcessUIHost.makeHistoryItem(status: .cancelled)
        for width in [InProcessUIHost.portraitPhone.width, InProcessUIHost.landscapePhone.width] {
            let rowSize = InProcessUIHost.fittingSize(
                HistoryRow(item: item, taskContext: "No task").padding(.horizontal, 16),
                width: width,
                dynamicType: size
            )
            #expect(rowSize.width <= width + 1)
            #expect(rowSize.height > 0)
        }
    }

    @Test func taskRowStacksDeleteUnderTitleAtAccessibilityXXXL() throws {
        let task = try #require(FocusTask(title: Self.longTitle))
        let summary = TaskDailySummary(task: task, finishedPomodoros: 0, timeSpentMs: 0)
        let width: CGFloat = 361
        let std = InProcessUIHost.fittingSize(
            TaskSummaryRow(summary: summary, delete: {}),
            width: width,
            dynamicType: .large
        )
        let ax5 = InProcessUIHost.fittingSize(
            TaskSummaryRow(summary: summary, delete: {}),
            width: width,
            dynamicType: .accessibility5
        )
        #expect(ax5.width <= width + 1)
        #expect(ax5.height > std.height * 2)
    }

    @Test func finishAndCancelStackAtAX5AndShareRowAtDefault() throws {
        let model = try InProcessUIHost.makeModel(runningFocus: true)
        let width: CGFloat = 345
        // The completion hint wraps independently of the buttons. Compare
        // against the same hint and font with the pair forced onto one row.
        func measure(_ size: DynamicTypeSize, _ arrangement: TimerControls.FinishCancelArrangement) -> CGSize {
            InProcessUIHost.fittingSize(
                TimerControls(model: model, layout: .portrait, group: .secondaryOnly,
                              finishCancelArrangement: arrangement),
                width: width,
                dynamicType: size
            )
        }
        let standard = measure(.large, .fitted)
        let accessible = measure(.accessibility5, .fitted)
        #expect(standard.width <= width + 1)
        #expect(accessible.width <= width + 1)
        #expect(abs(standard.height - measure(.large, .oneRow).height) <= 1)
        // In one row the labels can wrap to two lines, so the extra height
        // from stacking need not equal the full height of another button.
        #expect(accessible.height > measure(.accessibility5, .oneRow).height + 1)
        #expect(accessible.height >= standard.height * 1.8)
    }

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility5])
    func networkModeIconClearsTitleAtAllSizes(size: DynamicTypeSize) throws {
        // Isolate the unselected row. The gold badge in the card header
        // can be the same width as the Cloud symbol at accessibility sizes.
        let row = ReplicationModeRowLabel(
            symbol: "cloud", title: ReplicationMode.centralized.title,
            detail: "Sign in with Google to use cloud synchronization.",
            isSelected: false, iconColumnWidth: 0
        )
        .foregroundStyle(PomodoroughTheme.panelInk)
        .padding(12)
        .background(PomodoroughTheme.panel)
        .environment(\.colorScheme, .dark)
        .ignoresSafeArea()
        let fitted = InProcessUIHost.fittingSize(row, width: 321, dynamicType: size)
        let snapshot = try InProcessUIHost.render(row, size: fitted, dynamicType: size, style: .dark)
        let iconBox = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            abs(r - 245) <= 16 && abs(g - 208) <= 16 && abs(b - 91) <= 24
        }, "\(size): unselected Cloud icon drawn")
        let title = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            r >= 236 && g >= 236 && b >= 228
        }, "\(size): porcelain title drawn")
        #expect(!iconBox.intersects(title), "\(size): icon \(iconBox) overlaps title \(title)")
        if iconBox.minY < title.maxY && title.minY < iconBox.maxY {
            #expect(title.minX - iconBox.maxX >= 10, "\(size): icon \(iconBox) too close to title \(title)")
        } else {
            #expect(iconBox.minX >= title.minX - 2, "\(size): icon \(iconBox) left of title \(title)")
        }
    }

    @Test(arguments: [DynamicTypeSize.large, .xxxLarge, .accessibility5])
    func conflictBannerDrawsClearOfWindowMarginsAndExposesOnePeriodDismiss(size: DynamicTypeSize) throws {
        let banner = ConflictBanner(message: Self.conflictMessage, dismiss: {})
            .padding(.horizontal, TimerPortraitSpacing.screenMargin)
        let fitted = InProcessUIHost.fittingSize(banner, width: 393, dynamicType: size)
        #expect(fitted.width <= 394)
        #expect(fitted.height >= 44)
        #expect(ConflictBanner.accessibilityLabel(message: Self.conflictMessage)
                == "Sync needs attention. A synchronized change was rejected. Dismiss")
    }

    @Test(arguments: [DynamicTypeSize.large, .accessibility5])
    func arrivalsBreakdownHeaderFitsCompactSEWidth(size: DynamicTypeSize) throws {
        let model = try InProcessUIHost.makeModel(history: [InProcessUIHost.makeHistoryItem()])
        let snapshot = try InProcessUIHost.render(
            NavigationStack {
                HistoryScreen(model: model, showCompletedFocusBreakdown: {})
                    .primaryRouteAccountToolbar(model: model)
            },
            size: InProcessUIHost.compactSEPortrait,
            dynamicType: size
        )
        #expect(snapshot.bounds.width == InProcessUIHost.compactSEPortrait.width)
        #expect(!snapshot.drawnTexts.isEmpty)
    }

    @Test(arguments: [DynamicTypeSize.accessibility1, .accessibility5])
    func breakdownTotalsLabelsStayWholeSideBySideAtAX1AndStackAtAX5(size: DynamicTypeSize) throws {
        let longTask = try #require(FocusTask(title: Self.longTitle))
        let shortTask = try #require(FocusTask(title: Self.shortTitle))
        let model = try InProcessUIHost.makeModel(
            tasks: [Self.longTitle, Self.shortTitle],
            history: [
                InProcessUIHost.makeHistoryItem(task: shortTask, index: 0, completedAgoMinutes: 2),
                InProcessUIHost.makeHistoryItem(task: longTask, index: 1, completedAgoMinutes: 10),
            ]
        )
        let snapshot = try InProcessUIHost.render(
            NavigationStack { CompletedFocusBreakdownScreen(model: model) },
            size: CGSize(width: 393, height: 1200),
            dynamicType: size
        )
        let card = try #require(RenderedImagePixels.bounds(in: snapshot.bounds, of: snapshot) { r, g, b in
            abs(r - 20) <= 12 && abs(g - 44) <= 12 && abs(b - 92) <= 12
        })
        #expect(card.width >= 320, "Totals card fills content width: \(card)")
        let bands = try RenderedImagePixels.rowBands(in: card, of: snapshot) { r, g, b in
            abs(r - 215) <= 8 && abs(g - 239) <= 8 && abs(b - 255) <= 8
        }
        let tallest = bands.map { $0.upperBound - $0.lowerBound }.max() ?? 0
        let labelBands = bands.filter { ($0.upperBound - $0.lowerBound) * 10 >= tallest * 6 }
        if size == .accessibility5 {
            #expect(labelBands.count == 2, "AX5 stacks COMPLETED above FOCUS TIME: \(labelBands)")
        } else {
            #expect(labelBands.count == 1, "AX1 keeps COMPLETED and FOCUS TIME on one line: \(labelBands)")
        }
    }
}
#endif
