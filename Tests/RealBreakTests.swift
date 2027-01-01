import SwiftUI
import Testing
@testable import Pomodorough

@MainActor
@Suite("Real breaks")
struct RealBreakTests {
    @Test func suggestionFollowsTheByteSumInTableOrder() {
        #expect(BreakSuggestion.allCases == [.stand, .drink, .lookFar])
        #expect(BreakSuggestion.pick(forTimerID: "") == .stand)
        #expect(BreakSuggestion.pick(forTimerID: "a") == .drink) // 97 % 3 == 1
        #expect(BreakSuggestion.pick(forTimerID: "b") == .lookFar) // 98 % 3 == 2
        #expect(BreakSuggestion.pick(forTimerID: "abc") == .stand) // 294 % 3 == 0
        #expect(BreakSuggestion.pick(forTimerID: "é") == .drink) // 0xC3 + 0xA9 == 364
    }

    @Test func suggestionsShowOnlyDuringBreaks() {
        let focus = TestFixtures.timer(status: .running, elapsed: 0, phase: .focus, timerID: "a")
        let rest = TestFixtures.timer(status: .running, elapsed: 0, phase: .shortBreak, timerID: "a")
        let long = TestFixtures.timer(status: .paused, elapsed: 0, phase: .longBreak, timerID: "b")
        #expect(BreakSuggestion.current(for: nil) == nil)
        #expect(BreakSuggestion.current(for: focus) == nil)
        #expect(BreakSuggestion.current(for: rest) == .drink)
        #expect(BreakSuggestion.current(for: long) == .lookFar)
        #expect(BreakSuggestion.stand.text == "Stand up. Stretch.")
        #expect(BreakSuggestion.drink.text == "Drink some water.")
        #expect(BreakSuggestion.lookFar.text == "Look at something far away.")
    }

    @Test func nightUsesTheBreakSkyUnlessContrastIsIncreased() throws {
        #expect(BreakNight.theme(for: nil, contrast: .standard) == nil)
        #expect(BreakNight.theme(for: .focus, contrast: .standard) == nil)
        #expect(BreakNight.theme(for: .shortBreak, contrast: .increased) == nil)
        let short = try #require(BreakNight.theme(for: .shortBreak, contrast: .standard))
        let long = try #require(BreakNight.theme(for: .longBreak, contrast: .standard))
        #expect(short.page == DialSpec.shortBreak.page)
        #expect(long.page == DialSpec.longBreak.page)
        #expect(TimerBackdrop.bottomEdgeColor(for: .dark, night: short) == DialSpec.shortBreak.page.color)
        #expect(TimerBackdrop.bottomEdgeColor(for: .light, night: long) == DialSpec.longBreak.page.color)
        #expect(TimerBackdrop.nightColors(short) == [short.page.color, short.surface.color, short.page.color])
        #expect(BreakNight.effectivePhase(activeTimer: nil, backToItBreakPhase: .shortBreak) == .shortBreak)
        #expect(BreakNight.effectivePhase(activeTimer: nil, backToItBreakPhase: .longBreak) == .longBreak)
        #expect(BreakNight.effectivePhase(activeTimer: nil, backToItBreakPhase: .focus) == nil)
        let runningFocus = TestFixtures.timer(status: .running, elapsed: 0, phase: .focus, timerID: "f")
        #expect(BreakNight.effectivePhase(activeTimer: runningFocus, backToItBreakPhase: .shortBreak) == .focus)
    }

    @Test func nightFollowsTheDialTransitionUnlessMotionIsReduced() {
        #expect(BreakNight.animation(reduceMotion: true) == nil)
        #expect(BreakNight.animation(reduceMotion: false) != nil)
    }

    @Test func finishedBreaksAskOnEveryTabAndFocusKeepsItsSummary() {
        let rest = TestFixtures.history(id: "rest", phase: .shortBreak, durationMs: 60_000,
                                        elapsedMs: 60_000, date: TestFixtures.anchor)
        let skipped = TestFixtures.history(id: "skip", phase: .longBreak, status: "cancelled",
                                           durationMs: 60_000, elapsedMs: 1_000, date: TestFixtures.anchor)
        let history = [skipped, rest]
        for tab in [MainTab.today, .mountains, .settings] {
            #expect(SessionFeedback.completion(for: "rest", in: history, on: tab)?.id == rest.id)
            #expect(SessionFeedback.visibleSummary(for: rest.id, in: history, on: tab)?.id == rest.id)
            #expect(SessionFeedback.completion(for: "skip", in: history, on: tab) == nil)
        }
    }

