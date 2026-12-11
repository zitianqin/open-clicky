import os

// What a Codex session of each kind lets Codex do. Anything else is forbidden
// activity, which stops the turn (see `CodexActivityCheck`).
enum CodexActivityPolicy: Sendable, Equatable {
    // The chat may only answer: its turns hold the user's message, the model's
    // reasoning and its answer. Any other item, a hook, or a file change means it acted.
    case chat
    // A background job also runs commands and edits files in its sandbox, keeps a
    // plan, and may have its thread compacted. Its thread must keep to
    // `expectedSettings`, what it was sent: a `thread/settings/updated` reporting a
    // looser sandbox or another approval policy stops it (Revision 1 item 7).
    //
    // Not a boundary: measured on 0.167.0, a job's command can run with no item at all
    // (code mode's `exec`, FINDINGS §38). Codex's sandbox is what keeps a job in its
    // folder; this check is defence in depth, and only sees what Codex reports.
    case job(expectedSettings: CodexJobThreadSettings)

    func allowsItemType(_ itemType: CodexThreadItemType) -> Bool {
        switch itemType {
        case .userMessage, .agentMessage, .reasoning:
            return true
        case .commandExecution, .fileChange, .contextCompaction:
            return self != .chat
        case .other:
            return false
        }
    }

    // What a request Codex makes of OpenClicky is declined with.
    var declinedServerRequestMessage: String {
        switch self {
        case .chat:
            return "OpenClicky doesn't let Codex run commands, use tools or ask for approvals."
        case .job:
            return "OpenClicky approves nothing in a background job: its commands run only in the job's sandbox, and anything that needs more is refused."
        }
    }

    // What the descriptions call the work that was stopped.
    fileprivate var stoppedWorkName: String {
        switch self {
        case .chat:
            return "the request"
        case .job:
            return "the job"
        }
    }
}

// Something Codex did that its session's policy doesn't allow, and where it happened.
struct CodexForbiddenActivity: Sendable, Equatable {
    // Says what Codex did, with nothing about the user in it.
    let description: String
    // The thread and turn it belongs to, as far as Codex said.
    let scope: CodexMessageScope
}

// Checks each message Codex sends against a session's `CodexActivityPolicy`. Pure:
// it only remembers which thread is the session's own, and its owner (the chat's
// `CodexTurnTracker`, a job's session) decides what stopping means for its turns.
//
// - Anything Codex reports for a thread other than the session's is a sub-agent the
//   model started (no flag turns `spawn_agent` off on 0.167.0): forbidden, whatever it is.
// - Items the policy doesn't allow, item events that can't be read (their item type is
//   unknown), and hooks are forbidden for every policy; `turn/diff/updated` is for the
//   chat, which changes no files.
// - Every request Codex makes of us is declined and forbidden (an approval, a tool
//   call: neither session ever asks for one), except Codex asking us to refresh its
//   ChatGPT sign-in (`authTokenRefreshRequestMethod`), which acts on nothing and is
//   only declined.
// - For a job, a `thread/settings/updated` that doesn't keep to what the thread was
//   sent, or can't be read, is forbidden, and so is any MCP server event.
struct CodexActivityCheck: Sendable {
    enum ServerRequestVerdict: Sendable, Equatable {
        case declineOnly
        case declineAndStop(CodexForbiddenActivity)
    }

    // The request Codex makes after a 401 from its backend, asking the client for
    // fresh ChatGPT tokens (named in the 0.167.0 schema). OpenClicky holds no tokens,
    // so it is declined; Codex then fails its request on its own.
    static let authTokenRefreshRequestMethod = "account/chatgptAuthTokens/refresh"

    private static let threadSettingsUpdatedMethod = "thread/settings/updated"
    // Every MCP server notification starts with this, `mcpServer/startupStatus/updated`
    // included. A job's lockdown turns every server off, so one starting means the
    // lockdown didn't hold (admin-managed config can outrank `-c`).
    private static let mcpServerMethodPrefix = "mcpServer/"
    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexActivityCheck")

    let policy: CodexActivityPolicy
    // The session's own thread on the current process, once `thread/start` has answered.
    private(set) var ownCodexThreadID: String?

    init(policy: CodexActivityPolicy) {
        self.policy = policy
    }

