#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Pomodorough

@Suite("Phase B visual capture", .serialized)
@MainActor
struct PhaseBScreenshotsTests {
    private static let envKey = "POMODOROUGH_CAPTURE_SHOTS_DIR"
    private static let phoneSize = CGSize(width: 390, height: 844)
    private static let wideSize = CGSize(width: 1180, height: 820)
    private static let anchor = Date(timeIntervalSince1970: 1_798_030_800) // 2026-12-23 13:00 UTC

    @Test func captureRequiredPhaseBScreenshotsWhenRequested() async throws {
        guard let dirPath = ProcessInfo.processInfo.environment[Self.envKey], !dirPath.isEmpty else {
            return
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let planned = try await makePlannedModel()
        let empty = makeCleanModel()
        let running = try await makeRunningFocusModel(flowOvertime: false)
        let flow = try await makeRunningFocusModel(flowOvertime: true)
        let breakModel = try await makeRunningBreakModel()
        let mountains = try await makeMountainsModel()

        try save(todayView(planned), size: Self.phoneSize, to: dir.appending(path: "today-planned.png"))
        try save(todayView(planned), size: Self.phoneSize, to: dir.appending(path: "today-above-fold.png"))
        try save(todayView(empty), size: Self.phoneSize, to: dir.appending(path: "today-empty.png"))
        try save(todayView(running), size: Self.phoneSize, to: dir.appending(path: "today-running-focus.png"))
        try save(todayView(flow), size: Self.phoneSize, to: dir.appending(path: "today-flow-after-zero.png"))
        try save(
            todayView(breakModel).modifier(BreakNightScheme(model: breakModel)),
            size: Self.phoneSize,
            style: .dark,
            to: dir.appending(path: "today-break.png")
        )
        try save(todayView(planned), size: Self.wideSize, to: dir.appending(path: "today-wide.png"))
        try save(todayView(planned), size: Self.phoneSize, style: .dark, to: dir.appending(path: "today-night.png"))
        try save(
            todayView(planned),
            size: Self.phoneSize,
            dynamicType: .accessibility3,
            to: dir.appending(path: "today-large-text.png")
        )
        try save(mountainsView(mountains, range: .day), size: Self.phoneSize, to: dir.appending(path: "mountains-day.png"))
        try save(mountainsView(mountains, range: .week), size: Self.phoneSize, to: dir.appending(path: "mountains-week.png"))
        try save(mountainsView(mountains, range: .year), size: Self.phoneSize, to: dir.appending(path: "mountains-year.png"))
    }

    private func todayView(_ model: AppModel) -> some View {
        TodayScreen(model: model, openMountains: {}, openSettings: {})
            .environment(PendingTaskDeletion())
    }

    private func mountainsView(_ model: AppModel, range: MountainsRange) -> some View {
        NavigationStack {
            MountainsScreen(model: model, openToday: {}, initialRange: range, initialAnchor: Self.anchor)
        }
    }

    private func save<V: View>(
        _ view: V,
        size: CGSize,
        dynamicType: DynamicTypeSize = .large,
        style: UIUserInterfaceStyle = .light,
        to url: URL
    ) throws {
        let snap = try InProcessUIHost.render(view, size: size, dynamicType: dynamicType, style: style, scale: 2)
        let data = try #require(UIImage(cgImage: snap.image).pngData())
        try data.write(to: url, options: .atomic)
    }

    private func makeCleanModel(now date: Date = anchor, seed: PersistedTimerState? = nil) -> AppModel {
        let suite = "shot-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        if let seed, let encoded = try? JSONEncoder.api.encode(seed) {
            defaults.set(encoded, forKey: PersistedStateLoader.storageKey)
        }
        return AppModel(defaults: defaults, now: { date }, uptime: { 100 })
    }

    private func makePlannedModel() async throws -> AppModel {
        let t1 = try #require(FocusTask(title: "Quarterly taxes"))
        let t2 = try #require(FocusTask(title: "Reply to landlord"))
        let t3 = try #require(FocusTask(title: "Review design notes"))
        let t4 = try #require(FocusTask(title: "Book dentist"))
        var state = PersistedTimerState.fresh()
        state.tasks = [t1, t2, t3, t4]
        state.knownTasks = state.tasks
        state.history = makeDayHistory(taskA: t1, taskB: t2)
        let model = makeCleanModel(seed: state)
        _ = model.planTask(t1.id, position: .last, on: Self.anchor)
        _ = model.setPlanEstimate(3, for: t1.id, on: Self.anchor)
        _ = model.planTask(t2.id, position: .last, on: Self.anchor)
        _ = model.setPlanEstimate(2, for: t2.id, on: Self.anchor)
        model.toggleTaskBoardDone(t4.id)
        return model
    }

