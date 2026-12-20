#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

// IOS27-21: the wide task table (open Duo, iPad) capped the title at two
// lines, so a long focus task title was cut off with free row width left
// and no other screen in that layout showed the whole title.
@MainActor
@Suite("Task row title wrapping")
struct TaskSummaryRowTitleWrapTests {
    // About 420 characters: more than three lines even if the title had
    // the whole 900 pt row, and inside the 512-byte title limit.
    private static let longTitle = Array(
        repeating: "Prepare the quarterly infrastructure review with the platform team and collect every open incident report",
        count: 4
    ).joined(separator: " ")

    @Test(arguments: [false, true])
    func wideTableRowShowsTheWholeLongTitle(isFocusTask: Bool) throws {
        let width: CGFloat = 900
        let oneLine = try rowHeight(title: "Deep work", isFocusTask: isFocusTask, width: width)
        let long = try rowHeight(title: Self.longTitle, isFocusTask: isFocusTask, width: width)
        let lineHeight = UIFont.preferredFont(forTextStyle: .body).lineHeight
        // The long title needs at least four lines at this width; the old
        // two-line cap added only one line to a one-line row.
        #expect(long - oneLine >= lineHeight * 1.5, "one line \(oneLine) pt, long title \(long) pt")
    }

    @Test(arguments: [false, true])
    func compactRowStaysDenseForSingleLineTask(isFocusTask: Bool) throws {
        let task = try #require(FocusTask(title: "Work"))
        let summary = TaskDailySummary(task: task, finishedPomodoros: 0, timeSpentMs: 0)
        let row = TaskSummaryRow(summary: summary, isFocusTask: isFocusTask, delete: {})
            .environment(\.horizontalSizeClass, .compact)
            .environment(\.dynamicTypeSize, .large)
        let host = UIHostingController(rootView: row)
        let size = host.sizeThatFits(in: CGSize(width: CGFloat(369), height: .greatestFiniteMagnitude))
        #expect(size.height >= 44, "compact row keeps 44pt touch floor: \(size)")
        #expect(size.height <= 64, "compact row should fit on one dense line: \(size)")
    }

    @Test func narrowRegularBoardKeepsBothFocusButtonsVisible() throws {
        let model = try InProcessUIHost.makeModel(tasks: ["Deep work", "Plan"])
        let board = TasksScreen(model: model, embedded: true)
            .environment(PendingTaskDeletion())
            .environment(\.horizontalSizeClass, .regular)
        let snapshot = try InProcessUIHost.render(board, size: CGSize(width: 340, height: 560))
        let buttons = try #require(RenderedImagePixels.bounds(
            in: CGRect(x: 0, y: 220, width: 340, height: 340), of: snapshot
        ) { r, g, b in r > 225 && g > 180 && b < 120 })
        #expect(buttons.height >= 88)
        #expect(buttons.width >= 43)
        #expect(buttons.maxX <= 340)
        #expect(snapshot.drawnTexts.contains("len:\("Deep work".count)"))
        #expect(snapshot.drawnTexts.contains("len:\("Plan".count)"))
    }

    private func rowHeight(title: String, isFocusTask: Bool, width: CGFloat) throws -> CGFloat {
        let task = try #require(FocusTask(title: title))
        let summary = TaskDailySummary(task: task, finishedPomodoros: 2, timeSpentMs: 50 * 60_000)
        let row = TaskSummaryRow(summary: summary, isFocusTask: isFocusTask, delete: {})
            .environment(\.horizontalSizeClass, .regular)
            .environment(\.dynamicTypeSize, .large)
        let host = UIHostingController(rootView: row)
        return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }
}
#endif

#if os(iOS) || os(macOS)
import Foundation
import Testing
@testable import Pomodorough

@MainActor
@Suite("Task board persistence")
struct TaskBoardPersistenceTests {
    @Test func boardOrderAndDoneStayScopedToInjectedDefaultsAndClearCleanly() async throws {
        let suite = "PomodoroughTests.TaskBoard.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults)
        #expect(await model.addTask("Alpha"))
        #expect(await model.addTask("Beta"))
        let ids = model.tasks.map(\.id)
        try #require(ids.count == 2)
        let reversed = Array(ids.reversed())

        model.setTaskBoardOrder(reversed)
        model.toggleTaskBoardDone(ids[0])
        #expect(model.taskBoardOrder == reversed)
        #expect(model.taskBoardDone == [ids[0]])
        #expect(defaults.string(forKey: "taskBoardOrder") == reversed.map(\.uuidString).joined(separator: ","))
        #expect(defaults.string(forKey: "taskBoardDone") == ids[0].uuidString)
        #expect(DefaultStorageLocation.defaults.string(forKey: "taskBoardOrder") == nil)

        model.clearTaskBoardPreferences()
        #expect(model.taskBoardOrder.isEmpty)
        #expect(model.taskBoardDone.isEmpty)
        #expect(defaults.object(forKey: "taskBoardOrder") == nil)
        #expect(defaults.object(forKey: "taskBoardDone") == nil)
    }

    @Test func deletingTaskPrunesBoardOrderAndDone() async throws {
        let suite = "PomodoroughTests.TaskBoardPrune.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let model = AppModel(defaults: defaults)
        #expect(await model.addTask("Keep"))
        #expect(await model.addTask("Drop"))
        let keepID = try #require(model.tasks.first { $0.title == "Keep" }?.id)
        let dropID = try #require(model.tasks.first { $0.title == "Drop" }?.id)

        model.setTaskBoardOrder([dropID, keepID])
        model.toggleTaskBoardDone(dropID)
        await model.deleteTask(id: dropID)

        #expect(model.taskBoardOrder == [keepID])
        #expect(model.taskBoardDone.isEmpty)
        #expect(defaults.string(forKey: "taskBoardOrder") == keepID.uuidString)
        #expect(defaults.string(forKey: "taskBoardDone") == "")
    }
}
#endif
