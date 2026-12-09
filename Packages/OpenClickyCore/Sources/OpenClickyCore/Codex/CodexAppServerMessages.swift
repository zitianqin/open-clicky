import Foundation

// The id of a JSON-RPC request in either direction. OpenClicky numbers its own
// requests; Codex numbered its requests to us too (measured on 0.167.0: the first
// approval request had id 0), but the protocol allows strings, so both are kept.
enum CodexRequestID: Sendable, Hashable, Codable, CustomStringConvertible {
    case number(Int)
    case text(String)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            self = .number(number)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let number):
            try container.encode(number)
        case .text(let text):
            try container.encode(text)
        }
    }

    var description: String {
        switch self {
        case .number(let number):
            return String(number)
        case .text(let text):
            return text
        }
    }
}

// One line `codex app-server` printed on stdout, reduced to what OpenClicky acts on.
// The wire format is JSON-RPC without the `jsonrpc` field:
// - a response has an `id` and no `method`
// - a notification has a `method` and no `id`
// - a request from Codex to us (an approval, a tool call…) has both
//
// Recorded examples live in Tests/OpenClickyCoreTests/Fixtures/codex-*.transcript.
enum CodexIncomingMessage: Sendable, Equatable {
    case response(CodexResponse)
    case notification(CodexServerNotification, scope: CodexMessageScope)
    case serverRequest(id: CodexRequestID, method: String, scope: CodexMessageScope)

    static func decode(line: String) throws -> CodexIncomingMessage {
        let lineData = Data(line.utf8)
        let envelope = try JSONDecoder().decode(Envelope.self, from: lineData)
        let scope = CodexMessageScope(
            codexThreadID: envelope.params?.threadId ?? envelope.params?.thread?.id ?? envelope.params?.conversationId,
            codexTurnID: envelope.params?.turnId ?? envelope.params?.turn?.id
        )
        switch (envelope.id, envelope.method) {
        case (let requestID?, let method?):
            return .serverRequest(id: requestID, method: method, scope: scope)
        case (nil, let method?):
            return .notification(CodexServerNotification.decode(method: method, lineData: lineData), scope: scope)
        case (let requestID?, nil):
            if let error = envelope.error {
                return .response(CodexResponse(id: requestID, outcome: .failure(error)))
            }
            return .response(CodexResponse(id: requestID, outcome: .success(resultLine: lineData)))
        case (nil, nil):
            throw CodexMessageDecodingError.neitherIDNorMethod
        }
    }

    private struct Envelope: Decodable {
        let id: CodexRequestID?
        let method: String?
        let error: CodexResponseError?
        let params: ScopeParameters?
    }

    // Where a message says which thread and turn it is about: `threadId` and `turnId`
    // on most, the `thread` or `turn` object itself on `thread/started`, `turn/started`
    // and `turn/completed`, and `conversationId` (the thread's id under its old name)
    // on the legacy `execCommandApproval` and `applyPatchApproval` requests, so a
    // sub-agent's legacy request is still traced to its own thread. Decoded leniently: an unexpected shape leaves the scope
    // unknown rather than making the whole line unreadable, so a message is never
    // dropped over its scope.
    private struct ScopeParameters: Decodable {
        let threadId: String?
        let turnId: String?
        let thread: IdentifiedObject?
        let turn: IdentifiedObject?
        let conversationId: String?

        private enum CodingKeys: String, CodingKey {
            case threadId
            case turnId
            case thread
            case turn
            case conversationId
        }

        init(from decoder: any Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            threadId = (try? container?.decodeIfPresent(String.self, forKey: .threadId)) ?? nil
            turnId = (try? container?.decodeIfPresent(String.self, forKey: .turnId)) ?? nil
            thread = (try? container?.decodeIfPresent(IdentifiedObject.self, forKey: .thread)) ?? nil
            turn = (try? container?.decodeIfPresent(IdentifiedObject.self, forKey: .turn)) ?? nil
            conversationId = (try? container?.decodeIfPresent(String.self, forKey: .conversationId)) ?? nil
        }
    }

