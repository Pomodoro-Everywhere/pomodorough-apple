import Foundation
import Testing
@testable import Pomodorough

@Suite("Typed start and Siri App Intent", .sentryCaptureScope)
@MainActor
struct TypedStartTests {
    @Test func previewAndExecutionStartFocusWithDurationAndExistingTask() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        #expect(await model.addTask("Taxes", selectForTimer: false))

        let parsed = try #require(model.parseTypedStart("50 taxes"))
        #expect(parsed.action == .startFocus)
        #expect(parsed.plannedDurationMs == 3_000_000)
        #expect(TypedStartPreview.text(for: parsed, model: model) == "Focus 50 min, Taxes")

        let executed = await model.executeTypedStart("50 taxes")
        #expect(executed?.action == .startFocus)
        let timer = try #require(model.activeTimer)
        #expect(timer.phase == .focus)
        #expect(timer.plannedDurationMs == 3_000_000)
        #expect(model.displayTask(for: timer)?.title == "Taxes")
        let taxesID = try #require(model.tasks.first { $0.title == "Taxes" }?.id)
        let lists = model.dayPlanLists()
        #expect(lists.today.contains { $0.taskId == taxesID.uuidString.lowercased() })
        #expect(!lists.later.contains { $0.taskId == taxesID.uuidString.lowercased() })
    }

    @Test func startFocusWithNewTaskPlacesItInTodayNotLater() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }

        let executed = await model.executeTypedStart("25 Write changelog")
        #expect(executed?.action == .startFocus)
        let taskID = try #require(model.tasks.first { $0.title == "Write changelog" }?.id)
        let lists = model.dayPlanLists()
        #expect(lists.today.map(\.taskId) == [taskID.uuidString.lowercased()])
        #expect(lists.later.isEmpty)
    }

    @Test func runningTimerQueuesNewFocusFirstWithoutInterrupting() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        #expect(await model.addTask("Taxes", selectForTimer: true))
        #expect(await model.addTask("Reply to landlord", selectForTimer: false))
        #expect(model.start())
        let runningID = try #require(model.activeTimer?.id)

        let parsed = try #require(model.parseTypedStart("50 reply"))
        #expect(parsed.action == .plan)
        #expect(parsed.position == .first)
        #expect(TypedStartPreview.text(for: parsed, model: model) == "Next: Reply to landlord")

        let laterWord = try #require(model.parseTypedStart("50 landlord"))
        let landlordID = try #require(model.tasks.first { $0.title == "Reply to landlord" }?.id)
        #expect(laterWord.matches.contains(landlordID.uuidString.lowercased()))

        let executed = await model.executeTypedStart("50 reply")
        #expect(executed?.action == .plan)
        #expect(model.activeTimer?.id == runningID)
        #expect(model.activeTimer?.status == .running)
        #expect(model.dayPlanLists().today.first?.taskId == landlordID.uuidString.lowercased())
    }

    @Test func doneMatchedTaskReopensBeforeStartingAndCoreCleansTitle() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        #expect(await model.addTask("Garden", selectForTimer: false))
        let gardenID = try #require(model.tasks.first { $0.title == "Garden" }?.id)
        model.setTaskBoardDone(true, id: gardenID)
        #expect(model.taskBoardDone.contains(gardenID))

        let executed = await model.executeTypedStart("flow garden")
        #expect(executed?.action == .startFocus)
        #expect(!model.taskBoardDone.contains(gardenID))
        #expect(model.activeTimer?.isOpenEnded == true)
        #expect(model.displayTask(for: try #require(model.activeTimer))?.title == "Garden")

        model.cancel()
        let cleaned = await model.executeTypedStart("+ \u{200B}Buy   milk\u{FEFF}")
        #expect(cleaned?.action == .plan)
        #expect(cleaned?.task?.title == "Buy milk")
        #expect(model.tasks.contains { $0.title == "Buy milk" })
    }

    @Test func startFocusAppIntentRoutesThroughCoreParser() async throws {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        model.registerStartFocusIntent()
        defer { StartFocusAppIntent.execute = nil }

        let intent = StartFocusAppIntent(text: "break 10")
        _ = try await intent.perform()
        let timer = try #require(model.activeTimer)
        #expect(timer.phase == .shortBreak)
        #expect(timer.plannedDurationMs == 600_000)

        let emptyIntent = StartFocusAppIntent(text: "   ")
        await #expect(throws: StartFocusIntentError.self) {
            _ = try await emptyIntent.perform()
        }
    }

    @Test func typedStartFieldSubmitDisablesBlankAndNoOpParses() {
        let (model, cleanup) = makeModel()
        defer { cleanup() }
        let blank = model.parseTypedStart("   ")
        #expect(blank?.action == CoreStartParseAction.none)
        #expect(!TypedStartField.canSubmit(parsed: blank, isBlocked: false))
        #expect(!TypedStartField.canSubmit(parsed: nil, isBlocked: false))
        let valid = model.parseTypedStart(" a ")
        #expect(TypedStartField.canSubmit(parsed: valid, isBlocked: false))
        #expect(!TypedStartField.canSubmit(parsed: valid, isBlocked: true))
    }

    private func makeModel() -> (AppModel, () -> Void) {
        let suite = "typed-start-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        let model = AppModel(
            defaults: defaults,
            now: { anchor },
            uptime: { 100 }
        )
        return (model, { defaults.removePersistentDomain(forName: suite) })
    }
}
