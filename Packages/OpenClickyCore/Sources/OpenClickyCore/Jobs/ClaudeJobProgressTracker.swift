import Foundation
import os

// What a job's card shows while it works, read from the turn's stream events.
enum ClaudeJobProgressChange: Sendable, Equatable {
    // The turn's plan, in the order the tasks were created.
    case planChanged([JobPlanStep])
    // One line about what the agent is doing now.
    case activityChanged(String)
}

// Follows one turn's events and reports plan and activity changes. Pure apart from logs.
//
// The plan comes from the TaskCreate and TaskUpdate tools (FINDINGS §1): a series of
// calls, not one list. A task is added when its TaskCreate *result* arrives, since only
// the result carries the id the CLI gave it (`tool_use_result.task.id`); a TaskUpdate
// is applied when its result reports no error. The tracker starts empty each turn, so a
// TaskUpdate for a task made in an earlier turn (whose id this turn never saw) is
// logged and skipped.
struct ClaudeJobProgressTracker {
    // TaskUpdate statuses (its input's `status`), as measured and documented by the tool.
    private static let planStepStatusesByTaskStatus: [String: JobPlanStep.Status] = [
        "pending": .pending,
        "in_progress": .inProgress,
        "completed": .completed,
    ]
    // TaskUpdate's status for removing a task from the list.
    private static let deletedTaskStatus = "deleted"

    private struct PlanTask {
        let taskID: String
        var step: JobPlanStep
    }

    private var toolUsesAwaitingResults: [String: ClaudeJobToolUse] = [:]
    private var planTasks: [PlanTask] = []
    // From `system/init`: tool paths inside it are shown relative to it.
    private var workingDirectoryPath: String?

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeJobProgressTracker")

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
            return isPlanChanged ? [.planChanged(planTasks.map(\.step))] : []
        case .controlRequest, .controlResponse, .result, .unknown:
            return []
        }
    }

    // Returns whether the plan changed.
    private mutating func applyToPlan(_ toolUse: ClaudeJobToolUse, structuredToolResult: JobJSONValue?) -> Bool {
        switch toolUse.toolName {
        case "TaskCreate":
            guard let taskID = structuredToolResult?[field: "task"]?[field: "id"]?.asString,
                  let subject = toolUse.input[field: "subject"]?.asString else {
                Self.logger.error("A TaskCreate result had no task id or subject; the plan skips it")
                return false
            }
            planTasks.append(PlanTask(taskID: taskID, step: JobPlanStep(text: subject, status: .pending)))
            return true
        case "TaskUpdate":
            guard let taskID = toolUse.input[field: "taskId"]?.asString,
                  let planTaskIndex = planTasks.firstIndex(where: { $0.taskID == taskID }) else {
                Self.logger.error("A TaskUpdate named a task this turn didn't create; the plan skips it")
                return false
            }
            var planTask = planTasks[planTaskIndex]
            if let taskStatus = toolUse.input[field: "status"]?.asString {
                if taskStatus == Self.deletedTaskStatus {
                    planTasks.remove(at: planTaskIndex)
                    return true
                }
                if let planStepStatus = Self.planStepStatusesByTaskStatus[taskStatus] {
                    planTask.step = JobPlanStep(text: planTask.step.text, status: planStepStatus)
                } else {
                    Self.logger.error("TaskUpdate used an unknown status \(taskStatus, privacy: .public); the step keeps its status")
                }
            }
            if let subject = toolUse.input[field: "subject"]?.asString {
                planTask.step = JobPlanStep(text: subject, status: planTask.step.status)
            }
            planTasks[planTaskIndex] = planTask
            return true
        default:
            return false
        }
    }

    // The card's line for a tool call, or nil for calls not worth a line (listing the plan).
    private func activityDescription(of toolUse: ClaudeJobToolUse) -> String? {
        let input = toolUse.input
        switch toolUse.toolName {
        case "Read":
            return input[field: "file_path"]?.asString.map { "Reading \(displayPath($0))" }
        case "Write":
            return input[field: "file_path"]?.asString.map { "Writing \(displayPath($0))" }
        case "Edit":
            return input[field: "file_path"]?.asString.map { "Editing \(displayPath($0))" }
        case "Glob":
            return input[field: "pattern"]?.asString.map { "Looking for files matching \($0)" }
        case "Grep":
            return input[field: "pattern"]?.asString.map { "Searching files for \"\($0)\"" }
        case "WebFetch":
            return input[field: "url"]?.asString.map { "Reading \($0)" }
        case "WebSearch":
            return input[field: "query"]?.asString.map { "Searching the web for \"\($0)\"" }
        case "TaskCreate":
            return input[field: "subject"]?.asString.map { "Planning: \($0)" }
        case "TaskUpdate":
            guard input[field: "status"]?.asString == "in_progress",
                  let taskID = input[field: "taskId"]?.asString,
                  let planTask = planTasks.first(where: { $0.taskID == taskID }) else { return nil }
            return "Working on: \(planTask.step.text)"
        case "TaskList":
            return nil
        case ClaudeJobLaunchArguments.structuredOutputToolName:
            return "Writing the summary"
        default:
            return "Using \(toolUse.toolName)"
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
