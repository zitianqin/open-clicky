import Foundation

// A job's agent asking the user before it acts. Both CLIs map into this one shape:
// - Claude Code `control_request` / `can_use_tool`: `request_id` → requestID,
//   `tool_name` → toolName, `display_name` → displayName, `description` → inputSummary,
//   `input` → toolInput, and the target from `input` (`file_path` for file tools,
//   `command` for Bash, which runs in the job folder and reports no folder).
// - Codex `item/commandExecution/requestApproval`: the JSON-RPC id → requestID,
//   toolName "commandExecution", `reason` → inputSummary, `params` → toolInput, target
//   `.command(command, cwd)`.
// - Codex `item/fileChange/requestApproval`: toolName "fileChange", `params` → toolInput.
//   The request carries no path (measured in stage 0), so the target comes from the
//   `fileChange` item's `changes[].path`.
public struct JobApprovalRequest: Codable, Hashable, Sendable {
    // The CLI's own id for this request; the answer must echo it.
    public let requestID: String
    // The agent's name for the tool, as the CLI reports it. Grants compare it exactly.
    public let toolName: String
    // What the card calls the tool.
    public let displayName: String
    // The CLI's one-line description of what the tool is about to do.
    public let inputSummary: String
    // The tool's input exactly as the CLI sent it. The card shows it, and Claude's allow
    // answer echoes it back as `updatedInput`.
    public let toolInput: JobJSONValue
    public let target: JobApprovalTarget

    public init(requestID: String, toolName: String, displayName: String, inputSummary: String, toolInput: JobJSONValue, target: JobApprovalTarget) {
        self.requestID = requestID
        self.toolName = toolName
        self.displayName = displayName
        self.inputSummary = inputSummary
        self.toolInput = toolInput
        self.target = target
    }
}

// What an approval request would act on, as far as the CLI says.
public enum JobApprovalTarget: Codable, Hashable, Sendable {
    // A shell command, with the folder it runs in when the CLI reports one.
    case command(commandLine: String, workingDirectoryPath: String?)
    // The files a write or edit would change. A Codex file change can touch several.
    case files(paths: [String])
    // The CLI names no command or path for this tool (WebFetch, MCP tools…).
    case unspecified
}

