import Foundation

// Which conversation a job's turn runs in. A Claude job's session id is its own UUID
// (`JobRecord.claudeSessionID`): the first turn creates the session under that id, and
// every later turn resumes it.
public enum ClaudeJobTurn: Sendable, Hashable {
    // The job's first turn: the brief, in a new session.
    case initialBrief
    // A later turn (a follow-up or Resume) in the existing session.
    case followUp(message: String)
}

enum ClaudeJobLaunchError: Error, Hashable, Sendable, CustomStringConvertible {
    // The environment the CLI was found with lacks a variable a job can't run without.
    case missingEnvironmentVariable(name: String)

    var description: String {
        switch self {
        case .missingEnvironmentVariable(let name):
            return "\(name) isn't set in the environment Claude Code was found with"
        }
    }
}

// How a job's `claude -p` process is launched: its arguments and its environment. Pure,
// so every flag can be tested without a CLI. Each flag below was measured on Claude Code
// 2.1.340 in stage 0 (Tests/OpenClickyCoreTests/Fixtures/Jobs/FINDINGS.md).
enum ClaudeJobLaunchArguments {
    // The tools a job may use, named one by one: `--tools default` brings subagents,
    // skills, cron and worktree tools, and leaves the plan tools out (FINDINGS §1).
    // - Read, Write, Edit, Glob, Grep: file work, confined to the job folder by
    //   `--restricted`.
    // - WebFetch, WebSearch: research. WebFetch would be an exfiltration path next to a
    //   shell, which is why Bash is not here (M1 has no shell; plan revision 6).
    // - TaskCreate, TaskUpdate, TaskList: the plan the card shows.
    static let requestedToolNames = ["Read", "Write", "Edit", "Glob", "Grep", "WebFetch", "WebSearch", "TaskCreate", "TaskUpdate", "TaskList"]

    // The tool the CLI adds when `--json-schema` is passed; the model answers through it.
    static let structuredOutputToolName = "StructuredOutput"

    // In-folder edits run without asking; `--restricted` refuses anything outside the
    // folder outright (FINDINGS §2), so the only prompts left reach the host.
    static let permissionMode = "acceptEdits"

    // The hidden flag that routes permission prompts to the host as `can_use_tool`
    // control requests; `--permission-prompts host` alone sends nothing (FINDINGS §3).
    static let permissionPromptToolValue = "stdio"

    // The only variables passed on. USER is needed for the keychain lookup, or the CLI
    // reports "Not logged in" (FINDINGS, probe layout). Nothing else from the user's
    // shell (tokens, proxies, tool configuration) reaches a job.
    static let requiredInheritedEnvironmentVariableNames = ["PATH", "HOME", "USER"]
    static let optionalInheritedEnvironmentVariableNames = ["LANG"]
    static let temporaryDirectoryEnvironmentVariableName = "TMPDIR"

    static func arguments(for jobRecord: JobRecord, turn: ClaudeJobTurn) -> [String] {
        let sessionArguments: [String]
        switch turn {
        case .initialBrief:
            sessionArguments = ["--session-id", jobRecord.claudeSessionID]
        case .followUp:
            sessionArguments = ["--resume", jobRecord.claudeSessionID]
        }
        // An empty model leaves the choice to the CLI's own default.
        let modelArguments = jobRecord.modelIdentifier.isEmpty ? [] : ["--model", jobRecord.modelIdentifier]
        return [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            // Print mode only emits stream-json output with --verbose.
            "--verbose",
            // No hooks or customisation from the user's setup. `--restricted` is what
            // also keeps the user's plugins and settings files out (FINDINGS §2).
            "--safe-mode",
            "--restricted",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--tools", requestedToolNames.joined(separator: ","),
            "--permission-mode", permissionMode,
            "--permission-prompt-tool", permissionPromptToolValue,
            // Passed again on every turn: it holds every turn and after a resume (FINDINGS §5).
            "--json-schema", finalMessageSchemaJSON,
            "--append-system-prompt", jobInstructions,
        ] + sessionArguments + modelArguments
    }

    // The job's environment: the allowlisted variables from the environment the CLI was
    // found with, and the job's own tmp/ as TMPDIR.
    static func environment(
        inheritingFrom resolvedEnvironment: [String: String],
        workspace: JobWorkspace
    ) throws(ClaudeJobLaunchError) -> [String: String] {
        var jobEnvironment: [String: String] = [:]
        for variableName in requiredInheritedEnvironmentVariableNames {
            guard let value = resolvedEnvironment[variableName], !value.isEmpty else {
                throw .missingEnvironmentVariable(name: variableName)
            }
            jobEnvironment[variableName] = value
        }
        for variableName in optionalInheritedEnvironmentVariableNames {
            jobEnvironment[variableName] = resolvedEnvironment[variableName]
        }
        jobEnvironment[temporaryDirectoryEnvironmentVariableName] = workspace.temporaryFolderURL.path
        return jobEnvironment
    }

    // The text the turn sends: the brief on the first turn, the user's message after.
    static func turnText(for turn: ClaudeJobTurn, brief: String) -> String {
        switch turn {
        case .initialBrief:
            return brief
        case .followUp(let message):
            return message
        }
    }

    // The `--json-schema` for the turn's final message: exactly `JobFinalMessage`'s
    // fields, all required, nothing else. The descriptions tell the model what each is for.
    static let finalMessageSchemaJSON: String = {
        let stringType = "string"
        let finalMessageSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "spokenSummary": [
                    "type": stringType,
                    "description": "One or two plain sentences for OpenClicky to read aloud: what you did or found.",
                ],
                "details": [
                    "type": stringType,
                    "description": "Everything the user should know: results, assumptions, anything left undone.",
                ],
                "outputFiles": [
                    "type": "array",
                    "items": ["type": stringType],
                    "description": "The files you wrote for the user, as paths relative to the job folder.",
                ],
            ],
            "required": ["spokenSummary", "details", "outputFiles"],
            "additionalProperties": false,
        ]
        do {
            let schemaData = try JSONSerialization.data(withJSONObject: finalMessageSchema, options: [.sortedKeys, .withoutEscapingSlashes])
            return String(decoding: schemaData, as: UTF8.self)
        } catch {
            // The dictionary above holds only strings, arrays and booleans.
            preconditionFailure("Encoding the final message schema failed: \(error)")
        }
    }()

    // Appended to Claude Code's own system prompt (which describes its tools). Recorded
    // with the session on the first turn and reused on resume.
    static let jobInstructions = """
        You are working on a background job for the user of OpenClicky, a voice assistant. \
        Nobody is watching you work and you can't ask questions: make reasonable assumptions and say what they were.
        - Your working folder is this job's own folder. Your file tools can't reach outside it, so don't try.
        - Put everything you make for the user in \(JobWorkspace.outputFolderName)/. Use \(JobWorkspace.temporaryFolderName)/ for scratch files.
        - Read \(JobWorkspace.memoryFileName) before you start. Before you finish, update it with what you did, what you learned and what is left, so a later turn can carry on.
        - For work with several steps, plan it with TaskCreate and keep each task's status current with TaskUpdate.
        - End every turn with the structured final message: spokenSummary is read aloud, so keep it short and plain.
        """
}
