// Decides what happens to OpenClicky's turns as Codex reports on them, and enforces
// the rule that a Codex turn may only answer. Pure state, no I/O: `CodexHarness`
// feeds it what Codex said and carries out the actions it returns, which keeps the
// safety check and the turn matching testable without a process.
//
// Turn slots (one running, one pending) come from `AgentTurnScheduler`. On top of it:
// - Matching by turn id. Codex names each turn in its `turn/start` answer, and every
//   delta and `turn/completed` carries that id. Only events for the running turn's id
//   count, so a late `turn/completed` of an interrupted turn can't complete the next.
// - Fail closed. A turn may contain only `userMessage`, `reasoning` and
//   `agentMessage` items. Any other item (a command, a tool call, a file change…), any
//   item event that can't be read, any hook or turn diff event, and any request Codex
//   makes of us (an approval, a tool call) is declined, the turn is interrupted, and
//   its caller gets `AgentTurnError.forbiddenAgentActivity`. With no turn running the
//   thread is still discarded. This check is OpenClicky's guarantee; the lockdown
//   flags only make it unlikely to trigger.
// - The one exception is Codex asking us to refresh its ChatGPT sign-in
//   (`authTokenRefreshRequestMethod`): it acts on nothing, so it is only declined,
//   whether or not a turn is running.
// - Sub-agents. Anything Codex reports for a thread other than OpenClicky's is a
//   sub-agent the model started (no flag turns `spawn_agent` off on 0.167.0): that
//   thread's turn is interrupted and the running turn fails the same way.
// - Discarding the thread. After any forbidden activity the thread's context may hold
//   a tool's output, and a sub-agent may still be running, so no further turn starts
//   on it: `discardThread` asks for a fresh process and thread, re-seeded from the
//   conversation so far (which never includes a stopped turn).
struct CodexTurnTracker: Sendable {
    enum Action: Sendable, Equatable {
        // Send this turn's `turn/start`, then report the answer through
        // `turnStartAccepted` or `turnStartRejected`.
        case startTurn(AgentTurnID)
        // Send `turn/interrupt` for the running turn. `codexTurnID` is nil while Codex
        // hasn't answered `turn/start` yet; the action is repeated with the id once it
        // has. Either way, wait for the turn's `turn/completed`.
        case interruptRunningTurn(AgentTurnID, codexTurnID: String?)
        // A turn that isn't the running one (an earlier turn, or a sub-agent's turn in
        // another thread) did something forbidden; stop it too.
        case interruptOtherCodexTurn(codexThreadID: String, codexTurnID: String)
        // Forbidden activity happened, so the thread must not run another turn: replace
        // the process (and with it the thread and any sub-agents) once no turn is
        // running. Turn starts are already suspended until the replacement is ready.
        case discardThread
        // Answer a request Codex made of us with a refusal.
        case declineServerRequest(CodexRequestID)
        case deliverTextDelta(AgentTurnID, String)
        case completeTurn(AgentTurnID, answerText: String)
        case resolveTurnWithoutResult(AgentTurnID, AgentTurnScheduler.TurnResolution)
        // The running turn's terminal event arrived. Comes before the next turn's
        // `startTurn`, if any.
        case runningTurnEnded
    }

    private struct RunningCodexTurn: Sendable {
        let agentTurnID: AgentTurnID
        // Unknown until Codex answers `turn/start`.
        var codexTurnID: String?
        var isInterruptWaitingForCodexTurnID = false
        var streamedText = ""
    }

    private var turnScheduler = AgentTurnScheduler()
    // OpenClicky's thread on the current process, once `thread/start` has answered.
    private var currentCodexThreadID: String?
    // Set exactly while `turnScheduler` has a running turn.
    private var runningCodexTurn: RunningCodexTurn?
    // From the latest `account/rateLimits/updated`: non-nil while the account is over
    // one of its limits.
    private var latestRateLimitReachedType: String?

