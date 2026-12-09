import Foundation
import Testing
@testable import OpenClickyCore

struct CodexTurnTrackerTests {
    private let firstTurnID = AgentTurnID(rawValue: 1)
    private let secondTurnID = AgentTurnID(rawValue: 2)
    private let codexTurnID = "codex-turn-1"

    private func notification(_ line: String) throws -> CodexServerNotification {
        guard case .notification(let notification) = try CodexIncomingMessage.decode(line: line) else {
            throw CocoaError(.coderInvalidValue)
        }
        return notification
    }

    private func isForbiddenActivityFailure(_ action: CodexTurnTracker.Action, of agentTurnID: AgentTurnID) -> Bool {
        guard case .resolveTurnWithoutResult(agentTurnID, .failed(.forbiddenAgentActivity)) = action else { return false }
        return true
    }

    // A tracker whose first turn is running and known to Codex as `codexTurnID`.
    private func trackerWithAcceptedTurn() -> CodexTurnTracker {
        var turnTracker = CodexTurnTracker()
        _ = turnTracker.resumeTurnStarts()
        #expect(turnTracker.submit(firstTurnID) == [.startTurn(firstTurnID)])
        #expect(turnTracker.turnStartAccepted(agentTurnID: firstTurnID, codexTurnID: codexTurnID).isEmpty)
        return turnTracker
    }

    // MARK: - Recorded turns

    @Test func recordedImageTurnCompletesWithTheStreamedAnswer() throws {
        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        for entry in try FixtureTranscript.load("codex-image-turn.transcript") {
            try replay.feed(entry)
        }
        let answer = try #require(replay.completedAnswers[firstTurnID])
        #expect(answer.lowercased().contains("red") && answer.lowercased().contains("blue"))
        let streamedText = replay.actions.compactMap { action -> String? in
            guard case .deliverTextDelta(_, let delta) = action else { return nil }
            return delta
        }.joined()
        #expect(streamedText == answer)
    }

    // Regression: the user cancels turn 1 mid-stream and asks again. Turn 2 waits for
    // turn 1's `turn/completed` (status interrupted), which completes nobody; a stale
    // copy of it arriving while turn 2 runs is ignored, and only turn 2's own
    // completion answers turn 2.
    @Test func interruptedTurnsCompletionNeverCompletesTheNextTurn() throws {
        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        var interruptedTurnCompletionLine: String?
        for entry in try FixtureTranscript.load("codex-interrupt-mid-stream.transcript") {
            if case .sent(let line) = entry, line.contains("\"method\":\"turn/interrupt\"") {
                // The recording interrupted after the first delta; this is the user cancelling.
                replay.cancel(firstTurnID)
                replay.submit(secondTurnID)
            }
            if case .received(let line) = entry, line.contains("\"method\":\"turn/completed\""), interruptedTurnCompletionLine == nil {
                interruptedTurnCompletionLine = line
                #expect(try replay.feed(entry) == [.runningTurnEnded, .startTurn(secondTurnID)])
                continue
            }
            let entryActions = try replay.feed(entry)
            if case .received(let line) = entry, line.contains("\"id\":5,\"result\"") {
                // Turn 2 is now running on Codex: replay turn 1's completion.
                #expect(entryActions.isEmpty)
                #expect(try replay.feed(.received(try #require(interruptedTurnCompletionLine))).isEmpty)
            }
        }
        #expect(replay.actions.contains(.interruptRunningTurn(firstTurnID, codexTurnID: try recordedInterruptedCodexTurnID())))
        #expect(replay.actions.contains(.resolveTurnWithoutResult(firstTurnID, .cancelled)))
        #expect(replay.completedAnswers == [secondTurnID: "done"])
    }

    // Measured: interrupting a turn that has already completed is answered with an
    // error and no second `turn/completed`; the next turn is unaffected.
    @Test func lateInterruptProducesNoExtraCompletion() throws {
        let fixtureFileName = "codex-interrupt-after-completion.transcript"
        let interruptAnswers = try CodexFixtures.receivedMessages(in: fixtureFileName).compactMap { message -> CodexResponseError? in
            guard case .response(let response) = message, response.id == .number(4), case .failure(let error) = response.outcome else { return nil }
            return error
        }
        #expect(interruptAnswers.map(\.message) == ["no active turn to interrupt"])

        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        for entry in try FixtureTranscript.load(fixtureFileName) {
            if case .sent(let line) = entry, line.contains("\"method\":\"turn/interrupt\"") {
                replay.submit(secondTurnID)
            }
            try replay.feed(entry)
        }
        #expect(replay.completedAnswers == [firstTurnID: "ok", secondTurnID: "second"])
        #expect(replay.actions.filter { $0 == .runningTurnEnded }.count == 2)
    }

