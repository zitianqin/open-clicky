import Foundation

// One line a job's `claude -p --output-format stream-json --verbose` prints, reduced to
// what a job acts on. The chat decoder (`ClaudeStreamEvent`) has no tools, approvals or
// structured output, so jobs decode their own events here, reusing its result and
// control-response types. Unknown event types decode as `unknown`, so new CLI events
// don't break a job. Recorded examples: Tests/OpenClickyCoreTests/Fixtures/Jobs.
enum ClaudeJobStreamEvent: Sendable, Equatable {
    // `system/init`: once per turn, before anything else.
    case systemInitialization(ClaudeJobSystemInitialization)
    // An `assistant` message: text and tool calls.
    case assistantMessage(contentBlocks: [ClaudeJobAssistantContentBlock])
    // A `user` message carrying tool results.
    case toolResults(ClaudeJobToolResults)
    // The CLI asking the host something (`control_request`).
    case controlRequest(ClaudeJobControlRequest)
    // The answer to a control request the host sent (an interrupt).
    case controlResponse(ClaudeControlResponse)
    // The turn's one terminal event, interrupted turns included.
    case result(ClaudeJobTurnResult)
    // Anything else, named for logs, for example "system/status" or "rate_limit_event".
    case unknown(description: String)

    static func decode(line: String) throws -> ClaudeJobStreamEvent {
        try JSONDecoder().decode(ClaudeJobStreamEvent.self, from: Data(line.utf8))
    }

    // Whether the event shows the session acting: a tool call, its result, an approval
    // request, or a finished turn. A job only lets one through once `system/init` has
    // shown the session is the locked-down one asked for. An error `result` is the
    // exception: the CLI ends a turn that never started that way, with no init at all
    // (a `--resume` that finds no conversation, FINDINGS §11 and §12), and its message is
    // the failure to report.
    var showsTheSessionActing: Bool {
        switch self {
        case .assistantMessage(let contentBlocks):
            return contentBlocks.contains { contentBlock in
                if case .toolUse = contentBlock { true } else { false }
            }
        case .toolResults(let toolResults):
            return !toolResults.toolResults.isEmpty
        case .controlRequest:
            return true
        case .result(let turnResult):
            return !turnResult.turnResult.isError
        case .systemInitialization, .controlResponse, .unknown:
            return false
        }
    }
}

// The `type` and `subtype` of an output line that didn't decode as an event, to tell
// an unreadable session start or turn result (which must fail the job) from a line a
// job can skip.
struct ClaudeJobStreamLineKind: Decodable {
    static let systemType = "system"
    static let initializationSubtype = "init"
    static let resultType = "result"

    let type: String?
    let subtype: String?

    static func of(line: String) -> ClaudeJobStreamLineKind? {
        try? JSONDecoder().decode(ClaudeJobStreamLineKind.self, from: Data(line.utf8))
    }

    var isSystemInitialization: Bool {
        type == Self.systemType && subtype == Self.initializationSubtype
    }

    var isTurnResult: Bool {
        type == Self.resultType
    }
}

// Every field is required: an init that leaves one out can't show the lockdown held, so
// it doesn't decode and the job fails (every recorded init, 2.1.340 and 2.1.341, has them all).
struct ClaudeJobSystemInitialization: Sendable, Equatable, Decodable {
    // A plugin the session loaded. `path` is "builtin" for Claude Code's own, and the
    // plugin's folder for any other (FINDINGS M2 §13, §20). Read so that an init without
    // the field fails, but not checked (see `ClaudeJobSession.checkLockdown`).
    struct Plugin: Sendable, Equatable, Decodable {
        let name: String
        let path: String
    }

    // An MCP server the session connected to, or tried to. Status "connected" when it
    // started, "failed" when it didn't answer in time or exited (FINDINGS M2 §15, §22);
    // optional so that a plain job's empty list never depends on it, and a connector job
    // treats a missing status as not connected.
    struct MCPServer: Sendable, Equatable, Decodable {
        static let connectedStatus = "connected"

        let name: String
        let status: String?
    }