    mutating func threadStarted(codexThreadID: String) {
        ownCodexThreadID = codexThreadID
    }

    // The process is being replaced; its thread's events no longer matter.
    mutating func threadDiscarded() {
        ownCodexThreadID = nil
    }

    // Whether a message belongs to a thread other than the session's. Before
    // `thread/start` has answered there is no thread of ours to compare with.
    func isInOtherThread(_ scope: CodexMessageScope) -> Bool {
        guard let ownCodexThreadID, let messageCodexThreadID = scope.codexThreadID else { return false }
        return messageCodexThreadID != ownCodexThreadID
    }

    func verdict(onServerRequestMethod method: String, scope: CodexMessageScope) -> ServerRequestVerdict {
        guard method != Self.authTokenRefreshRequestMethod else { return .declineOnly }
        return .declineAndStop(CodexForbiddenActivity(
            description: "Codex asked to \(method), which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
            scope: scope
        ))
    }

    // nil when the notification is allowed. `turn/completed` is always allowed here: its
    // items are checked with `firstForbiddenItemType(in:)`, since a completed turn
    // can't be stopped any more, only discarded.
    func forbiddenActivity(in notification: CodexServerNotification, scope: CodexMessageScope) -> CodexForbiddenActivity? {
        if isInOtherThread(scope) {
            return CodexForbiddenActivity(
                description: "Codex started a sub-agent, which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
                scope: scope
            )
        }
        switch notification {
        case .itemLifecycle(let codexTurnID, let item, _):
            return forbiddenActivity(ofItemType: item.type, scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: codexTurnID))
        case .itemActivity(let codexTurnID, let itemType):
            return forbiddenActivity(ofItemType: itemType, scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: codexTurnID))
        case .unreadableItemNotification(let method):
            return CodexForbiddenActivity(
                description: "Codex sent an item event OpenClicky couldn't read (\(method)), so \(policy.stoppedWorkName) was stopped to be safe",
                scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: nil)
            )
        case .hookActivity(let method):
            return CodexForbiddenActivity(
                description: "Codex ran a hook (\(method)), which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
                scope: scope
            )
        case .turnDiffUpdated:
            guard policy == .chat else { return nil }
            return CodexForbiddenActivity(
                description: "Codex changed files (turn/diff/updated), which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
                scope: scope
            )
        case .threadSettingsUpdated(let reportedSettings):
            guard case .job(let expectedSettings) = policy, !expectedSettings.isKept(by: reportedSettings) else { return nil }
            return CodexForbiddenActivity(
                description: "Codex changed the job's sandbox or approval settings, which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
                scope: scope
            )
        case .unreadableNotification(let method):
            guard case .job = policy, method == Self.threadSettingsUpdatedMethod else { return nil }
            return CodexForbiddenActivity(
                description: "Codex sent settings OpenClicky couldn't read (\(method)), so \(policy.stoppedWorkName) was stopped to be safe",
                scope: scope
            )
        case .unknown(let method) where method.hasPrefix(Self.mcpServerMethodPrefix) && policy != .chat:
            return CodexForbiddenActivity(
                description: "Codex started an MCP server (\(method)), which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
                scope: scope
            )
        case .unknown(let method):
            // Not read, so allowed. Logged at debug level so events a newer Codex adds can
            // be found without filling the log: several arrive on every turn.
            Self.logger.debug("Codex sent \(method, privacy: .public), which OpenClicky doesn't read")
            return nil
        case .agentMessageDelta, .turnCompleted, .error, .rateLimitsUpdated, .turnPlanUpdated, .threadTokenUsageUpdated:
            return nil
        }
    }

    // The first item of a completed turn the policy doesn't allow, if any.
    func firstForbiddenItemType(in completedTurn: CodexTurn) -> CodexThreadItemType? {
        completedTurn.items.first { !policy.allowsItemType($0.type) }?.type
    }

    private func forbiddenActivity(ofItemType itemType: CodexThreadItemType, scope: CodexMessageScope) -> CodexForbiddenActivity? {
        guard !policy.allowsItemType(itemType) else { return nil }
        return CodexForbiddenActivity(
            description: "Codex tried to use a tool (\(itemType)), which OpenClicky doesn't allow, so \(policy.stoppedWorkName) was stopped",
            scope: scope
        )
    }
}