    private struct IdentifiedObject: Decodable {
        let id: String
    }
}

// Which thread and turn a notification or request from Codex belongs to, when it says.
// A thread other than OpenClicky's is a sub-agent Codex started (measured on 0.167.0:
// `spawn_agent` creates a child thread whose events arrive on the same connection).
struct CodexMessageScope: Sendable, Equatable {
    let codexThreadID: String?
    let codexTurnID: String?
}

enum CodexMessageDecodingError: Error, Sendable, Equatable {
    case neitherIDNorMethod
}

// Codex's answer to one of our requests. The result's shape depends on which request
// it answers, which only the sender knows, so it is decoded on demand.
struct CodexResponse: Sendable, Equatable {
    enum Outcome: Sendable, Equatable {
        case success(resultLine: Data)
        case failure(CodexResponseError)
    }

    let id: CodexRequestID
    let outcome: Outcome

    static func decodeResult<Result: Decodable>(_ resultType: Result.Type, fromResultLine resultLine: Data) throws -> Result {
        try JSONDecoder().decode(ResultEnvelope<Result>.self, from: resultLine).result
    }

    private struct ResultEnvelope<Result: Decodable>: Decodable {
        let result: Result
    }
}

// A JSON-RPC error, for example `{"code":-32600,"message":"no active turn to interrupt"}`.
struct CodexResponseError: Sendable, Equatable, Decodable {
    let code: Int
    let message: String
}

// The notifications OpenClicky acts on. Everything else (thread status, token usage,
// warnings, MCP start-up…) decodes as `unknown` and is ignored, so notifications added
// in later Codex versions don't break parsing. Item-scoped and hook notifications are
// the exception: whatever their name, they are checked (see `CodexTurnTracker`).
enum CodexServerNotification: Sendable, Equatable {
    // `item/agentMessage/delta`: a piece of the answer text.
    case agentMessageDelta(codexTurnID: String, delta: String)
    // `item/started` and `item/completed`.
    case itemLifecycle(codexTurnID: String, itemType: CodexThreadItemType)
    // Any other item-scoped notification, `item/<itemType>/<event>`, for example
    // `item/reasoning/textDelta` or `item/commandExecution/outputDelta`.
    case itemActivity(codexTurnID: String?, itemType: CodexThreadItemType)
    // An item-scoped notification whose parameters didn't decode. The item type is
    // unknown, so the safety check has to treat it as forbidden.
    case unreadableItemNotification(method: String)
    // Any other notification OpenClicky reads whose parameters didn't decode.
    case unreadableNotification(method: String)
    // A notification that means Codex acted beyond answering, outside any item:
    // `hook/started` and `hook/completed` (one of the user's hook programs ran, or any
    // later `hook/*` event) and `turn/diff/updated` (files changed during the turn).
    case forbiddenActivity(method: String)
    // `turn/completed`: the one terminal event of every turn, interrupted ones included.
    case turnCompleted(CodexTurn)
    // `error`: a turn error, possibly one Codex is about to retry.
    case error(CodexErrorNotification)
    // `account/rateLimits/updated`.
    case rateLimitsUpdated(CodexRateLimitSnapshot)
    case unknown(method: String)

    private enum KnownMethod: String {
        case agentMessageDelta = "item/agentMessage/delta"
        case itemStarted = "item/started"
        case itemCompleted = "item/completed"
        case turnCompleted = "turn/completed"
        case error = "error"
        case rateLimitsUpdated = "account/rateLimits/updated"
    }

    // Every item-scoped notification method starts with this.
    private static let itemScopedMethodPrefix = "item/"
    // Every hook notification method starts with this.
    private static let hookMethodPrefix = "hook/"
    private static let turnDiffUpdatedMethod = "turn/diff/updated"