    // The folder the CLI runs in, as it resolved it (`/private/tmp/…` for `/tmp/…`).
    let workingDirectoryPath: String
    // The tools the session really has: unknown `--tools` names are dropped silently.
    let toolNames: [String]
    let permissionMode: String
    let sessionID: String
    let mcpServers: [MCPServer]
    // Skills Claude Code loaded itself, which a job must never have: a job reads its
    // copied skills as files (`JobSkillSnapshot`).
    let skillNames: [String]
    let slashCommands: [String]
    let plugins: [Plugin]
    // Folders beyond the job's that the file tools may reach (`--add-dir`).
    let additionalDirectories: [String]

    private enum CodingKeys: String, CodingKey {
        case workingDirectoryPath = "cwd"
        case toolNames = "tools"
        case permissionMode
        case sessionID = "session_id"
        case mcpServers = "mcp_servers"
        case skillNames = "skills"
        case slashCommands = "slash_commands"
        case plugins
        case additionalDirectories = "additional_directories"
    }
}

enum ClaudeJobAssistantContentBlock: Sendable, Equatable, Decodable {
    case text(String)
    case toolUse(ClaudeJobToolUse)
    // Thinking and any other block type; nothing a job shows.
    case other(type: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case text
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let blockType = try container.decode(String.self, forKey: .type)
        switch blockType {
        case "text":
            self = .text(try container.decode(String.self, forKey: .text))
        case "tool_use":
            self = .toolUse(try ClaudeJobToolUse(from: decoder))
        default:
            self = .other(type: blockType)
        }
    }
}

struct ClaudeJobToolUse: Sendable, Equatable, Decodable {
    let toolUseID: String
    let toolName: String
    let input: JobJSONValue

    private enum CodingKeys: String, CodingKey {
        case toolUseID = "id"
        case toolName = "name"
        case input
    }
}

// The tool results in one `user` message. `tool_use_result` is the CLI's structured
// form of the result (for TaskCreate, the created task and its id); it describes the
// message's tool result, and is absent for some tools.
struct ClaudeJobToolResults: Sendable, Equatable {
    struct ToolResult: Sendable, Equatable, Decodable {
        let toolUseID: String
        let isError: Bool

        private enum CodingKeys: String, CodingKey {
            case type
            case toolUseID = "tool_use_id"
            case isError = "is_error"
        }

        init(toolUseID: String, isError: Bool) {
            self.toolUseID = toolUseID
            self.isError = isError
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            toolUseID = try container.decode(String.self, forKey: .toolUseID)
            isError = try container.decodeIfPresent(Bool.self, forKey: .isError) ?? false
        }
    }

    let toolResults: [ToolResult]
    let structuredToolResult: JobJSONValue?
}

enum ClaudeJobControlRequest: Sendable, Equatable {
    // Permission to run a tool call the permission mode doesn't allow by itself.
    case canUseTool(ClaudeJobCanUseToolRequest)
    // A request jobs don't model. It is refused (fail closed).
    case unsupported(requestID: String, subtype: String)

    var requestID: String {
        switch self {
        case .canUseTool(let canUseToolRequest):
            return canUseToolRequest.requestID
        case .unsupported(let requestID, _):
            return requestID
        }
    }
}

// `{"type":"control_request","request_id":…,"request":{"subtype":"can_use_tool",…}}`,
// measured in FINDINGS §3.
struct ClaudeJobCanUseToolRequest: Sendable, Equatable {
    let requestID: String
    let toolName: String
    let displayName: String?
    // The CLI's one-line summary, for example "output/a.txt" for a Write.
    let description: String?
    let input: JobJSONValue
    let decisionReasonType: String?

    // The card's request; its target is read from the input, or for a connector's tool
    // from the job's connectors (`JobApprovalTarget.ofClaudeToolCall`).
    func approvalRequest(turnConnectors: [JobTurnConnector]) -> JobApprovalRequest {
        JobApprovalRequest(
            requestID: requestID,
            toolName: toolName,
            displayName: displayName ?? toolName,
            inputSummary: description ?? "",
            toolInput: input,
            target: .ofClaudeToolCall(toolName: toolName, toolInput: input, turnConnectors: turnConnectors),
            decisionReasonType: decisionReasonType
        )
    }

    // The request as a refused action, for a request denied without asking.
    func refusedAction(turnConnectors: [JobTurnConnector]) -> JobRefusedAction {
        JobRefusedAction(toolName: toolName, target: .ofClaudeToolCall(toolName: toolName, toolInput: input, turnConnectors: turnConnectors))
    }
}

