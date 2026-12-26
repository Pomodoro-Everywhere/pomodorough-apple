import Foundation
import Testing
@testable import Pomodorough

@Suite("Today SharedCore contract", .sentryCaptureScope)
struct TodayCoreContractTests {
    private struct FixtureFile: Decodable {
        let schemaVersion: Int
        let cases: [FixtureCase]
    }

    private struct FixtureCase: Decodable {
        let name: String
        let operation: String
        let input: JSONValue
        let output: JSONValue?
        let error: String?
    }

    private enum JSONValue: Codable, Equatable, Sendable {
        case null
        case bool(Bool)
        case int(Int64)
        case double(Double)
        case string(String)
        case array([JSONValue])
        case object([String: JSONValue])

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if single.decodeNil() {
                self = .null
            } else if let value = try? single.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? single.decode(Int64.self) {
                self = .int(value)
            } else if let value = try? single.decode(Double.self) {
                self = .double(value)
            } else if let value = try? single.decode(String.self) {
                self = .string(value)
            } else if let value = try? single.decode([JSONValue].self) {
                self = .array(value)
            } else {
                self = .object(try single.decode([String: JSONValue].self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case .null: try single.encodeNil()
            case .bool(let value): try single.encode(value)
            case .int(let value): try single.encode(value)
            case .double(let value): try single.encode(value)
            case .string(let value): try single.encode(value)
            case .array(let value): try single.encode(value)
            case .object(let value): try single.encode(value)
            }
        }
    }

    @Test func allTodayFixtureCasesMatchBundledCore() throws {
        let fixture = try loadFixture()
        let core = try SharedCore.bundled()
        #expect(fixture.schemaVersion == 1)
        #expect(fixture.cases.count == 30)

        for testCase in fixture.cases {
            try assertCaseMatches(testCase, core: core)
        }
    }

    @Test func typedStartParseBridgeMatchesContract() throws {
        let core = try SharedCore.bundled()
        let input = CoreStartParseInput(
            text: "50 taxes",
            tasks: [
                CoreStartParseTask(
                    id: "167a0fe5-9ab6-86f6-9c82-7b695782770d",
                    title: "Taxes",
                    done: false
                )
            ],
            selectedTaskId: nil,
            nextBreakPhase: .shortBreak,
            timerStatus: "idle"
        )

        let output = try core.parseStart(input)
        #expect(output.action == .startFocus)
        #expect(output.phase == .focus)
        #expect(output.plannedDurationMs == 3_000_000)
        #expect(output.openEnded == false)
        #expect(output.task?.title == "Taxes")
        #expect(output.task?.isNew == false)
    }

    @Test func typedBreakLengthBridgeMatchesContract() throws {
        let core = try SharedCore.bundled()
        let output = try core.breakLength(CoreBreakLengthInput(
            breakPhase: .longBreak,
            durationsMs: .defaults,
            history: []
        ))
        #expect(output == CoreBreakLengthOutput(schemaVersion: 1, durationMs: 900_000))
    }

    @Test func typedDayPlanAndMergeBridgeMatchContract() throws {
        let core = try SharedCore.bundled()
        let taskA = "167a0fe5-9ab6-86f6-9c82-7b695782770d"
        let taskB = "195bf367-ce30-8562-a566-c7d576060e49"
        let planOut = try core.planDay(CorePlanDayInput(
            today: "2026-12-23",
            tasks: [
                CorePlanDayTask(id: taskA, done: false),
                CorePlanDayTask(id: taskB, done: false),
            ],
            plans: [],
            change: CorePlanDayChange(
                changeId: "01a0219e-0800-4101-8000-000000000010",
                nowMs: 1_800_000_200_000,
                action: .plan(taskId: taskA, position: .first, anchorTaskId: nil)
            )
        ))
        #expect(planOut.today.map(\.taskId) == [taskA])
        #expect(planOut.later.map(\.taskId) == [taskB])
        #expect(planOut.edits.count == 1)

        let merged = try core.mergeTaskPlans(CoreTaskPlansInput(
            taskIds: [taskA, taskB],
            plans: [],
            changes: planOut.edits,
            nowMs: 1_800_000_200_000
        ))
        #expect(merged == planOut.plans)
    }

    @Test func typedLandscapeBridgeMatchesContract() throws {
        let core = try SharedCore.bundled()
        let start = try #require(APIDateCodec.parse("2026-12-21T19:00:00Z"))
        let end = try #require(APIDateCodec.parse("2026-12-22T19:00:00Z"))
        let output = try core.historyLandscape(CoreLandscapeInput(
            spans: [CoreLandscapeSpan(start: start, end: end)],
            history: []
        ))
        #expect(output.peaks.isEmpty)
        #expect(output.near == [CoreLandscapePoint(x: 0, y: 500), CoreLandscapePoint(x: 10_000, y: 500)])
        #expect(output.far == [CoreLandscapePoint(x: 0, y: 1_100), CoreLandscapePoint(x: 10_000, y: 1_100)])
    }

    private func assertCaseMatches(_ testCase: FixtureCase, core: SharedCore) throws {
        let inputJSON = try JSONEncoder().encode(testCase.input)
        if let expectedError = testCase.error {
            do {
                let _: JSONValue = try core.dispatch(testCase.operation, inputJSON: inputJSON, as: JSONValue.self)
                Issue.record("Expected error for \(testCase.name)")
            } catch SharedCoreError.core(let message) {
                #expect(message == expectedError, "Case \(testCase.name)")
            }
            return
        }
        let actual = try core.dispatch(testCase.operation, inputJSON: inputJSON, as: JSONValue.self)
        #expect(actual == testCase.output, "Case \(testCase.name)")
    }

    private func loadFixture() throws -> FixtureFile {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/today-v1.json")
        return try JSONDecoder().decode(FixtureFile.self, from: Data(contentsOf: url))
    }
}
