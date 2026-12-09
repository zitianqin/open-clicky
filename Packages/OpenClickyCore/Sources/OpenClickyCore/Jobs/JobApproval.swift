import Foundation

// A job's agent asking the user before it acts. Both CLIs map into this one shape:
// - Claude Code `control_request` / `can_use_tool`: `request_id` → requestID,
//   `tool_name` → toolName, `display_name` → displayName, `description` → inputSummary,
//   and the target from `input` (`file_path` for file tools, `command` for Bash).
// - Codex `item/commandExecution/requestApproval`: the JSON-RPC id → requestID,
//   toolName "commandExecution", `reason` → inputSummary, target `.command(command, cwd)`.
// - Codex `item/fileChange/requestApproval`: toolName "fileChange". The request carries
//   no path (measured in stage 0), so the target comes from the `fileChange` item's
//   `changes[].path`.
public struct JobApprovalRequest: Codable, Hashable, Sendable {
    // The CLI's own id for this request; the answer must echo it.
    public let requestID: String
    // The agent's name for the tool, as the CLI reports it. Grants compare it exactly.
    public let toolName: String
    // What the card calls the tool.
    public let displayName: String
    // The CLI's one-line description of what the tool is about to do.
    public let inputSummary: String
    public let target: JobApprovalTarget

    public init(requestID: String, toolName: String, displayName: String, inputSummary: String, target: JobApprovalTarget) {
        self.requestID = requestID
        self.toolName = toolName
        self.displayName = displayName
        self.inputSummary = inputSummary
        self.target = target
    }
}

// What an approval request would act on, as far as the CLI says.
public enum JobApprovalTarget: Codable, Hashable, Sendable {
    // A shell command, with the folder it runs in when the CLI reports one.
    case command(commandLine: String, workingDirectoryPath: String?)
    // The files a write or edit would change. A Codex file change can touch several.
    case files(paths: [String])
    // The CLI names no command or path for this tool.
    case unspecified
}

// The user's answer to one approval request. Stored in the record (via grants), so it
// is Codable.
public enum JobApprovalDecision: Codable, Hashable, Sendable {
    case allowOnce
    // Allow, and answer later requests the grant covers without asking.
    case allowForThisJob(JobApprovalGrant)
    // The message is passed back to the agent as the reason (Claude shows it as the
    // tool result), so it can carry on another way.
    case deny(message: String)
}

// A user-approved "allow for this job" rule, kept in the job's record and applied by
// OpenClicky itself on every later request, including after a respawn.
//
// Why not the CLIs' own session grants: stage 0 measured that Claude's suggested
// "allow for session" switches the whole session to acceptEdits (every edit, not this
// one path), and Codex's `acceptForSession` is forgotten when the process is replaced.
//
// A grant covers exactly what the user saw on the card: the same tool acting on the
// same command (in the same folder) or on files already approved. Paths and commands
// are compared as written, without resolving `..` or symlinks, so a request that only
// looks similar asks again rather than slipping through.
public struct JobApprovalGrant: Codable, Hashable, Sendable {
    public let toolName: String
    public let target: JobApprovalTarget

    // The grant that covers this request and nothing broader.
    public init(coveringExactly approvalRequest: JobApprovalRequest) {
        toolName = approvalRequest.toolName
        target = approvalRequest.target
    }

    public func covers(_ approvalRequest: JobApprovalRequest) -> Bool {
        guard approvalRequest.toolName == toolName else {
            return false
        }
        switch (target, approvalRequest.target) {
        case (.files(let grantedPaths), .files(let requestedPaths)):
            // An empty path list would be covered by any file grant, so it never is.
            return !requestedPaths.isEmpty && Set(requestedPaths).isSubset(of: Set(grantedPaths))
        default:
            return target == approvalRequest.target
        }
    }
}