extension JobApprovalTarget {
    // What a Claude tool call would act on, read from its input, for approval requests and
    // refused actions alike: WebFetch's `url` in full (query included, since a query can
    // carry data out), `file_path` for the file tools, `path` for Glob and Grep (refused
    // without asking when outside the job folder, FINDINGS §10), `command` for a shell
    // tool (none is enabled for jobs, but a request for one must still show the command).
    // A connector's tool shows the connector's current name and the tool; its input is shown raw.
    static func ofClaudeToolCall(toolName: String, toolInput: JobJSONValue, turnConnectors: [JobTurnConnector]) -> JobApprovalTarget {
        // The tool is matched by the server name the record fixes, and named on the card by
        // the connector's name in Settings now, which is what the user knows it by.
        if let turnConnector = turnConnectors.first(where: { toolName.hasPrefix($0.attachment.toolNamePrefix) }) {
            let serverToolName = String(toolName.dropFirst(turnConnector.attachment.toolNamePrefix.count))
            // The built-in connector's browser tools say what they read (plan Revision 1
            // item 10) rather than naming the connector.
            if MacAppsConnector.isReserved(turnConnector.definition.id), let browserToolName = BrowserToolName(rawValue: serverToolName) {
                switch browserToolName {
                case .listSharedTabs:
                    return .browserTabList
                case .readPage:
                    if let address = toolInput[field: "url"]?.asString {
                        return .browserPageRead(pageTitle: toolInput[field: "title"]?.asString, address: address)
                    }
                }
            }
            return .connectorTool(connectorName: turnConnector.definition.displayName, toolName: serverToolName)
        }
        if ClaudeJobToolName(rawValue: toolName) == .webFetch, let url = toolInput[field: "url"]?.asString {
            return .url(url)
        }
        if let filePath = toolInput[field: "file_path"]?.asString {
            return .files(paths: [filePath])
        }
        if let searchedPath = toolInput[field: "path"]?.asString {
            return .files(paths: [searchedPath])
        }
        if let commandLine = toolInput[field: "command"]?.asString {
            return .command(commandLine: commandLine, workingDirectoryPath: nil)
        }
        return .unspecified
    }
}

// One entry of a turn result's `permission_denials` (FINDINGS §3): a tool call the CLI
// refused during the turn.
struct JobRefusedToolUse: Sendable, Hashable, Decodable {
    let toolName: String
    let toolInput: JobJSONValue

    func refusedAction(turnConnectors: [JobTurnConnector]) -> JobRefusedAction {
        JobRefusedAction(toolName: toolName, target: .ofClaudeToolCall(toolName: toolName, toolInput: toolInput, turnConnectors: turnConnectors))
    }

    private enum CodingKeys: String, CodingKey {
        case toolName = "tool_name"
        case toolInput = "tool_input"
    }
}

// The tokens and list-price cost one model used since the previous `result`
// (`model_usage_since_last_result.<model>`), which is the turn's own share. The
// session-wide totals beside it would count earlier turns again.
struct ClaudeJobModelUsage: Sendable, Equatable, Decodable {
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadInputTokens: Int
    let cacheCreationInputTokens: Int
    let costUSD: Decimal
}

struct ClaudeJobTurnResult: Sendable, Equatable, Decodable {
    // Subtype, error flag, text and error messages, read the same way as chat turns.
    let turnResult: ClaudeTurnResult
    // The `--json-schema` object; null when the turn was interrupted or failed.
    let structuredOutput: JobJSONValue?
    // For example "completed", or "aborted_streaming" after an interrupt.
    let terminalReason: String?
    let refusedToolUses: [JobRefusedToolUse]
    let usageSinceLastResultByModel: [String: ClaudeJobModelUsage]

    private enum CodingKeys: String, CodingKey {
        case structuredOutput = "structured_output"
        case terminalReason = "terminal_reason"
        case refusedToolUses = "permission_denials"
        case usageSinceLastResultByModel = "model_usage_since_last_result"
    }