    private func makeRunningFocusModel(flowOvertime: Bool) async throws -> AppModel {
        let task = try #require(FocusTask(title: "Write release notes"))
        let other = try #require(FocusTask(title: "Quarterly taxes"))
        let plannedMs: Int64 = 25 * 60_000
        let elapsedMs: Int64 = flowOvertime ? (29 * 60_000 + 12_000) : (11 * 60_000 + 20_000)
        var state = PersistedTimerState.fresh()
        state.tasks = [task, other]
        state.knownTasks = state.tasks
        state.selectedTaskID = task.id
        state.canonicalTimer = CanonicalTimer(
            id: "shot-focus",
            taskId: task.id.uuidString.lowercased(),
            phase: .focus,
            status: .running,
            plannedDurationMs: plannedMs,
            elapsedAtAnchorMs: elapsedMs,
            anchorAt: Self.anchor,
            lastIntent: nil,
            openEnded: flowOvertime ? true : nil,
            startedAt: Self.anchor.addingTimeInterval(-Double(elapsedMs) / 1_000)
        )
        let model = makeCleanModel(seed: state)
        _ = model.planTask(task.id, position: .first, on: Self.anchor)
        _ = model.planTask(other.id, position: .last, on: Self.anchor)
        return model
    }

    private func makeRunningBreakModel() async throws -> AppModel {
        let task = try #require(FocusTask(title: "Quarterly taxes"))
        var state = PersistedTimerState.fresh()
        state.tasks = [task]
        state.knownTasks = [task]
        state.canonicalTimer = CanonicalTimer(
            id: "shot-break-a",
            taskId: nil,
            phase: .shortBreak,
            status: .running,
            plannedDurationMs: 5 * 60_000,
            elapsedAtAnchorMs: 90_000,
            anchorAt: Self.anchor,
            lastIntent: nil,
            startedAt: Self.anchor.addingTimeInterval(-90)
        )
        let model = makeCleanModel(seed: state)
        _ = model.planTask(task.id, position: .first, on: Self.anchor)
        return model
    }

    private func makeMountainsModel() async throws -> AppModel {
        let t1 = try #require(FocusTask(title: "Quarterly taxes"))
        let t2 = try #require(FocusTask(title: "Design system"))
        var state = PersistedTimerState.fresh()
        state.tasks = [t1, t2]
        state.knownTasks = [t1, t2]
        state.history = makeDayHistory(taskA: t1, taskB: t2) + makeMultiMonthHistory(taskA: t1, taskB: t2)
        return makeCleanModel(seed: state)
    }

    private func makeDayHistory(taskA: FocusTask, taskB: FocusTask) -> [HistoryItem] {
        let s1Start = Self.anchor.addingTimeInterval(-3.5 * 3_600)
        let s1End = s1Start.addingTimeInterval(25 * 60)
        let b1End = s1End.addingTimeInterval(5 * 60)
        let s2Start = b1End.addingTimeInterval(15 * 60)
        let s2End = s2Start.addingTimeInterval(45 * 60)
        let s3Start = Self.anchor.addingTimeInterval(-40 * 60)
        let s3End = s3Start.addingTimeInterval(25 * 60)
        return [
            HistoryItem(id: "d1", timerId: "dt1", commandId: nil, taskId: taskA.id.uuidString.lowercased(), phase: .focus, status: "completed", plannedDurationMs: 1_500_000, completedAt: s1End, endedAt: s1End, elapsedMs: 1_500_000, startedAt: s1Start, startEstimated: false),
            HistoryItem(id: "d2", timerId: "dt2", commandId: nil, taskId: nil, phase: .shortBreak, status: "completed", plannedDurationMs: 300_000, completedAt: b1End, endedAt: b1End, elapsedMs: 300_000, startedAt: s1End, startEstimated: false),
            HistoryItem(id: "d3", timerId: "dt3", commandId: nil, taskId: taskB.id.uuidString.lowercased(), phase: .focus, status: "completed", plannedDurationMs: 1_500_000, completedAt: s2End, endedAt: s2End, elapsedMs: 2_700_000, openEnded: true, startedAt: s2Start, startEstimated: false),
            HistoryItem(id: "d4", timerId: "dt4", commandId: nil, taskId: taskA.id.uuidString.lowercased(), phase: .focus, status: "completed", plannedDurationMs: 1_500_000, completedAt: s3End, endedAt: s3End, elapsedMs: 1_500_000, startedAt: s3Start, startEstimated: false),
        ]
    }

    private func makeMultiMonthHistory(taskA: FocusTask, taskB: FocusTask) -> [HistoryItem] {
        let offsets: [(daysAgo: Double, minutes: Int64, task: FocusTask)] = [
            (1, 50, taskA), (1, 25, taskB), (2, 75, taskA), (4, 40, taskB), (5, 60, taskA),
            (35, 90, taskA), (70, 120, taskB), (110, 60, taskA), (160, 100, taskB), (220, 80, taskA),
        ]
        return offsets.enumerated().map { idx, entry in
            let end = Self.anchor.addingTimeInterval(-entry.daysAgo * 86_400 - Double(idx * 3_600))
            let start = end.addingTimeInterval(-Double(entry.minutes * 60))
            return HistoryItem(
                id: "m\(idx)", timerId: "mt\(idx)", commandId: nil,
                taskId: entry.task.id.uuidString.lowercased(), phase: .focus, status: "completed",
                plannedDurationMs: entry.minutes * 60_000, completedAt: end, endedAt: end,
                elapsedMs: entry.minutes * 60_000, startedAt: start, startEstimated: false
            )
        }
    }
}
#endif
