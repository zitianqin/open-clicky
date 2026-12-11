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

// The notifications OpenClicky acts on. Everything else (thread status, warnings, MCP
// start-up…) decodes as `unknown` and is ignored, so notifications added in later
// Codex versions don't break parsing. Item-scoped and hook notifications are the
// exception: whatever their name, they are checked (see `CodexActivityCheck`).
enum CodexServerNotification: Sendable, Equatable {
    // `item/agentMessage/delta`: a piece of the answer text.
    case agentMessageDelta(codexTurnID: String, delta: String)
    // `item/started` (`isStarting`) and `item/completed`.
    case itemLifecycle(codexTurnID: String, item: CodexThreadItem, isStarting: Bool)
    // Any other item-scoped notification, `item/<itemType>/<event>`, for example
    // `item/reasoning/textDelta` or `item/commandExecution/outputDelta`.
    case itemActivity(codexTurnID: String?, itemType: CodexThreadItemType)
    // An item-scoped notification whose parameters didn't decode. The item type is
    // unknown, so the safety check has to treat it as forbidden.
    case unreadableItemNotification(method: String)
    // Any other notification OpenClicky reads whose parameters didn't decode.
    case unreadableNotification(method: String)
    // `hook/started` and `hook/completed` (one of the user's hook programs ran), or any
    // later `hook/*` event.
    case hookActivity(method: String)
    // `turn/diff/updated`: files changed during the turn.
    case turnDiffUpdated
    // `thread/settings/updated`: the sandbox, approval policy and model the thread now
    // runs with (measured on 0.167.0: sent after every `turn/start`).
    case threadSettingsUpdated(CodexThreadSettings)
    // `turn/plan/updated`: the whole plan, each time the model changes it with its plan
    // tool. The only way a plan arrives (FINDINGS §8).
    case turnPlanUpdated(CodexTurnPlanUpdate)
    // `thread/tokenUsage/updated`.
    case threadTokenUsageUpdated(CodexThreadTokenUsageUpdate)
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
        case threadSettingsUpdated = "thread/settings/updated"
        case turnPlanUpdated = "turn/plan/updated"
        case threadTokenUsageUpdated = "thread/tokenUsage/updated"
        case turnDiffUpdated = "turn/diff/updated"
    }

    // Notifications only job sessions read. The chat ignores them, unreadable or not,
    // as it did before jobs needed them.
    static let methodsOnlyJobsRead: Set<String> = [
        KnownMethod.threadSettingsUpdated.rawValue,
        KnownMethod.turnPlanUpdated.rawValue,
        KnownMethod.threadTokenUsageUpdated.rawValue,
    ]

    // Every item-scoped notification method starts with this.
    private static let itemScopedMethodPrefix = "item/"
    // Every hook notification method starts with this.
    private static let hookMethodPrefix = "hook/"

    fileprivate static func decode(method: String, lineData: Data) -> CodexServerNotification {
        do {
            switch KnownMethod(rawValue: method) {
            case .agentMessageDelta:
                let parameters = try decodeParameters(AgentMessageDeltaParameters.self, from: lineData)
                return .agentMessageDelta(codexTurnID: parameters.turnId, delta: parameters.delta)
            case .itemStarted, .itemCompleted:
                let parameters = try decodeParameters(ItemLifecycleParameters.self, from: lineData)
                return .itemLifecycle(codexTurnID: parameters.turnId, item: parameters.item, isStarting: method == KnownMethod.itemStarted.rawValue)
            case .turnCompleted:
                return .turnCompleted(try decodeParameters(TurnCompletedParameters.self, from: lineData).turn)
            case .error:
                return .error(try decodeParameters(CodexErrorNotification.self, from: lineData))
            case .rateLimitsUpdated:
                return .rateLimitsUpdated(try decodeParameters(RateLimitsUpdatedParameters.self, from: lineData).rateLimits)
            case .threadSettingsUpdated:
                return .threadSettingsUpdated(try decodeParameters(ThreadSettingsUpdatedParameters.self, from: lineData).threadSettings)
            case .turnPlanUpdated:
                return .turnPlanUpdated(try decodeParameters(CodexTurnPlanUpdate.self, from: lineData))
            case .threadTokenUsageUpdated:
                return .threadTokenUsageUpdated(try decodeParameters(CodexThreadTokenUsageUpdate.self, from: lineData))
            case .turnDiffUpdated:
                // Its diff isn't read: whether it is allowed at all is the activity
                // check's call, and an unreadable one must not slip through as unknown.
                return .turnDiffUpdated
            case nil:
                return decodeOtherNotification(method: method, lineData: lineData)
            }
        } catch {
            return method.hasPrefix(itemScopedMethodPrefix) ? .unreadableItemNotification(method: method) : .unreadableNotification(method: method)
        }
    }

    private static func decodeOtherNotification(method: String, lineData: Data) -> CodexServerNotification {
        if method.hasPrefix(hookMethodPrefix) {
            return .hookActivity(method: method)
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

    private struct ThreadSettingsUpdatedParameters: Decodable {
        let threadSettings: CodexThreadSettings
    }
}

// What a thread item is. The kinds some OpenClicky session allows are named (which
// session allows which is `CodexActivityPolicy`'s call); anything else is kept by name.
enum CodexThreadItemType: Sendable, Hashable, CustomStringConvertible {
    case userMessage
    case agentMessage
    case reasoning
    // A shell command (FINDINGS §8: command, cwd, status, exit code, output).
    case commandExecution
    // Files written through the patch tool (`changes[].path`, `kind`, `diff`).
    case fileChange
    // Codex summarising a long thread to fit its context window.
    case contextCompaction
    // mcpToolCall, dynamicToolCall, webSearch, … and whatever later versions add.
    case other(String)

    init(rawValue: String) {
        switch rawValue {
        case "userMessage":
            self = .userMessage
        case "agentMessage":
            self = .agentMessage
        case "reasoning":
            self = .reasoning
        case "commandExecution":
            self = .commandExecution
        case "fileChange":
            self = .fileChange
        case "contextCompaction":
            self = .contextCompaction
        default:
            self = .other(rawValue)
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
        case .commandExecution:
            return "commandExecution"
        case .fileChange:
            return "fileChange"
        case .contextCompaction:
            return "contextCompaction"
        case .other(let rawValue):
            return rawValue
        }
    }
}

// A thread item: its type, and the few fields a job reads (the chat's answer comes from
// the streamed deltas). Only the type must decode: the other fields are read leniently,
// so an item whose details change shape is still checked by its type, never dropped as
// unreadable over a field nobody needed.
struct CodexThreadItem: Sendable, Equatable, Decodable {
    // The phase Codex gives a turn's last answer: with `outputSchema` its text is the
    // final message JSON (FINDINGS §35).
    static let finalAnswerPhase = "final_answer"

    let type: CodexThreadItemType
    // An `agentMessage`'s text and phase ("commentary" or `finalAnswerPhase`).
    let text: String?
    let phase: String?
    // A `commandExecution`'s command line.
    let command: String?
    // The paths a `fileChange` writes.
    let changedFilePaths: [String]

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case phase
        case command
        case changes
    }

    private struct FileChange: Decodable {
        let path: String
    }

    init(type: CodexThreadItemType, text: String? = nil, phase: String? = nil, command: String? = nil, changedFilePaths: [String] = []) {
        self.type = type
        self.text = text
        self.phase = phase
        self.command = command
        self.changedFilePaths = changedFilePaths
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = CodexThreadItemType(rawValue: try container.decode(String.self, forKey: .type))
        text = (try? container.decodeIfPresent(String.self, forKey: .text)) ?? nil
        phase = (try? container.decodeIfPresent(String.self, forKey: .phase)) ?? nil
        command = (try? container.decodeIfPresent(String.self, forKey: .command)) ?? nil
        changedFilePaths = ((try? container.decodeIfPresent([FileChange].self, forKey: .changes)) ?? nil)?.map(\.path) ?? []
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

// A workspace-write sandbox as `turn/start` sends it (`sandboxPolicy`) and
// `thread/settings/updated` reports it. A field Codex leaves out reads as the default
// its 0.167.0 schema gives it (no roots, everything false), which is what Codex then
// applies. A sandbox of another type keeps only its type (and network access when it
// is a plain boolean).
struct CodexSandboxPolicy: Sendable, Equatable, Codable {
    static let workspaceWriteType = "workspaceWrite"

    let type: String
    let writableRoots: [String]
    let networkAccess: Bool
    // /tmp and $TMPDIR are writable in a workspace-write sandbox unless excluded.
    let excludeSlashTmp: Bool
    let excludeTmpdirEnvVar: Bool

    // A job's sandbox: only the job folder writable (it is also the thread's `cwd`),
    // no network for commands, and neither /tmp nor $TMPDIR writable. The job's TMPDIR
    // is its own tmp/ inside the folder. Measured on 0.167.0 (FINDINGS §7, §34).
    static func jobSandbox(jobFolderPath: String) -> CodexSandboxPolicy {
        CodexSandboxPolicy(
            type: workspaceWriteType,
            writableRoots: [jobFolderPath],
            networkAccess: false,
            excludeSlashTmp: true,
            excludeTmpdirEnvVar: true
        )
    }

    init(type: String, writableRoots: [String], networkAccess: Bool, excludeSlashTmp: Bool, excludeTmpdirEnvVar: Bool) {
        self.type = type
        self.writableRoots = writableRoots
        self.networkAccess = networkAccess
        self.excludeSlashTmp = excludeSlashTmp
        self.excludeTmpdirEnvVar = excludeTmpdirEnvVar
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case writableRoots
        case networkAccess
        case excludeSlashTmp
        case excludeTmpdirEnvVar
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        writableRoots = try container.decodeIfPresent([String].self, forKey: .writableRoots) ?? []
        networkAccess = try container.decodeIfPresent(Bool.self, forKey: .networkAccess) ?? false
        excludeSlashTmp = try container.decodeIfPresent(Bool.self, forKey: .excludeSlashTmp) ?? false
        excludeTmpdirEnvVar = try container.decodeIfPresent(Bool.self, forKey: .excludeTmpdirEnvVar) ?? false
    }

    // Whether this reported sandbox gives commands nothing `sentSandbox` didn't: the
    // same type, network and exclusions, and no writable root that wasn't sent.
    // Measured on 0.167.0: a job's turn that sent the job folder as its only root is
    // reported with no roots at all (the folder is the thread's `cwd`, writable anyway).
    func isConfined(within sentSandbox: CodexSandboxPolicy) -> Bool {
        type == sentSandbox.type
            && networkAccess == sentSandbox.networkAccess
            && excludeSlashTmp == sentSandbox.excludeSlashTmp
            && excludeTmpdirEnvVar == sentSandbox.excludeTmpdirEnvVar
            && Set(writableRoots).isSubset(of: sentSandbox.writableRoots)
    }
}

// The part of `thread/settings/updated` the job check reads: what the thread's turns
// may do without asking. `approvalPolicy` is a string for the named policies ("never",
// "on-request", "untrusted"); the granular object form doesn't decode, which a job
// treats as a change it can't trust.
struct CodexThreadSettings: Sendable, Equatable, Decodable {
    // The folder commands run in, and the one a workspace-write sandbox makes writable
    // without naming it as a root.
    let cwd: String
    let approvalPolicy: String
    let approvalsReviewer: String?
    let sandboxPolicy: CodexSandboxPolicy
    // A permission profile replaces the sandbox policy (FINDINGS §7); nil when there is
    // none (measured: `null` on every job turn).
    let activePermissionProfile: JobJSONValue?

    private enum CodingKeys: String, CodingKey {
        case cwd
        case approvalPolicy
        case approvalsReviewer
        case sandboxPolicy
        case activePermissionProfile
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cwd = try container.decode(String.self, forKey: .cwd)
        approvalPolicy = try container.decode(String.self, forKey: .approvalPolicy)
        approvalsReviewer = try container.decodeIfPresent(String.self, forKey: .approvalsReviewer)
        sandboxPolicy = try container.decode(CodexSandboxPolicy.self, forKey: .sandboxPolicy)
        // `decodeIfPresent` reads JSON null as nil.
        activePermissionProfile = try container.decodeIfPresent(JobJSONValue.self, forKey: .activePermissionProfile)
    }
}

// What a job thread is sent, and so what every `thread/settings/updated` must keep to.
struct CodexJobThreadSettings: Sendable, Equatable {
    // Codex refuses anything outside the sandbox itself and never asks (Revision 1
    // item 2, FINDINGS §35).
    static let approvalPolicy = "never"
    // Requests, if any, would come to OpenClicky rather than Codex's own reviewer.
    static let approvalsReviewer = "user"
    // `thread/start`'s sandbox mode; each `turn/start` then sends `sandboxPolicy`.
    static let sandboxMode = "workspace-write"

    let jobFolderPath: String
    let sandboxPolicy: CodexSandboxPolicy

    init(jobFolderPath: String) {
        self.jobFolderPath = jobFolderPath
        sandboxPolicy = .jobSandbox(jobFolderPath: jobFolderPath)
    }

    // Whether `reportedSettings` keeps the thread to what was sent: the folder and
    // approvals as below, and a sandbox giving nothing the sent one didn't.
    func isKept(by reportedSettings: CodexThreadSettings) -> Bool {
        folderAndApprovalsProblem(
            cwd: reportedSettings.cwd,
            approvalPolicy: reportedSettings.approvalPolicy,
            approvalsReviewer: reportedSettings.approvalsReviewer,
            activePermissionProfile: reportedSettings.activePermissionProfile
        ) == nil && reportedSettings.sandboxPolicy.isConfined(within: sandboxPolicy)
    }

    // Why a thread's folder or approvals aren't the job's, or nil: the one rule for the
    // `thread/start` answer and every settings report. The cwd matters as much as the
    // roots: Codex reports the job folder as no roots at all, because it is the cwd, so
    // a cwd elsewhere would make that folder writable instead. A permission profile
    // would replace the sandbox.
    func folderAndApprovalsProblem(cwd: String, approvalPolicy: String, approvalsReviewer: String?, activePermissionProfile: JobJSONValue?) -> String? {
        guard isJobFolder(cwd) else {
            return "Codex put the job in another folder"
        }
        guard approvalPolicy == Self.approvalPolicy else {
            return "Codex set the job's approval policy to \(approvalPolicy)"
        }
        guard approvalsReviewer == Self.approvalsReviewer else {
            return "Codex sent the job's approvals to \(approvalsReviewer ?? "nobody")"
        }
        guard activePermissionProfile == nil else {
            return "Codex gave the job a permission profile in place of its sandbox"
        }
        return nil
    }

    // Compared with links resolved (Codex reports /tmp paths as /private/tmp…).
    func isJobFolder(_ path: String) -> Bool {
        Self.pathWithLinksResolved(path) == Self.pathWithLinksResolved(jobFolderPath)
    }

    // `realpath`, or the path as given when it can't be resolved (it doesn't exist),
    // so two paths that can't be resolved match only when they are spelled the same.
    static func pathWithLinksResolved(_ path: String) -> String {
        LinkResolvedPath.of(path) ?? path
    }
}

// `turn/plan/updated`: the whole plan as it now stands.
struct CodexTurnPlanUpdate: Sendable, Equatable, Decodable {
    struct Step: Sendable, Equatable, Decodable {
        let step: String
        let status: CodexPlanStepStatus
    }

    let turnId: String
    // The model's note on why the plan changed, if it gave one.
    let explanation: String?
    let plan: [Step]
}

enum CodexPlanStepStatus: Sendable, Equatable, Decodable {
    case pending
    case inProgress
    case completed
    case unrecognized(String)

    init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "pending":
            self = .pending
        case "inProgress":
            self = .inProgress
        case "completed":
            self = .completed
        default:
            self = .unrecognized(rawValue)
        }
    }
}

// `thread/tokenUsage/updated`. `total` adds up every request of the thread so far and
// `last` is the latest request alone, so a turn's usage is the difference of `total`
// across it (FINDINGS §35).
struct CodexThreadTokenUsageUpdate: Sendable, Equatable, Decodable {
    struct TokenUsage: Sendable, Equatable, Decodable {
        struct Breakdown: Sendable, Equatable, Decodable {
            let totalTokens: Int
            let inputTokens: Int
            let cachedInputTokens: Int
            let outputTokens: Int
            let reasoningOutputTokens: Int
        }

        let total: Breakdown
        let last: Breakdown
    }

    let turnId: String
    let tokenUsage: TokenUsage
}

// `initialize`'s answer, as far as OpenClicky reads it.
struct CodexInitializeResult: Sendable, Equatable, Decodable {
    // The folder Codex reads its configuration, sign-in and global AGENTS.md from (the
    // user's CODEX_HOME, or ~/.codex), as Codex resolved it.
    let codexHome: String?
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