    // With the lockdown flags the model has no shell: it says so and the turn completes.
    @Test func shellRequestWithLockdownIsRefusedInWords() throws {
        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        for entry in try FixtureTranscript.load("codex-shell-request-with-lockdown.transcript") {
            try replay.feed(entry)
        }
        #expect(replay.completedAnswers[firstTurnID]?.isEmpty == false)
        #expect(!replay.actions.contains { isForbiddenActivityFailure($0, of: firstTurnID) })
    }

    // The real thing: without the lockdown flags Codex ran a command. Its
    // `commandExecution` item fails the turn and interrupts it at once.
    @Test func recordedCommandExecutionFailsAndInterruptsTheTurn() throws {
        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        var actionsAtForbiddenItem: [CodexTurnTracker.Action]?
        for entry in try FixtureTranscript.load("codex-shell-request-without-lockdown.transcript") {
            let entryActions = try replay.feed(entry)
            if actionsAtForbiddenItem == nil, case .received(let line) = entry, line.contains("\"type\":\"commandExecution\"") {
                actionsAtForbiddenItem = entryActions
            }
        }
        let forbiddenItemActions = try #require(actionsAtForbiddenItem)
        #expect(forbiddenItemActions.count == 2)
        guard case .interruptRunningTurn(firstTurnID, let interruptedCodexTurnID?) = forbiddenItemActions.first else {
            Issue.record("The forbidden item should interrupt the running turn first")
            return
        }
        #expect(!interruptedCodexTurnID.isEmpty)
        #expect(isForbiddenActivityFailure(forbiddenItemActions[1], of: firstTurnID))
        #expect(replay.completedAnswers.isEmpty)
        // The interrupted turn's completion then frees the slot without answering anyone.
        #expect(replay.actions.last == .runningTurnEnded)
    }

    // The recorded approval request: the item fails the turn first, then the request
    // itself is declined (the caller isn't answered twice).
    @Test func recordedApprovalRequestIsDeclined() throws {
        var replay = CodexFixtureReplay()
        replay.submit(firstTurnID)
        for entry in try FixtureTranscript.load("codex-approval-request-declined.transcript") {
            try replay.feed(entry)
        }
        #expect(replay.actions.contains(.declineServerRequest(.number(0))))
        #expect(replay.actions.filter { isForbiddenActivityFailure($0, of: firstTurnID) }.count == 1)
        #expect(replay.completedAnswers.isEmpty)
    }

    // MARK: - Fail closed (synthetic)

