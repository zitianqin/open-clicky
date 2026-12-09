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
//   item event that can't be read, and any request Codex makes of us (an approval, a
//   tool call) is declined, the turn is interrupted, and its caller gets
//   `AgentTurnError.forbiddenAgentActivity`. This check is OpenClicky's guarantee; the
//   lockdown flags only make it unlikely to trigger.
struct CodexTurnTracker: Sendable {
    enum Action: Sendable, Equatable {
        // Send this turn's `turn/start`, then report the answer through
        // `turnStartAccepted` or `turnStartRejected`.
        case startTurn(AgentTurnID)
        // Send `turn/interrupt` for the running turn. `codexTurnID` is nil while Codex
        // hasn't answered `turn/start` yet; the action is repeated with the id once it
        // has. Either way, wait for the turn's `turn/completed`.
        case interruptRunningTurn(AgentTurnID, codexTurnID: String?)
        // A turn that isn't the running one did something forbidden; stop it too.
        case interruptUnrecognizedCodexTurn(codexTurnID: String)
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
    // Set exactly while `turnScheduler` has a running turn.
    private var runningCodexTurn: RunningCodexTurn?
    // From the latest `account/rateLimits/updated`: non-nil while the account is over
    // one of its limits.
    private var latestRateLimitReachedType: String?

    var runningAgentTurnID: AgentTurnID? {
        turnScheduler.runningTurn?.turnID
    }

    var isRunningTurnCallerWaiting: Bool {
        turnScheduler.runningTurn?.isCallerWaitingForTerminalEvent == true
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

    mutating func receiveServerRequest(id requestID: CodexRequestID, method: String, codexTurnID: String?) -> [Action] {
        [.declineServerRequest(requestID)] + stopForbiddenActivity(
            description: "Codex asked to \(method), which OpenClicky doesn't allow, so the request was stopped",
            codexTurnID: codexTurnID
        )
    }

    mutating func receive(_ notification: CodexServerNotification) -> [Action] {
        switch notification {
        case .agentMessageDelta(let codexTurnID, let delta):
            guard var answeringTurn = runningCodexTurn, answeringTurn.codexTurnID == codexTurnID else { return [] }
            answeringTurn.streamedText.append(delta)
            runningCodexTurn = answeringTurn
            guard isRunningTurnCallerWaiting else { return [] }
            return [.deliverTextDelta(answeringTurn.agentTurnID, delta)]
        case .itemLifecycle(let codexTurnID, let itemType):
            return enforceAllowedItemType(itemType, codexTurnID: codexTurnID)
        case .itemActivity(let codexTurnID, let itemType):
            return enforceAllowedItemType(itemType, codexTurnID: codexTurnID)
        case .unreadableItemNotification(let method):
            return stopForbiddenActivity(
                description: "Codex sent an item event OpenClicky couldn't read (\(method)), so the request was stopped to be safe",
                codexTurnID: nil
            )
        case .turnCompleted(let completedTurn):
            guard let finishingTurn = runningCodexTurn, finishingTurn.codexTurnID == completedTurn.id else {
                // A turn we already gave up on, or one we never started.
                return []
            }
            let finishedTurn = finishRunningTurn()
            let callerResolution = finishedTurn.agentTurnIDToAnswer.map { agentTurnIDToAnswer in
                resolution(of: completedTurn, agentTurnID: agentTurnIDToAnswer, streamedText: finishingTurn.streamedText)
            }
            return [callerResolution].compactMap { $0 } + [.runningTurnEnded] + finishedTurn.followUpActions
        case .rateLimitsUpdated(let rateLimitSnapshot):
            latestRateLimitReachedType = rateLimitSnapshot.rateLimitReachedType
            return []
        case .error, .unreadableNotification, .unknown:
            return []
        }
    }

    // MARK: - Internals

    private mutating func enforceAllowedItemType(_ itemType: CodexThreadItemType, codexTurnID: String?) -> [Action] {
        guard !itemType.isAllowedInOpenClickyTurns else { return [] }
        return stopForbiddenActivity(
            description: "Codex tried to use a tool (\(itemType)), which OpenClicky doesn't allow, so the request was stopped",
            codexTurnID: codexTurnID
        )
    }

    // Interrupts the turn the forbidden activity belongs to and fails its caller.
    // Activity without a turn id is pinned on the running turn.
    private mutating func stopForbiddenActivity(description: String, codexTurnID: String?) -> [Action] {
        let belongsToRunningTurn = runningCodexTurn != nil && (codexTurnID == nil || runningCodexTurn?.codexTurnID == codexTurnID)
        if belongsToRunningTurn {
            // Returns nothing when the caller was already answered and the interrupt
            // already sent (an earlier violation, a cancel or a stall).
            return translate(turnScheduler.abandonRunningTurn(failingWith: .forbiddenAgentActivity(description: description)))
        }
        if let codexTurnID {
            return [.interruptUnrecognizedCodexTurn(codexTurnID: codexTurnID)]
        }
        // No turn is running, so there is nothing to stop; the request (if any) is declined.
        return []
    }

    private func resolution(of completedTurn: CodexTurn, agentTurnID: AgentTurnID, streamedText: String) -> Action {
        if let forbiddenItem = completedTurn.items.first(where: { !$0.type.isAllowedInOpenClickyTurns }) {
            return .resolveTurnWithoutResult(agentTurnID, .failed(.forbiddenAgentActivity(
                description: "Codex used a tool (\(forbiddenItem.type)), which OpenClicky doesn't allow, so its answer was discarded"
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