// Any JSON value, kept exactly: integers stay integers, so echoing a tool's input back
// to the CLI doesn't turn `100` into `100.0`.
public enum JobJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case floatingPoint(Double)
    case string(String)
    case array([JobJSONValue])
    case object([String: JobJSONValue])

    public init(from decoder: Decoder) throws {
        let singleValueContainer = try decoder.singleValueContainer()
        // Each type is tried in turn; only the last attempt's error is reported, because
        // the earlier ones failing just means the value is of another type. Bool comes
        // before the numbers so `true` is never read as 1.
        if singleValueContainer.decodeNil() {
            self = .null
        } else if let boolValue = try? singleValueContainer.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let integerValue = try? singleValueContainer.decode(Int64.self) {
            self = .integer(integerValue)
        } else if let floatingPointValue = try? singleValueContainer.decode(Double.self) {
            self = .floatingPoint(floatingPointValue)
        } else if let stringValue = try? singleValueContainer.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? singleValueContainer.decode([JobJSONValue].self) {
            self = .array(arrayValue)
        } else {
            self = .object(try singleValueContainer.decode([String: JobJSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        switch self {
        case .null:
            try singleValueContainer.encodeNil()
        case .bool(let boolValue):
            try singleValueContainer.encode(boolValue)
        case .integer(let integerValue):
            try singleValueContainer.encode(integerValue)
        case .floatingPoint(let floatingPointValue):
            try singleValueContainer.encode(floatingPointValue)
        case .string(let stringValue):
            try singleValueContainer.encode(stringValue)
        case .array(let arrayValue):
            try singleValueContainer.encode(arrayValue)
        case .object(let objectValue):
            try singleValueContainer.encode(objectValue)
        }
    }
}

// The user's answer to one approval request.
public enum JobApprovalDecision: Codable, Hashable, Sendable {
    case allowOnce
    // Allow, and answer later requests the request's grant covers without asking
    // (`JobRecord.addApprovalGrant(coveringExactly:in:pathResolver:)`). Offered only when
    // the request `isEligibleForJobWideGrant`.
    case allowForThisJob
    // The message is passed back to the agent as the reason (Claude shows it as the
    // tool result), so it can carry on another way. Codex `decline`.
    case deny(message: String)
    // Codex `cancel`: refuse and also stop the turn, where deny lets the agent carry on.
    // Stage 2 decides how Claude, which has no such answer, carries it out.
    case cancel
}

public enum JobApprovalGrantError: Error, Hashable, Sendable, CustomStringConvertible {
    case notEligibleForJobWideGrant(requestID: String)

    public var description: String {
        switch self {
        case .notEligibleForJobWideGrant(let requestID):
            return "Approval request \(requestID) can only be allowed once"
        }
    }
}

extension JobApprovalRequest {
    // Whether the card may offer "Allow for this job" (and a grant may answer it later).
    // A grant must cover exactly what the user saw, and nothing the agent can change
    // behind it afterwards:
    // - no target (WebFetch, MCP tools): never, since one URL or call would cover all;
    // - files: every path normalized, absolute, and free of symbolic links, so a link
    //   the agent makes can't redirect a granted path (see `pathResolver`);
    // - commands: never when the command runs inside the job folder or its program
    //   (the first word) lives there. The agent can rewrite anything in its folder, and
    //   a program run there reads its scripts and config from there (`sh escape.sh`,
    //   a Makefile, `.git/config`), so a grant would let it run whatever it wrote. Both
    //   CLIs run commands in the job folder, so in practice command grants aren't
    //   offered. A program word with quotes or other shell syntax can't be judged, so
    //   it isn't either. A bare program name is looked up on PATH, which never includes
    //   the job folder.
    public func isEligibleForJobWideGrant(in workspace: JobWorkspace, pathResolver: any JobFileSystemPathResolving) -> Bool {
        switch target {
        case .unspecified:
            return false
        case .files(let paths):
            return !paths.isEmpty && paths.allSatisfy { path in
                Self.isFreeOfSymbolicLinks(path, pathResolver: pathResolver)
            }
        case .command(let commandLine, let workingDirectoryPath):
            return Self.isCommandIndependentOfWorkspace(
                commandLine: commandLine,
                workingDirectoryPath: workingDirectoryPath,
                workspace: workspace,
                pathResolver: pathResolver
            )
        }
    }

    // A path that resolves to itself has no link anywhere in it, dangling ones included
    // (those don't resolve at all).
    private static func isFreeOfSymbolicLinks(_ path: String, pathResolver: any JobFileSystemPathResolving) -> Bool {
        JobFileSystemPath.isNormalizedAbsolutePath(path) && pathResolver.resolvingSymbolicLinks(inAbsolutePath: path) == path
    }

    private static func isCommandIndependentOfWorkspace(
        commandLine: String,
        workingDirectoryPath: String?,
        workspace: JobWorkspace,
        pathResolver: any JobFileSystemPathResolving
    ) -> Bool {
        let workspaceFolderPath = workspace.folderURL.standardizedFileURL.path
        guard let resolvedWorkspaceFolderPath = pathResolver.resolvingSymbolicLinks(inAbsolutePath: workspaceFolderPath) else {
            return false
        }
        // Inside if either the path as written or the path its links lead to is inside,
        // so neither a link out of the folder nor one into it hides where a path is.
        func isInsideWorkspace(_ normalizedAbsolutePath: String) -> Bool {
            guard let resolvedPath = pathResolver.resolvingSymbolicLinks(inAbsolutePath: normalizedAbsolutePath) else {
                return true
            }
            return JobFileSystemPath.isPath(normalizedAbsolutePath, insideOrEqualTo: workspaceFolderPath)
                || JobFileSystemPath.isPath(resolvedPath, insideOrEqualTo: resolvedWorkspaceFolderPath)
        }

        // A CLI that reports no folder runs the command in the job folder.
        guard let commandWorkingDirectoryPath = JobFileSystemPath.lexicallyNormalizedAbsolutePath(workingDirectoryPath ?? workspaceFolderPath),
              !isInsideWorkspace(commandWorkingDirectoryPath) else {
            return false
        }
        guard let programWord = commandLine.split(whereSeparator: \.isWhitespace).first,
              programWord.allSatisfy(isPlainProgramWordCharacter) else {
            return false
        }
        guard programWord.contains(JobFileSystemPath.separatorCharacter) else {
            return true
        }
        let programPath = URL(filePath: String(programWord), relativeTo: URL(filePath: commandWorkingDirectoryPath, directoryHint: .isDirectory))
            .standardizedFileURL
            .path
        return !isInsideWorkspace(programPath)
    }

    // Characters a program path can hold without the shell expanding or splitting it.
    private static func isPlainProgramWordCharacter(_ character: Character) -> Bool {
        let plainPunctuation: Set<Character> = ["/", ".", "_", "-", "+"]
        return character.isASCII && (character.isLetter || character.isNumber || plainPunctuation.contains(character))
    }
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
// are compared as written, without resolving `..`, so a request that only looks similar
// asks again. Grants don't extend each other: each one is matched on its own.
public struct JobApprovalGrant: Codable, Hashable, Sendable {
    public let toolName: String
    public let target: JobApprovalTarget

    // The grant that covers this request and nothing broader; nil when the request isn't
    // eligible for one.
    init?(coveringExactly approvalRequest: JobApprovalRequest, in workspace: JobWorkspace, pathResolver: any JobFileSystemPathResolving) {
        guard approvalRequest.isEligibleForJobWideGrant(in: workspace, pathResolver: pathResolver) else {
            return nil
        }
        toolName = approvalRequest.toolName
        target = approvalRequest.target
    }

    // Eligibility is checked again on every request, so a grant can't follow a link made
    // after it was given, and a grant in an edited record can't cover what was never
    // eligible.
    func covers(_ approvalRequest: JobApprovalRequest, in workspace: JobWorkspace, pathResolver: any JobFileSystemPathResolving) -> Bool {
        guard approvalRequest.toolName == toolName,
              approvalRequest.isEligibleForJobWideGrant(in: workspace, pathResolver: pathResolver) else {
            return false
        }
        switch (target, approvalRequest.target) {
        case (.files(let grantedPaths), .files(let requestedPaths)):
            return Set(requestedPaths).isSubset(of: Set(grantedPaths))
        case (.command, .command):
            return target == approvalRequest.target
        case (.files, _), (.command, _), (.unspecified, _):
            return false
        }
    }
}