    @Test func serverRequestFailsAndInterruptsTheRunningTurn() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receiveServerRequest(id: .text("request-7"), method: "item/tool/call", codexTurnID: codexTurnID)
        #expect(actions.count == 3)
        #expect(actions.first == .declineServerRequest(.text("request-7")))
        #expect(actions.dropFirst().first == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[2], of: firstTurnID))
    }

    @Test func serverRequestWithNoTurnRunningIsOnlyDeclined() {
        var turnTracker = CodexTurnTracker()
        #expect(turnTracker.receiveServerRequest(id: .number(3), method: "account/chatgptAuthTokens/refresh", codexTurnID: nil) == [.declineServerRequest(.number(3))])
    }

    @Test(arguments: [
        #"{"method":"item/started","params":{"item":{"type":"mcpToolCall","id":"i1"},"threadId":"t","turnId":"codex-turn-1","startedAtMs":0}}"#,
        #"{"method":"item/completed","params":{"item":{"type":"webSearch","id":"i1"},"threadId":"t","turnId":"codex-turn-1"}}"#,
        #"{"method":"item/mcpToolCall/progress","params":{"threadId":"t","turnId":"codex-turn-1","itemId":"i1","message":"working"}}"#,
        // An item event that can't be read could be anything.
        #"{"method":"item/started","params":{"threadId":"t","turnId":"codex-turn-1"}}"#,
    ])
    func forbiddenOrUnreadableItemEventsFailAndInterruptTheTurn(line: String) throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receive(try notification(line))
        #expect(actions.first == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(actions.count == 2 && isForbiddenActivityFailure(actions[1], of: firstTurnID))
        // A second violation in the same turn sends nothing more.
        #expect(turnTracker.receive(try notification(line)).isEmpty)
    }

    @Test func allowedItemEventsPass() throws {
        var turnTracker = trackerWithAcceptedTurn()
        #expect(turnTracker.receive(try notification(#"{"method":"item/started","params":{"item":{"type":"reasoning","id":"r","summary":[],"content":[]},"threadId":"t","turnId":"codex-turn-1","startedAtMs":0}}"#)).isEmpty)
        #expect(turnTracker.receive(try notification(#"{"method":"item/reasoning/textDelta","params":{"threadId":"t","turnId":"codex-turn-1","itemId":"r","delta":"…"}}"#)).isEmpty)
    }

    @Test func forbiddenItemInACompletedTurnDiscardsTheAnswer() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receive(try notification(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[{"type":"commandExecution","id":"c"},{"type":"agentMessage","id":"m","text":"done"}],"status":"completed","error":null}}}"#))
        #expect(actions.count == 2 && isForbiddenActivityFailure(actions[0], of: firstTurnID))
        #expect(actions[1] == .runningTurnEnded)
    }

    // Cancelled before Codex named the turn: the interrupt goes out as soon as it does.
    @Test func interruptWaitsForTheCodexTurnID() {
        var turnTracker = CodexTurnTracker()
        _ = turnTracker.resumeTurnStarts()
        _ = turnTracker.submit(firstTurnID)
        #expect(turnTracker.cancel(firstTurnID) == [
            .interruptRunningTurn(firstTurnID, codexTurnID: nil),
            .resolveTurnWithoutResult(firstTurnID, .cancelled),
        ])
        #expect(turnTracker.turnStartAccepted(agentTurnID: firstTurnID, codexTurnID: codexTurnID) == [.interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID)])
    }

    @Test func rejectedTurnStartEndsTheTurnAndStartsTheNext() {
        var turnTracker = CodexTurnTracker()
        _ = turnTracker.resumeTurnStarts()
        _ = turnTracker.submit(firstTurnID)
        _ = turnTracker.submit(secondTurnID)
        #expect(turnTracker.turnStartRejected(agentTurnID: firstTurnID, message: "thread not found") == [
            .resolveTurnWithoutResult(firstTurnID, .failed(.agentReportedError(message: "thread not found"))),
            .runningTurnEnded,
            .startTurn(secondTurnID),
        ])
    }

    // MARK: - Usage limits

    @Test func usageLimitFailureIsItsOwnError() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receive(try notification(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"You've hit your usage limit.","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}}}}"#))
        #expect(actions == [
            .resolveTurnWithoutResult(firstTurnID, .failed(.usageLimitReached(message: "You've hit your usage limit."))),
            .runningTurnEnded,
        ])
    }

    @Test func failureWhileTheAccountIsOverItsLimitIsAUsageLimit() throws {
        var turnTracker = trackerWithAcceptedTurn()
        _ = turnTracker.receive(try notification(#"{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","primary":null,"secondary":null,"rateLimitReachedType":"rate_limit_reached"}}}"#))
        let actions = turnTracker.receive(try notification(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"stream disconnected","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":429}}}}}}"#))
        #expect(actions.first == .resolveTurnWithoutResult(firstTurnID, .failed(.usageLimitReached(message: "stream disconnected"))))
    }

    @Test func otherFailuresStayAgentErrors() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receive(try notification(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"model not found","codexErrorInfo":"modelNotFound"}}}}"#))
        #expect(actions.first == .resolveTurnWithoutResult(firstTurnID, .failed(.agentReportedError(message: "model not found"))))
    }

    private func recordedInterruptedCodexTurnID() throws -> String {
        let recordedInterrupt = try #require(try CodexFixtures.sentLines(in: "codex-interrupt-mid-stream.transcript", method: .turnInterrupt).first)
        return try #require((try CodexFixtures.jsonObject(recordedInterrupt)["params"] as? NSDictionary)?["turnId"] as? String)
    }
}
