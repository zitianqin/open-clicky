// Decides which turn owns the agent process. Pure state, no I/O: a harness feeds it
// what happened and carries out the actions it returns. Shared by every harness
// because the rules are protocol-independent.
//
// The rules:
// - At most one turn is running and at most one is pending. A newer submission
//   replaces the pending one (the user asked again before the agent got to it).
// - The next turn starts only after the running turn's terminal event (Claude's
//   `result`, Codex's `turn/completed`). Each turn the agent accepts ends with exactly
//   one terminal event, including an interrupted turn (measured for Claude Code
//   2.1.340, see the interrupt fixtures), so terminal events can be matched to turns
//   simply by order.
// - Cancelling the running turn answers its caller at once, but the slot stays taken
//   until the interrupted turn's terminal event arrives. That terminal event then
//   belongs to nobody; it must not complete the turn that comes next.
struct AgentTurnScheduler: Sendable {
    struct RunningTurn: Sendable, Equatable {
        let turnID: AgentTurnID
        // False once the caller has been answered (cancelled, stalled) while the agent
        // is still winding the turn down.
        var isCallerWaitingForTerminalEvent: Bool
    }

    enum Action: Sendable, Equatable {
        // Send this turn's input to the agent.
        case startTurn(AgentTurnID)
        // Ask the agent to stop the running turn early.
        case interruptRunningTurn(AgentTurnID)
        // Answer this turn's caller now, without an agent result.
        case resolveTurnWithoutResult(AgentTurnID, TurnResolution)
    }

    enum TurnResolution: Sendable, Equatable {
        case cancelled
        case failed(AgentTurnError)
    }

    struct TerminalEventRouting: Sendable, Equatable {
        // The caller this terminal event answers, or nil when nobody is waiting for it.
        let turnIDToComplete: AgentTurnID?
        let followUpActions: [Action]
    }

    private(set) var runningTurn: RunningTurn?
    private(set) var pendingTurnID: AgentTurnID?
    // Turns only start while the agent process is ready. A fresh scheduler waits for
    // the first `resumeTurnStarts()`.
    private(set) var areTurnStartsSuspended = true

    mutating func submit(_ turnID: AgentTurnID) -> [Action] {
        var actions: [Action] = []
        if let replacedPendingTurnID = pendingTurnID {
            actions.append(.resolveTurnWithoutResult(replacedPendingTurnID, .failed(.replacedByNewerTurn)))
        }
        pendingTurnID = turnID
        return actions + startPendingTurnIfPossible()
    }

    mutating func cancel(_ turnID: AgentTurnID) -> [Action] {
        if pendingTurnID == turnID {
            pendingTurnID = nil
            return [.resolveTurnWithoutResult(turnID, .cancelled)]
        }
        guard runningTurn?.turnID == turnID else {
            // Already answered; nothing left to cancel.
            return []
        }
        return abandonRunningTurn(resolution: .cancelled)
    }

    // Gives up on the running turn because it stopped making progress.
    mutating func abandonRunningTurn(failingWith turnError: AgentTurnError) -> [Action] {
        abandonRunningTurn(resolution: .failed(turnError))
    }

    mutating func receiveTerminalEvent() -> TerminalEventRouting {
        guard let finishedRunningTurn = runningTurn else {
            return TerminalEventRouting(turnIDToComplete: nil, followUpActions: [])
        }
        runningTurn = nil
        let turnIDToComplete = finishedRunningTurn.isCallerWaitingForTerminalEvent ? finishedRunningTurn.turnID : nil
        return TerminalEventRouting(turnIDToComplete: turnIDToComplete, followUpActions: startPendingTurnIfPossible())
    }

    // Holds back new turns while the agent process is being replaced.
    mutating func suspendTurnStarts() {
        areTurnStartsSuspended = true
    }

    mutating func resumeTurnStarts() -> [Action] {
        areTurnStartsSuspended = false
        return startPendingTurnIfPossible()
    }

    // The agent process went away: the running turn can never finish. The pending turn
    // is kept for the replacement process.
    mutating func processStopped(failingRunningTurnWith turnError: AgentTurnError) -> [Action] {
        areTurnStartsSuspended = true
        guard let stoppedRunningTurn = runningTurn else { return [] }
        runningTurn = nil
        guard stoppedRunningTurn.isCallerWaitingForTerminalEvent else { return [] }
        return [.resolveTurnWithoutResult(stoppedRunningTurn.turnID, .failed(turnError))]
    }

    // No process will be available (launch failed, or shutting down): answer everyone.
    mutating func failAllTurns(with turnError: AgentTurnError) -> [Action] {
        var actions = processStopped(failingRunningTurnWith: turnError)
        if let failedPendingTurnID = pendingTurnID {
            pendingTurnID = nil
            actions.append(.resolveTurnWithoutResult(failedPendingTurnID, .failed(turnError)))
        }
        return actions
    }

    private mutating func abandonRunningTurn(resolution: TurnResolution) -> [Action] {
        guard var abandonedRunningTurn = runningTurn, abandonedRunningTurn.isCallerWaitingForTerminalEvent else {
            return []
        }
        abandonedRunningTurn.isCallerWaitingForTerminalEvent = false
        runningTurn = abandonedRunningTurn
        return [
            .interruptRunningTurn(abandonedRunningTurn.turnID),
            .resolveTurnWithoutResult(abandonedRunningTurn.turnID, resolution),
        ]
    }

    private mutating func startPendingTurnIfPossible() -> [Action] {
        guard !areTurnStartsSuspended, runningTurn == nil, let turnIDToStart = pendingTurnID else {
            return []
        }
        pendingTurnID = nil
        runningTurn = RunningTurn(turnID: turnIDToStart, isCallerWaitingForTerminalEvent: true)
        return [.startTurn(turnIDToStart)]
    }
}