    init(from decoder: any Decoder) throws {
        turnResult = try ClaudeTurnResult(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        structuredOutput = try container.decodeIfPresent(JobJSONValue.self, forKey: .structuredOutput)
        terminalReason = try container.decodeIfPresent(String.self, forKey: .terminalReason)
        refusedToolUses = try container.decodeIfPresent([JobRefusedToolUse].self, forKey: .refusedToolUses) ?? []
        usageSinceLastResultByModel = try container.decodeIfPresent([String: ClaudeJobModelUsage].self, forKey: .usageSinceLastResultByModel) ?? [:]
    }

    // The turn's usage summed over its models. Cache writes count as input: they are
    // input the model processed this turn, only cached for later.
    var usageSinceLastResult: JobUsage {
        let modelUsages = Array(usageSinceLastResultByModel.values)
        return JobUsage(
            inputTokens: modelUsages.reduce(0) { $0 + $1.inputTokens + $1.cacheCreationInputTokens },
            outputTokens: modelUsages.reduce(0) { $0 + $1.outputTokens },
            cachedInputTokens: modelUsages.reduce(0) { $0 + $1.cacheReadInputTokens },
            estimatedCostUSD: modelUsages.reduce(Decimal(0)) { $0 + $1.costUSD }
        )
    }

    // The `subtype` of a result for a turn Claude Code stopped at `--max-budget-usd`, with
    // `is_error` true and `terminal_reason` "budget_exhausted" (FINDINGS §29). The subtype
    // alone decides: it names the cause, while `terminal_reason` is informational.
    static let spendLimitReachedSubtype = "error_max_budget_usd"

    var reportsSpendLimitReached: Bool {
        turnResult.isError && turnResult.subtype == Self.spendLimitReachedSubtype
    }

    // The start of the error a `--resume` reports, with no `system/init`, when the CLI no
    // longer has the session's conversation (FINDINGS §11, §12). Only the message tells
    // it apart from other errors before init.
    static let conversationNotFoundErrorPrefix = "No conversation found with session ID"

    var reportsConversationNotFound: Bool {
        turnResult.isError && turnResult.errorMessages.contains { $0.hasPrefix(Self.conversationNotFoundErrorPrefix) }
    }

    // The final message, or nil when the turn produced none (interrupted or failed).
    // Throws when the object doesn't match `JobFinalMessage`.
    func decodeFinalMessage() throws -> JobFinalMessage? {
        guard let structuredOutput, structuredOutput != .null else { return nil }
        return try JSONDecoder().decode(JobFinalMessage.self, from: JSONEncoder().encode(structuredOutput))
    }
}

extension ClaudeJobStreamEvent: Decodable {
    private enum TopLevelCodingKeys: String, CodingKey {
        case type
        case subtype
        case message
        case requestID = "request_id"
        case request
        case response
        case structuredToolResult = "tool_use_result"
    }

    private enum MessageCodingKeys: String, CodingKey {
        case content
    }

    private enum ControlRequestCodingKeys: String, CodingKey {
        case subtype
        case toolName = "tool_name"
        case displayName = "display_name"
        case description
        case input
        case decisionReasonType = "decision_reason_type"
    }

    // A `user` message's content: an array of blocks, or plain text for a prompt echo.
    private enum UserMessageContent: Decodable {
        case blocks([UserContentBlock])
        case text

        init(from decoder: any Decoder) throws {
            let singleValueContainer = try decoder.singleValueContainer()
            if (try? singleValueContainer.decode(String.self)) != nil {
                self = .text
            } else {
                self = .blocks(try singleValueContainer.decode([UserContentBlock].self))
            }
        }
    }

    private enum UserContentBlock: Decodable {
        case toolResult(ClaudeJobToolResults.ToolResult)
        case other