    @Test func finishedBreakTakesTheTimerControlsAndSitsAboveOtherPages() {
        let rest = TestFixtures.history(id: "rest", phase: .shortBreak, durationMs: 60_000,
                                        elapsedMs: 60_000, date: TestFixtures.anchor)
        let focus = TestFixtures.history(id: "focus", phase: .focus, durationMs: 60_000,
                                         elapsedMs: 60_000, date: TestFixtures.anchor)
        #expect(SessionFeedback.placement(for: rest, on: .today) == .timerControls)
        #expect(SessionFeedback.placement(for: rest, on: .today, role: .remote) == .pageTop)
        #expect(SessionFeedback.placement(for: rest, on: .today, role: .dial) == .pageTop)
        #expect(SessionFeedback.placement(for: focus, on: .today) == nil)
        #expect(SessionFeedback.placement(for: nil, on: .today) == nil)
        for tab in [MainTab.mountains, .settings] {
            #expect(SessionFeedback.placement(for: rest, on: tab) == .pageTop)
            #expect(SessionFeedback.placement(for: focus, on: tab) == .pageTop)
        }
    }

    @Test func questionReplacesTheControlsOnlyWhileNoTimerRuns() {
        #expect(TimerControlSet.resolve(offerPresent: true, isTimerActive: false) == .backToIt)
        #expect(TimerControlSet.resolve(offerPresent: true, isTimerActive: true) == .timer)
        #expect(TimerControlSet.resolve(offerPresent: false, isTimerActive: false) == .timer)
        #expect(TimerControlSet.resolve(offerPresent: false, isTimerActive: true) == .timer)
    }

    @Test func acceptingTheOfferStartsFocusAndClearsTheQuestion() throws {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        let task = try #require(FocusTask(title: "Plan sprint"))
        state.tasks = [task]
        state.knownTasks = [task]
        let fixture = try TimerControlFixture(state: state, now: TimerControlFixture.launchDate)
        defer { fixture.cleanUp() }
        var dismissed = 0
        var chose = 0
        let offer = BackToItOffer(historyID: "rest", dismiss: { dismissed += 1 }, chooseTask: { chose += 1 })
        #expect(fixture.model.selectPhase(.shortBreak, from: .timerControls))
        offer.accept(task: task.id, model: fixture.model)
        #expect(fixture.model.activeTimer?.phase == .focus)
        #expect(dismissed == 1)
        offer.accept(task: task.id, model: fixture.model)
        #expect(dismissed == 1, "a refused continue keeps the question")
        #expect(chose == 0)
    }

    @Test func continueTitleNamesTheTask() {
        #expect(BackToItOffer.continueTitle(task: "Plan sprint") == "Continue Plan sprint")
        #expect(BackToItOffer.continueTitle(task: nil) == "Continue")
    }

    @Test func continueStartsFocusOnTheChosenTask() throws {
        var state = TimerControlFixture.state(seededTimerStatus: nil)
        let first = try #require(FocusTask(title: "First"))
        let second = try #require(FocusTask(title: "Second"))
        state.tasks = [first, second]
        state.knownTasks = [first, second]
        let fixture = try TimerControlFixture(state: state, now: TimerControlFixture.launchDate)
        defer { fixture.cleanUp() }
        let model = fixture.model
        #expect(model.selectPhase(.shortBreak, from: .timerControls))
        #expect(model.activeTimer == nil)
        #expect(model.continueFocus(on: second.id))
        #expect(model.activeTimer?.phase == .focus)
        #expect(model.activeTimer?.taskId == second.id.uuidString.lowercased())
        #expect(!model.continueFocus(on: first.id))
        #expect(model.activeTimer?.taskId == second.id.uuidString.lowercased())
    }
}