    fileprivate static func decode(method: String, lineData: Data) -> CodexServerNotification {
        do {
            switch KnownMethod(rawValue: method) {
            case .agentMessageDelta:
                let parameters = try decodeParameters(AgentMessageDeltaParameters.self, from: lineData)
                return .agentMessageDelta(codexTurnID: parameters.turnId, delta: parameters.delta)
            case .itemStarted, .itemCompleted:
                let parameters = try decodeParameters(ItemLifecycleParameters.self, from: lineData)
                return .itemLifecycle(codexTurnID: parameters.turnId, itemType: parameters.item.type)
            case .turnCompleted:
                return .turnCompleted(try decodeParameters(TurnCompletedParameters.self, from: lineData).turn)
            case .error:
                return .error(try decodeParameters(CodexErrorNotification.self, from: lineData))
            case .rateLimitsUpdated:
                return .rateLimitsUpdated(try decodeParameters(RateLimitsUpdatedParameters.self, from: lineData).rateLimits)
            case nil:
                return decodeOtherNotification(method: method, lineData: lineData)
            }
        } catch {
            return method.hasPrefix(itemScopedMethodPrefix) ? .unreadableItemNotification(method: method) : .unreadableNotification(method: method)
        }
    }

    private static func decodeOtherNotification(method: String, lineData: Data) -> CodexServerNotification {
        if method.hasPrefix(hookMethodPrefix) || method == turnDiffUpdatedMethod {
            return .forbiddenActivity(method: method)
        }
        guard method.hasPrefix(itemScopedMethodPrefix) else {
            return .unknown(method: method)
        }
        let methodComponents = method.split(separator: "/", omittingEmptySubsequences: false)
        guard methodComponents.count == 3, !methodComponents[1].isEmpty else {
            return .unreadableItemNotification(method: method)
        }
        let codexTurnID = try? decodeParameters(OptionalTurnParameters.self, from: lineData).turnId
        return .itemActivity(codexTurnID: codexTurnID, itemType: CodexThreadItemType(rawValue: String(methodComponents[1])))
    }

    private static func decodeParameters<Parameters: Decodable>(_ parametersType: Parameters.Type, from lineData: Data) throws -> Parameters {
        try JSONDecoder().decode(ParametersEnvelope<Parameters>.self, from: lineData).params
    }

    private struct ParametersEnvelope<Parameters: Decodable>: Decodable {
        let params: Parameters
    }

    private struct AgentMessageDeltaParameters: Decodable {
        let turnId: String
        let delta: String
    }

    private struct ItemLifecycleParameters: Decodable {
        let turnId: String
        let item: CodexThreadItem
    }

    private struct OptionalTurnParameters: Decodable {
        let turnId: String?
    }

    private struct TurnCompletedParameters: Decodable {
        let turn: CodexTurn
    }

    private struct RateLimitsUpdatedParameters: Decodable {
        let rateLimits: CodexRateLimitSnapshot
    }
}

// What a thread item is. Only the three kinds a plain question-and-answer turn
// produces are named; anything else is something Codex did beyond answering.
enum CodexThreadItemType: Sendable, Hashable, CustomStringConvertible {
    case userMessage
    case agentMessage
    case reasoning
    // commandExecution, fileChange, mcpToolCall, dynamicToolCall, webSearch, … and
    // whatever later versions add.
    case other(String)

    init(rawValue: String) {
        switch rawValue {
        case "userMessage":
            self = .userMessage
        case "agentMessage":
            self = .agentMessage
        case "reasoning":
            self = .reasoning
        default:
            self = .other(rawValue)
        }
    }

    // OpenClicky's safety rule: a turn may only contain the user's message, the
    // model's reasoning and its answer. Anything else means the agent acted.
    var isAllowedInOpenClickyTurns: Bool {
        switch self {
        case .userMessage, .agentMessage, .reasoning:
            return true
        case .other:
            return false
        }
    }

    var description: String {
        switch self {
        case .userMessage:
            return "userMessage"
        case .agentMessage:
            return "agentMessage"
        case .reasoning:
            return "reasoning"
        case .other(let rawValue):
            return rawValue
        }
    }
}

// Only the item's type is read: the answer text comes from the streamed deltas.
struct CodexThreadItem: Sendable, Equatable, Decodable {
    let type: CodexThreadItemType