    // The request Codex makes after a 401 from its backend, asking the client for
    // fresh ChatGPT tokens (named in the 0.167.0 schema). OpenClicky holds no tokens,
    // so it is declined; Codex then fails its request on its own.
    static let authTokenRefreshRequestMethod = "account/chatgptAuthTokens/refresh"

    var runningAgentTurnID: AgentTurnID? {
        turnScheduler.runningTurn?.turnID
    }

    var isRunningTurnCallerWaiting: Bool {
        turnScheduler.runningTurn?.isCallerWaitingForTerminalEvent == true
    }

    // MARK: - Threads

    mutating func threadStarted(codexThreadID: String) {
        currentCodexThreadID = codexThreadID
    }

    // The process is being replaced; its thread's events no longer matter.
    mutating func threadDiscarded() {
        currentCodexThreadID = nil
    }

    // MARK: - Turn slots

    mutating func submit(_ agentTurnID: AgentTurnID) -> [Action] {
        translate(turnScheduler.submit(agentTurnID))
    }

    mutating func cancel(_ agentTurnID: AgentTurnID) -> [Action] {
        translate(turnScheduler.cancel(agentTurnID))
    }

    mutating func abandonRunningTurn(failingWith turnError: AgentTurnError) -> [Action] {
        translate(turnScheduler.abandonRunningTurn(failingWith: turnError))
    }

    mutating func suspendTurnStarts() {
        turnScheduler.suspendTurnStarts()
    }

    mutating func resumeTurnStarts() -> [Action] {
        translate(turnScheduler.resumeTurnStarts())
    }

    mutating func processStopped(failingRunningTurnWith turnError: AgentTurnError) -> [Action] {
        runningCodexTurn = nil
        return translate(turnScheduler.processStopped(failingRunningTurnWith: turnError))
    }

    mutating func failAllTurns(with turnError: AgentTurnError) -> [Action] {
        runningCodexTurn = nil
        return translate(turnScheduler.failAllTurns(with: turnError))
    }

    // MARK: - What Codex said

    mutating func turnStartAccepted(agentTurnID: AgentTurnID, codexTurnID: String) -> [Action] {
        guard var acceptedTurn = runningCodexTurn, acceptedTurn.agentTurnID == agentTurnID else {
            // The turn was already given up (its process stopped).
            return []
        }
        acceptedTurn.codexTurnID = codexTurnID
        runningCodexTurn = acceptedTurn
        guard acceptedTurn.isInterruptWaitingForCodexTurnID else { return [] }
        return [.interruptRunningTurn(agentTurnID, codexTurnID: codexTurnID)]
    }

    // Codex refused to start the turn, so no `turn/completed` will follow: the
    // refusal is the turn's terminal event.
    mutating func turnStartRejected(agentTurnID: AgentTurnID, message: String) -> [Action] {
        guard runningCodexTurn?.agentTurnID == agentTurnID else { return [] }
        let finishedTurn = finishRunningTurn()
        let callerResolution = finishedTurn.agentTurnIDToAnswer.map { agentTurnIDToAnswer in
            Action.resolveTurnWithoutResult(agentTurnIDToAnswer, .failed(.agentReportedError(message: message)))
        }
        return [callerResolution].compactMap { $0 } + [.runningTurnEnded] + finishedTurn.followUpActions
    }

    mutating func receiveServerRequest(id requestID: CodexRequestID, method: String, scope: CodexMessageScope) -> [Action] {
        guard method != Self.authTokenRefreshRequestMethod else {
            return [.declineServerRequest(requestID)]
        }
        return [.declineServerRequest(requestID)] + stopForbiddenActivity(
            description: "Codex asked to \(method), which OpenClicky doesn't allow, so the request was stopped",
            scope: scope
        )
    }

