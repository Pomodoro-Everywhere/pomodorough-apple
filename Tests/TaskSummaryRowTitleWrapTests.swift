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
