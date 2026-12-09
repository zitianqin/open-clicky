import Foundation

public enum JobAgentKind: String, Codable, Hashable, Sendable {
    case claudeCode
    case codex
}

// One step of the plan the job's agent keeps (Claude's TaskCreate/TaskUpdate tools,
// Codex's `turn/plan/updated`).
public struct JobPlanStep: Codable, Hashable, Sendable {
    public enum Status: String, Codable, Hashable, Sendable {
        case pending
        case inProgress
        case completed
    }

    public let text: String
    public let status: Status

    public init(text: String, status: Status) {
        self.text = text
        self.status = status
    }
}

// What the job has used so far, summed over its turns. Claude reports a list-price
// cost estimate; Codex reports tokens only, so the cost stays nil for Codex jobs.
public struct JobUsage: Codable, Hashable, Sendable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cachedInputTokens: Int
    public var estimatedCostUSD: Decimal?

    public init(inputTokens: Int, outputTokens: Int, cachedInputTokens: Int, estimatedCostUSD: Decimal?) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.estimatedCostUSD = estimatedCostUSD
    }
}

// The structured final message of a turn (the `--json-schema` / `outputSchema`
// object). `details` is bounded because it is quoted back into every chat turn's
// recall block and kept in job.json.
public struct JobFinalMessage: Codable, Hashable, Sendable {
    static let maximumDetailsCharacterCount = 4_000

    public let spokenSummary: String
    public let details: String
    // Paths the agent reports writing, as it wrote them.
    public let outputFiles: [String]

    public init(spokenSummary: String, details: String, outputFiles: [String]) {
        self.spokenSummary = spokenSummary
        self.details = String(details.prefix(Self.maximumDetailsCharacterCount))
        self.outputFiles = outputFiles
    }
}

// A running CLI process, identified well enough to survive an OpenClicky crash: a
// process id alone can be reused by an unrelated process, so the kernel's start time
// is stored with it. Microseconds since 1970, as the kernel reports it, so the value
// round-trips through JSON exactly.
public struct JobProcessIdentity: Codable, Hashable, Sendable {
    public let processIdentifier: Int32
    public let startTimeMicrosecondsSince1970: Int64

    public init(processIdentifier: Int32, startTimeMicrosecondsSince1970: Int64) {
        self.processIdentifier = processIdentifier
        self.startTimeMicrosecondsSince1970 = startTimeMicrosecondsSince1970
    }
}

// Everything OpenClicky keeps about one job, saved as job.json. The job's agent can
// write its own folder but never this record (it lives in Application Support), so
// state, grants and cost can't be changed by the job itself.
public struct JobRecord: Codable, Hashable, Sendable {
    // Bump when a stored field changes meaning or a required field is added. A record
    // with a different version is reported as unreadable instead of being guessed at.
    static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: JobID
    public let title: String
    // The full instructions the chat agent wrote; the card shows all of it.
    public let brief: String
    public let agentKind: JobAgentKind
    // The model value passed to the CLI.
    public let modelIdentifier: String
    public let workspaceFolderURL: URL
    public private(set) var lifecycleState: JobLifecycleState
    public let createdAt: Date
    public private(set) var updatedAt: Date
    // What `--resume` (Claude session id) or `thread/resume` (Codex thread id) needs.
    // Nil until the CLI has a session.
    public var cliSessionID: String?
    public private(set) var approvalGrants: [JobApprovalGrant]
    // The CLI process working on the job right now, for crash recovery. Managed by
    // `JobStore`'s session claim.
    public internal(set) var runningProcess: JobProcessIdentity?
    public var planSteps: [JobPlanStep]
    public var latestFinalMessage: JobFinalMessage?
    public var usage: JobUsage?

    public init(
        id: JobID,
        title: String,
        brief: String,
        agentKind: JobAgentKind,
        modelIdentifier: String,
        workspaceFolderURL: URL,
        cliSessionID: String?,
        createdAt: Date
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.title = title
        self.brief = brief
        self.agentKind = agentKind
        self.modelIdentifier = modelIdentifier
        self.workspaceFolderURL = workspaceFolderURL
        lifecycleState = .queued
        self.createdAt = createdAt
        updatedAt = createdAt
        self.cliSessionID = cliSessionID
        approvalGrants = []
        runningProcess = nil
        planSteps = []
        latestFinalMessage = nil
        usage = nil
    }

    // The failure reason, when the job ended in failure.
    public var failureReason: JobFailureReason? {
        guard case .finished(.failed(let failureReason)) = lifecycleState else {
            return nil
        }
        return failureReason
    }

    public mutating func applyLifecycleEvent(_ event: JobLifecycleEvent, at eventDate: Date) throws(JobLifecycleTransitionError) {
        lifecycleState = try lifecycleState.applying(event)
        updatedAt = eventDate
    }

    // Used by launch recovery; see `JobLifecycleState.recoveredAfterAppLaunch`.
    mutating func recoverLifecycleStateAfterAppLaunch(at recoveryDate: Date) {
        let recoveredLifecycleState = lifecycleState.recoveredAfterAppLaunch
        guard recoveredLifecycleState != lifecycleState else { return }
        lifecycleState = recoveredLifecycleState
        updatedAt = recoveryDate
    }

    // The stored grant that answers this request without asking, if any.
    public func approvalGrant(covering approvalRequest: JobApprovalRequest) -> JobApprovalGrant? {
        approvalGrants.first { $0.covers(approvalRequest) }
    }

    public mutating func addApprovalGrant(_ approvalGrant: JobApprovalGrant) {
        guard !approvalGrants.contains(approvalGrant) else { return }
        approvalGrants.append(approvalGrant)
    }
}
