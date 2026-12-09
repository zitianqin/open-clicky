import Testing
@testable import OpenClickyCore

struct AgentTurnSchedulerTests {
    private let firstTurnID = AgentTurnID(rawValue: 1)
    private let secondTurnID = AgentTurnID(rawValue: 2)
    private let thirdTurnID = AgentTurnID(rawValue: 3)

    private func readyScheduler() -> AgentTurnScheduler {
        var turnScheduler = AgentTurnScheduler()
        #expect(turnScheduler.resumeTurnStarts().isEmpty)
        return turnScheduler
    }

    // Regression: the user cancels turn 1 and asks again before Claude Code has wound
    // turn 1 down. Turn 1's result (here the real one recorded after a mid-stream
    // interrupt) arrives late and must not be taken as turn 2's answer.
    @Test func lateResultOfAnInterruptedTurnDoesNotCompleteTheNextTurn() throws {
        let interruptedTurnEvents = try FixtureTranscript.load("claude-interrupt-mid-stream.transcript").compactMap { entry -> ClaudeStreamEvent? in
            guard case .received(let line) = entry else { return nil }
            return try ClaudeStreamEvent.decode(line: line)
        }
        #expect(interruptedTurnEvents.filter { if case .result = $0 { true } else { false } }.count == 1)

        var turnScheduler = readyScheduler()
        #expect(turnScheduler.submit(firstTurnID) == [.startTurn(firstTurnID)])
        #expect(turnScheduler.cancel(firstTurnID) == [
            .interruptRunningTurn(firstTurnID),
            .resolveTurnWithoutResult(firstTurnID, .cancelled),
        ])
        // Turn 2 waits: turn 1 still owns the process until its result arrives.
        #expect(turnScheduler.submit(secondTurnID).isEmpty)

        var completedTurnIDs: [AgentTurnID] = []
        var startedTurnIDs: [AgentTurnID] = []
        for event in interruptedTurnEvents {
            guard case .result = event else { continue }
            let terminalEventRouting = turnScheduler.receiveTerminalEvent()
            completedTurnIDs += [terminalEventRouting.turnIDToComplete].compactMap { $0 }
            startedTurnIDs += terminalEventRouting.followUpActions.compactMap { action in
                guard case .startTurn(let startedTurnID) = action else { return nil }
                return startedTurnID
            }
        }
        #expect(completedTurnIDs.isEmpty)
        #expect(startedTurnIDs == [secondTurnID])

        // Only turn 2's own result completes it.
        #expect(turnScheduler.receiveTerminalEvent() == .init(turnIDToComplete: secondTurnID, followUpActions: []))
    }

    @Test func newerSubmissionReplacesThePendingTurn() {
        var turnScheduler = readyScheduler()
        #expect(turnScheduler.submit(firstTurnID) == [.startTurn(firstTurnID)])
        #expect(turnScheduler.submit(secondTurnID).isEmpty)
        #expect(turnScheduler.submit(thirdTurnID) == [.resolveTurnWithoutResult(secondTurnID, .failed(.replacedByNewerTurn))])
        #expect(turnScheduler.pendingTurnID == thirdTurnID)

        #expect(turnScheduler.receiveTerminalEvent() == .init(turnIDToComplete: firstTurnID, followUpActions: [.startTurn(thirdTurnID)]))
    }

    @Test func cancellingThePendingTurnNeedsNoInterrupt() {
        var turnScheduler = readyScheduler()
        _ = turnScheduler.submit(firstTurnID)
        _ = turnScheduler.submit(secondTurnID)
        #expect(turnScheduler.cancel(secondTurnID) == [.resolveTurnWithoutResult(secondTurnID, .cancelled)])
        #expect(turnScheduler.receiveTerminalEvent() == .init(turnIDToComplete: firstTurnID, followUpActions: []))
    }

    @Test func turnsWaitWhileTheProcessIsBeingReplaced() {
        var turnScheduler = readyScheduler()
        _ = turnScheduler.submit(firstTurnID)
        turnScheduler.suspendTurnStarts()
        _ = turnScheduler.submit(secondTurnID)
        // The result frees the slot, but the old process must not get turn 2.
        #expect(turnScheduler.receiveTerminalEvent() == .init(turnIDToComplete: firstTurnID, followUpActions: []))
        #expect(turnScheduler.resumeTurnStarts() == [.startTurn(secondTurnID)])
    }

    @Test func processExitFailsTheRunningTurnAndKeepsThePendingOne() {
        var turnScheduler = readyScheduler()
        _ = turnScheduler.submit(firstTurnID)
        _ = turnScheduler.submit(secondTurnID)
        #expect(turnScheduler.processStopped(failingRunningTurnWith: .stalled) == [.resolveTurnWithoutResult(firstTurnID, .failed(.stalled))])
        #expect(turnScheduler.resumeTurnStarts() == [.startTurn(secondTurnID)])
    }
}
