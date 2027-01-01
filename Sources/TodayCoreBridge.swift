import Foundation

extension SharedCore {
    func breakLength(_ input: CoreBreakLengthInput) throws -> CoreBreakLengthOutput {
        let output: CoreBreakLengthOutput = try dispatch(
            "timer.breakLength.v1",
            input: input,
            as: CoreBreakLengthOutput.self
        )
        guard output.schemaVersion == 1,
              DurationValues.isValidWireDuration(output.durationMs) else {
            throw SharedCoreError.invalidResponse("timer.breakLength.v1 output is invalid")
        }
        return output
    }

    func parseStart(_ input: CoreStartParseInput) throws -> CoreStartParseOutput {
        let output: CoreStartParseOutput = try dispatch(
            "start.parse.v1",
            input: input,
            as: CoreStartParseOutput.self
        )
        guard output.schemaVersion == 1 else {
            throw SharedCoreError.invalidResponse("start.parse.v1 output schemaVersion is invalid")
        }
        return output
    }

    func planDay(_ input: CorePlanDayInput) throws -> CorePlanDayOutput {
        let output: CorePlanDayOutput = try dispatch(
            "task.planDay.v1",
            input: input,
            as: CorePlanDayOutput.self
        )
        guard output.schemaVersion == 1 else {
            throw SharedCoreError.invalidResponse("task.planDay.v1 output schemaVersion is invalid")
        }
        return output
    }

    func mergeTaskPlans(_ input: CoreTaskPlansInput) throws -> [TaskPlan] {
        try dispatch(
            "task.plans.v1",
            input: input,
            as: [TaskPlan].self
        )
    }

    func historyLandscape(_ input: CoreLandscapeInput) throws -> CoreLandscapeOutput {
        let output: CoreLandscapeOutput = try dispatch(
            "history.landscape.v1",
            input: input,
            as: CoreLandscapeOutput.self
        )
        guard output.schemaVersion == 1 else {
            throw SharedCoreError.invalidResponse("history.landscape.v1 output schemaVersion is invalid")
        }
        return output
    }
}