    private enum CodingKeys: String, CodingKey {
        case type
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = CodexThreadItemType(rawValue: try container.decode(String.self, forKey: .type))
    }
}

struct CodexTurn: Sendable, Equatable, Decodable {
    let id: String
    let status: CodexTurnStatus
    let error: CodexTurnError?
    // On `turn/completed` this is a summary (measured: the final answer item), and
    // empty for interrupted turns.
    let items: [CodexThreadItem]

    private enum CodingKeys: String, CodingKey {
        case id
        case status
        case error
        case items
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        status = CodexTurnStatus(rawValue: try container.decode(String.self, forKey: .status))
        error = try container.decodeIfPresent(CodexTurnError.self, forKey: .error)
        items = try container.decodeIfPresent([CodexThreadItem].self, forKey: .items) ?? []
    }
}

enum CodexTurnStatus: Sendable, Equatable {
    case completed
    case interrupted
    case failed
    case inProgress
    case unrecognized(String)

    init(rawValue: String) {
        switch rawValue {
        case "completed":
            self = .completed
        case "interrupted":
            self = .interrupted
        case "failed":
            self = .failed
        case "inProgress":
            self = .inProgress
        default:
            self = .unrecognized(rawValue)
        }
    }
}

struct CodexTurnError: Sendable, Equatable, Decodable {
    let message: String
    let codexErrorInfo: CodexErrorInfo?
}

// Codex's machine-readable error category: a bare string ("usageLimitExceeded") or a
// single-key object carrying details ({"httpConnectionFailed":{…}}). Only the account
// limit categories change what OpenClicky does; the rest are kept by name for logs.
enum CodexErrorInfo: Sendable, Equatable, Decodable {
    case usageLimitExceeded
    case rateLimitExceeded
    case other(String)

    init(name: String) {
        switch name {
        case "usageLimitExceeded":
            self = .usageLimitExceeded
        case "rateLimitExceeded":
            self = .rateLimitExceeded
        default:
            self = .other(name)
        }
    }

    init(from decoder: any Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            self.init(name: name)
            return
        }
        let container = try decoder.container(keyedBy: CategoryNameCodingKey.self)
        guard let categoryKey = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "codexErrorInfo object has no category key"))
        }
        self.init(name: categoryKey.stringValue)
    }

    var isAccountLimit: Bool {
        switch self {
        case .usageLimitExceeded, .rateLimitExceeded:
            return true
        case .other:
            return false
        }
    }

    private struct CategoryNameCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            return nil
        }
    }
}

struct CodexErrorNotification: Sendable, Equatable, Decodable {
    let error: CodexTurnError
    // True while Codex retries on its own; the turn isn't over.
    let willRetry: Bool
    let codexTurnID: String

    private enum CodingKeys: String, CodingKey {
        case error
        case willRetry
        case codexTurnID = "turnId"
    }
}

// The part of `account/rateLimits/updated` OpenClicky reads. Plan type, credits and
// usage percentages are account details and deliberately not decoded.
struct CodexRateLimitSnapshot: Sendable, Equatable, Decodable {
    // Set while the account is over a limit, for example "rate_limit_reached" or
    // "workspace_member_usage_limit_reached"; null otherwise (measured on every turn).
    let rateLimitReachedType: String?
}

// `thread/start`'s answer.
struct CodexThreadStartResult: Sendable, Equatable, Decodable {
    struct Thread: Sendable, Equatable, Decodable {
        let id: String
    }

    let thread: Thread
    // The model Codex resolved for this thread (its default when none was chosen).
    let model: String
}

// `turn/start`'s answer; only the new turn's id is needed.
struct CodexTurnStartResult: Sendable, Equatable, Decodable {
    struct Turn: Sendable, Equatable, Decodable {
        let id: String
    }

    let turn: Turn
}

// One page of `model/list`.
struct CodexModelListResult: Sendable, Equatable, Decodable {
    let data: [CodexModelOption]
    let nextCursor: String?
}
