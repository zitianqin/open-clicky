import Foundation

// A job's agent asking the user before it acts. Both CLIs map into this one shape:
// - Claude Code `control_request` / `can_use_tool`: `request_id` → requestID,
//   `tool_name` → toolName, `display_name` → displayName, `description` → inputSummary,
//   `input` → toolInput, and the target from `input` (`url` for WebFetch, `file_path`
//   for file tools, `command` for Bash, which runs in the job folder and reports no
//   folder).
// - Codex `item/commandExecution/requestApproval`: the JSON-RPC id → requestID,
//   toolName "commandExecution", `reason` → inputSummary, `params` → toolInput, target
//   `.command(command, cwd)`.
// - Codex `item/fileChange/requestApproval`: toolName "fileChange", `reason` →
//   inputSummary, `params` → toolInput. The request carries no path (measured in stage
//   0), so the target comes from the `fileChange` item's `changes[].path`.
// A Codex request whose `reason` is null (as in fileChange requests) becomes an empty
// inputSummary.
public struct JobApprovalRequest: Codable, Hashable, Sendable {
    // The CLI's own id for this request; the answer must echo it.
    public let requestID: String
    // The agent's name for the tool, as the CLI reports it.
    public let toolName: String
    // What the card calls the tool.
    public let displayName: String
    // The CLI's one-line description of what the tool is about to do.
    public let inputSummary: String
    // The tool's input exactly as the CLI sent it. The card shows it, and Claude's allow
    // answer echoes it back as `updatedInput`.
    public let toolInput: JobJSONValue
    public let target: JobApprovalTarget
    // Claude Code's `decision_reason_type`, when it gives one: `safetyCheck` marks a write
    // to a file the CLI treats as its own configuration (FINDINGS M2 §19). Nil from Codex
    // and in records saved before it was kept.
    public let decisionReasonType: String?

    public init(requestID: String, toolName: String, displayName: String, inputSummary: String, toolInput: JobJSONValue, target: JobApprovalTarget, decisionReasonType: String? = nil) {
        self.requestID = requestID
        self.toolName = toolName
        self.displayName = displayName
        self.inputSummary = inputSummary
        self.toolInput = toolInput
        self.target = target
        self.decisionReasonType = decisionReasonType
    }
}

// What an approval request (or a refused action) would act on, as far as the CLI says;
// the card shows it.
public enum JobApprovalTarget: Codable, Hashable, Sendable {
    // A shell command, with the folder it runs in when the CLI reports one.
    case command(commandLine: String, workingDirectoryPath: String?)
    // The files a write or edit would change, or the file or folder a read or search
    // would look at. A Codex file change can touch several.
    case files(paths: [String])
    // The address a fetch would read, in full: its query can carry data out.
    case url(String)
    // A tool of one of the job's connectors (`mcp__<server>__<tool>`), named by the
    // connector's display name from the job's record, never by text the server sent.
    case connectorTool(connectorName: String, toolName: String)
    // The browser tools of the built-in Mac apps connector (M7). Listing shared tabs names
    // nothing; a read names the tab's title as the listing gave it (the helper refuses a
    // read whose title, address, browser and tab it didn't list in the turn) and the address.
    case browserTabList
    case browserPageRead(pageTitle: String?, address: String)
    // The CLI names no command, path or address for this tool (WebSearch…).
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

// The user's answer to one approval request. Every request is asked: no answer covers
// a later one. A stored "allow for this job" grant can't yet be kept from covering more
// than the user saw (an agent can rewrite the scripts a command runs, or swap a granted
// path for a link), so there is none.
public enum JobApprovalDecision: Codable, Hashable, Sendable {
    case allowOnce
    // The message is passed back to the agent as the reason (Claude shows it as the
    // tool result), so it can carry on another way. Codex `decline`.
    case deny(message: String)
    // Codex `cancel`: refuse and also stop the turn, where deny lets the agent carry on.
    // Stage 2 decides how Claude, which has no such answer, carries it out.
    case cancel
}