        private enum CodingKeys: String, CodingKey {
            case type
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if try container.decode(String.self, forKey: .type) == "tool_result" {
                self = .toolResult(try ClaudeJobToolResults.ToolResult(from: decoder))
            } else {
                self = .other
            }
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: TopLevelCodingKeys.self)
        let eventType = try container.decode(String.self, forKey: .type)
        switch eventType {
        case ClaudeJobStreamLineKind.systemType:
            let subtype = try container.decodeIfPresent(String.self, forKey: .subtype) ?? ""
            if subtype == ClaudeJobStreamLineKind.initializationSubtype {
                self = .systemInitialization(try ClaudeJobSystemInitialization(from: decoder))
            } else {
                self = .unknown(description: "system/\(subtype)")
            }
        case "assistant":
            let messageContainer = try container.nestedContainer(keyedBy: MessageCodingKeys.self, forKey: .message)
            self = .assistantMessage(contentBlocks: try messageContainer.decode([ClaudeJobAssistantContentBlock].self, forKey: .content))
        case "user":
            let messageContainer = try container.nestedContainer(keyedBy: MessageCodingKeys.self, forKey: .message)
            let toolResults: [ClaudeJobToolResults.ToolResult]
            switch try messageContainer.decode(UserMessageContent.self, forKey: .content) {
            case .text:
                toolResults = []
            case .blocks(let contentBlocks):
                toolResults = contentBlocks.compactMap { contentBlock in
                    guard case .toolResult(let toolResult) = contentBlock else { return nil }
                    return toolResult
                }
            }
            self = .toolResults(ClaudeJobToolResults(
                toolResults: toolResults,
                structuredToolResult: try container.decodeIfPresent(JobJSONValue.self, forKey: .structuredToolResult)
            ))
        case "control_request":
            let requestID = try container.decode(String.self, forKey: .requestID)
            let requestContainer = try container.nestedContainer(keyedBy: ControlRequestCodingKeys.self, forKey: .request)
            let subtype = try requestContainer.decode(String.self, forKey: .subtype)
            if subtype == "can_use_tool" {
                self = .controlRequest(.canUseTool(ClaudeJobCanUseToolRequest(
                    requestID: requestID,
                    toolName: try requestContainer.decode(String.self, forKey: .toolName),
                    displayName: try requestContainer.decodeIfPresent(String.self, forKey: .displayName),
                    description: try requestContainer.decodeIfPresent(String.self, forKey: .description),
                    input: try requestContainer.decode(JobJSONValue.self, forKey: .input),
                    decisionReasonType: try requestContainer.decodeIfPresent(String.self, forKey: .decisionReasonType)
                )))
            } else {
                self = .controlRequest(.unsupported(requestID: requestID, subtype: subtype))
            }
        case "control_response":
            self = .controlResponse(try container.decode(ClaudeControlResponse.self, forKey: .response))
        case ClaudeJobStreamLineKind.resultType:
            self = .result(try ClaudeJobTurnResult(from: decoder))
        default:
            self = .unknown(description: eventType)
        }
    }
}

// The control responses a job writes on the CLI's stdin, in the shapes measured in
// FINDINGS §3:
//   allow:   {"type":"control_response","response":{"subtype":"success","request_id":…,
//             "response":{"behavior":"allow","updatedInput":<the request's input>}}}
//   deny:    …"response":{"behavior":"deny","message":…}
//   refused: {"type":"control_response","response":{"subtype":"error","request_id":…,"error":…}}
enum ClaudeJobControlResponseLine {
    // Echoes the input exactly as the CLI sent it, so the tool runs what the user saw.
    static func allow(requestID: String, toolInput: JobJSONValue) -> String {
        successLine(requestID: requestID, permissionDecision: .object([
            "behavior": .string("allow"),
            "updatedInput": toolInput,
        ]))
    }

    // The message becomes the tool's error result, so the agent knows why.
    static func deny(requestID: String, message: String) -> String {
        successLine(requestID: requestID, permissionDecision: .object([
            "behavior": .string("deny"),
            "message": .string(message),
        ]))
    }

    // For a request jobs don't model.
    static func refuse(requestID: String, errorMessage: String) -> String {
        encodeAsSingleLine(.object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("error"),
                "request_id": .string(requestID),
                "error": .string(errorMessage),
            ]),
        ]))
    }

    private static func successLine(requestID: String, permissionDecision: JobJSONValue) -> String {
        encodeAsSingleLine(.object([
            "type": .string("control_response"),
            "response": .object([
                "subtype": .string("success"),
                "request_id": .string(requestID),
                "response": permissionDecision,
            ]),
        ]))
    }

    private static func encodeAsSingleLine(_ line: JobJSONValue) -> String {
        let encoder = JSONEncoder()
        // Sorted for stable output; JSONEncoder never pretty-prints unless asked, so the
        // line has no raw newlines.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(line), as: UTF8.self)
        } catch {
            // Only non-finite numbers fail to encode, and the CLI's JSON input has none.
            preconditionFailure("Encoding a control response failed: \(error)")
        }
    }
}
