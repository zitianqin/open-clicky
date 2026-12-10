import Foundation
import os

// What a job's card shows while it works, read from the turn's stream events.
enum ClaudeJobProgressChange: Sendable, Equatable {
    // The job's plan, in the order the tasks were created, earlier turns' tasks first.
    case planChanged([JobPlanStep])
    // One line about what the agent is doing now.
    case activityChanged(String)
}

// Follows one turn's events and reports plan and activity changes. Pure apart from logs.
//
// The plan comes from the TaskCreate and TaskUpdate tools (FINDINGS §1): a series of
// calls, not one list. A task is added when its TaskCreate *result* arrives, since only
// the result carries the id the CLI gave it (`tool_use_result.task.id`); a TaskUpdate
// is applied when its result reports no error. The tracker starts from the plan the
// record already holds: a session's task ids carry on across `--resume` (FINDINGS §12),
// so a follow-up's TaskUpdate can change a task an earlier turn made, and its TaskCreate
// adds to the end. A new session numbers its tasks from 1 again, which is why the
// record drops the ids when it forgets a lost session (`ClaudeJobSession`).
struct ClaudeJobProgressTracker {
    // TaskUpdate's `status` values, as measured and documented by the tool.
    private enum ClaudeTaskStatus: String {
        case pending
        case inProgress = "in_progress"
        case completed
        // Removes the task from the list.
        case deleted

        // Nil for `deleted`, which has no step left to show.
        var planStepStatus: JobPlanStep.Status? {
            switch self {
            case .pending:
                return .pending
            case .inProgress:
                return .inProgress
            case .completed:
                return .completed
            case .deleted:
                return nil
            }
        }
    }

    private var toolUsesAwaitingResults: [String: ClaudeJobToolUse] = [:]
    private var planSteps: [JobPlanStep]
    // From `system/init`: tool paths inside it are shown relative to it.
    private var workingDirectoryPath: String?

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeJobProgressTracker")

    // `planSteps`: the job's plan so far, from its record.
    init(planSteps: [JobPlanStep]) {
        self.planSteps = planSteps
    }

    mutating func changes(for streamEvent: ClaudeJobStreamEvent) -> [ClaudeJobProgressChange] {
        switch streamEvent {
        case .systemInitialization(let systemInitialization):
            workingDirectoryPath = systemInitialization.workingDirectoryPath
            return []
        case .assistantMessage(let contentBlocks):
            return contentBlocks.compactMap { contentBlock in
                switch contentBlock {
                case .text(let text):
                    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmedText.isEmpty ? nil : .activityChanged(trimmedText)
                case .toolUse(let toolUse):
                    toolUsesAwaitingResults[toolUse.toolUseID] = toolUse
                    return activityDescription(of: toolUse).map(ClaudeJobProgressChange.activityChanged)
                case .other:
                    return nil
                }
            }
        case .toolResults(let toolResults):
            var isPlanChanged = false
            for toolResult in toolResults.toolResults {
                guard let toolUse = toolUsesAwaitingResults.removeValue(forKey: toolResult.toolUseID), !toolResult.isError else { continue }
                if applyToPlan(toolUse, structuredToolResult: toolResults.structuredToolResult) {
                    isPlanChanged = true
                }
            }
            return isPlanChanged ? [.planChanged(planSteps)] : []
        case .controlRequest, .controlResponse, .result, .unknown:
            return []
        }
    }

    // Returns whether the plan changed.
    private mutating func applyToPlan(_ toolUse: ClaudeJobToolUse, structuredToolResult: JobJSONValue?) -> Bool {
        switch ClaudeJobToolName(rawValue: toolUse.toolName) {
        case .taskCreate:
            guard let taskID = structuredToolResult?[field: "task"]?[field: "id"]?.asString,
                  let subject = toolUse.input[field: "subject"]?.asString else {
                Self.logger.error("A TaskCreate result had no task id or subject; the plan skips it")
                return false
            }
            planSteps.append(JobPlanStep(text: subject, status: .pending, agentTaskID: taskID))
            return true
        case .taskUpdate:
            guard let taskID = toolUse.input[field: "taskId"]?.asString,
                  let planStepIndex = planSteps.firstIndex(where: { $0.agentTaskID == taskID }) else {
                Self.logger.error("A TaskUpdate named a task the plan doesn't have; the plan skips it")
                return false
            }
            let planStep = planSteps[planStepIndex]
            var updatedStatus = planStep.status
            if let taskStatusValue = toolUse.input[field: "status"]?.asString {
                switch ClaudeTaskStatus(rawValue: taskStatusValue) {
                case .deleted:
                    planSteps.remove(at: planStepIndex)
                    return true
                case .some(let taskStatus):
                    updatedStatus = taskStatus.planStepStatus ?? planStep.status
                case nil:
                    Self.logger.error("TaskUpdate used an unknown status \(taskStatusValue, privacy: .public); the step keeps its status")
                }
            }
            let updatedText = toolUse.input[field: "subject"]?.asString ?? planStep.text
            planSteps[planStepIndex] = JobPlanStep(text: updatedText, status: updatedStatus, agentTaskID: planStep.agentTaskID)
            return true
        default:
            return false
        }
    }

    // The card's line for a tool call, or nil for calls not worth a line (listing the plan).
    private func activityDescription(of toolUse: ClaudeJobToolUse) -> String? {
        let input = toolUse.input
        guard let toolName = ClaudeJobToolName(rawValue: toolUse.toolName) else {
            return "Using \(toolUse.toolName)"
        }
        switch toolName {
        case .read:
            return input[field: "file_path"]?.asString.map { "Reading \(displayPath($0))" }
        case .write:
            return input[field: "file_path"]?.asString.map { "Writing \(displayPath($0))" }
        case .edit:
            return input[field: "file_path"]?.asString.map { "Editing \(displayPath($0))" }
        case .glob:
            return input[field: "pattern"]?.asString.map { "Looking for files matching \($0)" }
        case .grep:
            return input[field: "pattern"]?.asString.map { "Searching files for \"\($0)\"" }
        case .webFetch:
            return input[field: "url"]?.asString.map { "Reading \($0)" }
        case .webSearch:
            return input[field: "query"]?.asString.map { "Searching the web for \"\($0)\"" }
        case .taskCreate:
            return input[field: "subject"]?.asString.map { "Planning: \($0)" }
        case .taskUpdate:
            guard input[field: "status"]?.asString == ClaudeTaskStatus.inProgress.rawValue,
                  let taskID = input[field: "taskId"]?.asString,
                  let planStep = planSteps.first(where: { $0.agentTaskID == taskID }) else { return nil }
            return "Working on: \(planStep.text)"
        case .taskList:
            return nil
        case .structuredOutput:
            return "Writing the summary"
        }
    }

    // Paths inside the job folder read better relative to it ("output/notes.md").
    private func displayPath(_ path: String) -> String {
        guard let workingDirectoryPath else { return path }
        let workingDirectoryPrefix = workingDirectoryPath.hasSuffix("/") ? workingDirectoryPath : workingDirectoryPath + "/"
        return path.hasPrefix(workingDirectoryPrefix) ? String(path.dropFirst(workingDirectoryPrefix.count)) : path
    }
}

extension JobJSONValue {
    // The value of an object's field; nil for a missing field or a non-object.
    subscript(field fieldName: String) -> JobJSONValue? {
        guard case .object(let fields) = self else { return nil }
        return fields[fieldName]
    }

    var asString: String? {
        guard case .string(let string) = self else { return nil }
        return string
    }
}
