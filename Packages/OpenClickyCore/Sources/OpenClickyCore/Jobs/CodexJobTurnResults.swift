import Foundation

// What a Codex job turn's messages give the record and the card: the final message,
// usage, plan and activity line.
enum CodexJobTurnResults {
    // The final message: the last `agentMessage` of the turn's final answer phase, whose
    // text is the `JobFinalMessageSchema` JSON (FINDINGS §35). Nil when there is none;
    // throws when its text doesn't match the schema.
    static func finalMessage(in completedItems: [CodexThreadItem]) throws -> JobFinalMessage? {
        guard let finalAnswer = completedItems.last(where: { item in
            item.type == .agentMessage && item.phase == CodexThreadItem.finalAnswerPhase
        }), let finalAnswerText = finalAnswer.text else { return nil }
        return try JSONDecoder().decode(JobFinalMessage.self, from: Data(finalAnswerText.utf8))
    }

    // The turn's usage from the thread's running total: each turn has a thread of its
    // own, so the total is the turn's. Input counts tokens that weren't cached, as for
    // Claude jobs; Codex reports no cost.
    static func usage(from tokenUsage: CodexThreadTokenUsageUpdate.TokenUsage) -> JobUsage {
        JobUsage(
            inputTokens: max(0, tokenUsage.total.inputTokens - tokenUsage.total.cachedInputTokens),
            outputTokens: tokenUsage.total.outputTokens,
            cachedInputTokens: tokenUsage.total.cachedInputTokens,
            estimatedCostUSD: nil
        )
    }

    // The card's plan from `update_plan`, which always sends the whole plan. A status
    // this version doesn't know reads as pending.
    static func planSteps(from planUpdate: CodexTurnPlanUpdate) -> [JobPlanStep] {
        planUpdate.plan.map { codexPlanStep in
            let status: JobPlanStep.Status
            switch codexPlanStep.status {
            case .pending, .unrecognized:
                status = .pending
            case .inProgress:
                status = .inProgress
            case .completed:
                status = .completed
            }
            return JobPlanStep(text: codexPlanStep.step, status: status, agentTaskID: nil)
        }
    }

    // The card's line for an item starting, or nil for items not worth one.
    static func activityLine(forStartedItem item: CodexThreadItem, jobFolderPath: String) -> String? {
        switch item.type {
        case .commandExecution:
            return item.command.map { command in "Running \(command)" }
        case .fileChange:
            guard let firstPath = item.changedFilePaths.first else { return "Editing files" }
            let shownPath = displayPath(firstPath, jobFolderPath: jobFolderPath)
            let otherFileCount = item.changedFilePaths.count - 1
            return otherFileCount > 0 ? "Editing \(shownPath) and \(otherFileCount) more" : "Editing \(shownPath)"
        case .agentMessage where item.phase == CodexThreadItem.finalAnswerPhase:
            return "Writing the summary"
        case .userMessage, .agentMessage, .reasoning, .contextCompaction, .other:
            return nil
        }
    }

    // Paths inside the job folder read better relative to it ("output/notes.md").
    private static func displayPath(_ path: String, jobFolderPath: String) -> String {
        let jobFolderPrefix = jobFolderPath.hasSuffix("/") ? jobFolderPath : jobFolderPath + "/"
        return path.hasPrefix(jobFolderPrefix) ? String(path.dropFirst(jobFolderPrefix.count)) : path
    }
}