    mutating func receive(_ notification: CodexServerNotification, scope: CodexMessageScope) -> [Action] {
        if isInOtherThread(scope) {
            return stopForbiddenActivity(
                description: "Codex started a sub-agent, which OpenClicky doesn't allow, so the request was stopped",
                scope: scope
            )
        }
        switch notification {
        case .agentMessageDelta(let codexTurnID, let delta):
            guard var answeringTurn = runningCodexTurn, answeringTurn.codexTurnID == codexTurnID else { return [] }
            answeringTurn.streamedText.append(delta)
            runningCodexTurn = answeringTurn
            guard isRunningTurnCallerWaiting else { return [] }
            return [.deliverTextDelta(answeringTurn.agentTurnID, delta)]
        case .itemLifecycle(let codexTurnID, let itemType):
            return enforceAllowedItemType(itemType, scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: codexTurnID))
        case .itemActivity(let codexTurnID, let itemType):
            return enforceAllowedItemType(itemType, scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: codexTurnID))
        case .forbiddenActivity(let method):
            return stopForbiddenActivity(
                description: "Codex ran a hook or changed files (\(method)), which OpenClicky doesn't allow, so the request was stopped",
                scope: scope
            )
        case .unreadableItemNotification(let method):
            return stopForbiddenActivity(
                description: "Codex sent an item event OpenClicky couldn't read (\(method)), so the request was stopped to be safe",
                scope: CodexMessageScope(codexThreadID: scope.codexThreadID, codexTurnID: nil)
            )
        case .turnCompleted(let completedTurn):
            guard let finishingTurn = runningCodexTurn, finishingTurn.codexTurnID == completedTurn.id else {
                // A turn we already gave up on, or one we never started.
                return []
            }
            let forbiddenItemType = completedTurn.items.first { !$0.type.isAllowedInOpenClickyTurns }?.type
            if forbiddenItemType != nil {
                // Keeps the pending turn off this thread (see `discardThread`).
                turnScheduler.suspendTurnStarts()
            }
            let finishedTurn = finishRunningTurn()
            let callerResolution = finishedTurn.agentTurnIDToAnswer.map { agentTurnIDToAnswer in
                resolution(of: completedTurn, forbiddenItemType: forbiddenItemType, agentTurnID: agentTurnIDToAnswer, streamedText: finishingTurn.streamedText)
            }
            let threadActions: [Action] = forbiddenItemType == nil ? [] : [.discardThread]
            return [callerResolution].compactMap { $0 } + threadActions + [.runningTurnEnded] + finishedTurn.followUpActions
        case .rateLimitsUpdated(let rateLimitSnapshot):
            latestRateLimitReachedType = rateLimitSnapshot.rateLimitReachedType
            return []
        case .error, .unreadableNotification, .unknown:
            return []
        }
    }

    // MARK: - Internals

    // Whether a message belongs to a thread other than OpenClicky's. Before
    // `thread/start` has answered there is no thread of ours to compare with, and no
    // turn can be running.
    private func isInOtherThread(_ scope: CodexMessageScope) -> Bool {
        guard let currentCodexThreadID, let messageCodexThreadID = scope.codexThreadID else { return false }
        return messageCodexThreadID != currentCodexThreadID
    }

    private mutating func enforceAllowedItemType(_ itemType: CodexThreadItemType, scope: CodexMessageScope) -> [Action] {
        guard !itemType.isAllowedInOpenClickyTurns else { return [] }
        return stopForbiddenActivity(
            description: "Codex tried to use a tool (\(itemType)), which OpenClicky doesn't allow, so the request was stopped",
            scope: scope
        )
    }

    // Interrupts the turn the forbidden activity belongs to, fails the running turn's
    // caller when the activity is its own or a sub-agent's, and always discards the
    // thread. Activity in OpenClicky's thread without a turn id is pinned on the
    // running turn; with no turn running there is nothing to interrupt, but a thread
    // that acted on its own isn't trusted with the next turn either.
    private mutating func stopForbiddenActivity(description: String, scope: CodexMessageScope) -> [Action] {
        let isSubAgentActivity = isInOtherThread(scope)
        let belongsToRunningTurn = !isSubAgentActivity
            && runningCodexTurn != nil
            && (scope.codexTurnID == nil || runningCodexTurn?.codexTurnID == scope.codexTurnID)
        var otherTurnToInterrupt: Action?
        if !belongsToRunningTurn,
           let codexTurnID = scope.codexTurnID,
           let codexThreadID = scope.codexThreadID ?? currentCodexThreadID {
            otherTurnToInterrupt = .interruptOtherCodexTurn(codexThreadID: codexThreadID, codexTurnID: codexTurnID)
        }

        // Nothing more starts on this thread (see `discardThread`).
        turnScheduler.suspendTurnStarts()
        var actions = [otherTurnToInterrupt].compactMap { $0 }
        if belongsToRunningTurn || isSubAgentActivity {
            // Returns nothing when no turn is running, or when its caller was already
            // answered and the interrupt already sent (an earlier violation, a cancel
            // or a stall).
            actions += translate(turnScheduler.abandonRunningTurn(failingWith: .forbiddenAgentActivity(description: description)))
        }
        return actions + [.discardThread]
    }

    private func resolution(of completedTurn: CodexTurn, forbiddenItemType: CodexThreadItemType?, agentTurnID: AgentTurnID, streamedText: String) -> Action {
        if let forbiddenItemType {
            return .resolveTurnWithoutResult(agentTurnID, .failed(.forbiddenAgentActivity(
                description: "Codex used a tool (\(forbiddenItemType)), which OpenClicky doesn't allow, so its answer was discarded"
            )))
        }
        switch completedTurn.status {
        case .completed:
            return .completeTurn(agentTurnID, answerText: streamedText)
        case .failed:
            return .resolveTurnWithoutResult(agentTurnID, .failed(turnError(for: completedTurn.error)))
        case .interrupted:
            // OpenClicky didn't ask for this interrupt (its caller would no longer be
            // waiting), so something else stopped the turn.
            return .resolveTurnWithoutResult(agentTurnID, .failed(.agentReportedError(message: "Codex stopped before finishing its answer")))
        case .inProgress:
            return .resolveTurnWithoutResult(agentTurnID, .failed(.agentReportedError(message: "Codex reported the turn as finished and still in progress")))
        case .unrecognized(let rawStatus):
            return .resolveTurnWithoutResult(agentTurnID, .failed(.agentReportedError(message: "Codex ended the turn with status \(rawStatus)")))
        }
    }

    private func turnError(for codexTurnError: CodexTurnError?) -> AgentTurnError {
        let isAccountLimit = codexTurnError?.codexErrorInfo?.isAccountLimit == true || latestRateLimitReachedType != nil
        let message = codexTurnError?.message ?? latestRateLimitReachedType ?? "Codex couldn't finish the turn"
        return isAccountLimit ? .usageLimitReached(message: message) : .agentReportedError(message: message)
    }

    // Frees the running turn's slot. Returns the caller still waiting for that turn
    // (nil when it was already answered) and the actions that start the pending turn,
    // which go after `runningTurnEnded`.
    private mutating func finishRunningTurn() -> (agentTurnIDToAnswer: AgentTurnID?, followUpActions: [Action]) {
        runningCodexTurn = nil
        let terminalEventRouting = turnScheduler.receiveTerminalEvent()
        return (terminalEventRouting.turnIDToComplete, translate(terminalEventRouting.followUpActions))
    }

    private mutating func translate(_ schedulerActions: [AgentTurnScheduler.Action]) -> [Action] {
        schedulerActions.map { schedulerAction in
            switch schedulerAction {
            case .startTurn(let agentTurnID):
                runningCodexTurn = RunningCodexTurn(agentTurnID: agentTurnID)
                return .startTurn(agentTurnID)
            case .interruptRunningTurn(let agentTurnID):
                // The scheduler only interrupts its running turn, which is this one.
                let knownCodexTurnID = runningCodexTurn?.codexTurnID
                if knownCodexTurnID == nil {
                    runningCodexTurn?.isInterruptWaitingForCodexTurnID = true
                }
                return .interruptRunningTurn(agentTurnID, codexTurnID: knownCodexTurnID)
            case .resolveTurnWithoutResult(let agentTurnID, let resolution):
                return .resolveTurnWithoutResult(agentTurnID, resolution)
            }
        }
    }
}
