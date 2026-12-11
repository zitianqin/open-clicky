import Foundation
import Testing
@testable import OpenClickyCore

struct CodexTurnTrackerTests {
    private let firstTurnID = AgentTurnID(rawValue: 1)
    private let secondTurnID = AgentTurnID(rawValue: 2)
    private let codexTurnID = "codex-turn-1"
    // The thread `trackerWithAcceptedTurn` runs its turn in ("t" in the lines below).
    private let codexThreadID = "t"

    // Feeds one notification line to the tracker the way `CodexHarness` does.
    private func receive(_ line: String, into turnTracker: inout CodexTurnTracker) throws -> [CodexTurnTracker.Action] {
        guard case .notification(let notification, let scope) = try CodexIncomingMessage.decode(line: line) else {
            throw CocoaError(.coderInvalidValue)
        }
        return turnTracker.receive(notification, scope: scope)
    }

    private func isForbiddenActivityFailure(_ action: CodexTurnTracker.Action, of agentTurnID: AgentTurnID) -> Bool {
        guard case .resolveTurnWithoutResult(agentTurnID, .failed(.forbiddenAgentActivity)) = action else { return false }
        return true
    }

    // A tracker whose first turn is running and known to Codex as `codexTurnID`.
    private func trackerWithAcceptedTurn() -> CodexTurnTracker {
        var turnTracker = CodexTurnTracker()
        turnTracker.threadStarted(codexThreadID: codexThreadID)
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
        #expect(forbiddenItemActions.count == 3)
        guard case .interruptRunningTurn(firstTurnID, let interruptedCodexTurnID?) = forbiddenItemActions.first else {
            Issue.record("The forbidden item should interrupt the running turn first")
            return
        }
        #expect(!interruptedCodexTurnID.isEmpty)
        #expect(isForbiddenActivityFailure(forbiddenItemActions[1], of: firstTurnID))
        // The thread may now hold the command's output, so it is replaced.
        #expect(forbiddenItemActions[2] == .discardThread)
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
        let actions = turnTracker.receiveServerRequest(
            id: .text("request-7"),
            method: "item/tool/call",
            scope: CodexMessageScope(codexThreadID: codexThreadID, codexTurnID: codexTurnID)
        )
        #expect(actions.count == 4)
        #expect(actions.first == .declineServerRequest(.text("request-7")))
        #expect(actions.dropFirst().first == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[2], of: firstTurnID))
        #expect(actions[3] == .discardThread)
    }

    // Refreshing Codex's sign-in acts on nothing, so it is only declined: it neither
    // fails a running turn nor discards an idle thread.
    @Test func authTokenRefreshIsOnlyDeclinedWithOrWithoutATurn() {
        var idleTurnTracker = CodexTurnTracker()
        idleTurnTracker.threadStarted(codexThreadID: codexThreadID)
        #expect(idleTurnTracker.receiveServerRequest(
            id: .number(3),
            method: CodexActivityCheck.authTokenRefreshRequestMethod,
            scope: CodexMessageScope(codexThreadID: nil, codexTurnID: nil)
        ) == [.declineServerRequest(.number(3))])

        var busyTurnTracker = trackerWithAcceptedTurn()
        #expect(busyTurnTracker.receiveServerRequest(
            id: .number(4),
            method: CodexActivityCheck.authTokenRefreshRequestMethod,
            scope: CodexMessageScope(codexThreadID: codexThreadID, codexTurnID: codexTurnID)
        ) == [.declineServerRequest(.number(4))])
        #expect(busyTurnTracker.runningAgentTurnID == firstTurnID && busyTurnTracker.isRunningTurnCallerWaiting)
    }

    // Any other request with no turn running is still Codex acting on its own.
    @Test func otherServerRequestWithNoTurnRunningDiscardsTheThread() {
        var turnTracker = CodexTurnTracker()
        turnTracker.threadStarted(codexThreadID: codexThreadID)
        #expect(turnTracker.receiveServerRequest(
            id: .number(3),
            method: "item/tool/requestUserInput",
            scope: CodexMessageScope(codexThreadID: nil, codexTurnID: nil)
        ) == [.declineServerRequest(.number(3)), .discardThread])
    }

    // Regression: item events with no turn id used to be ignored while no turn ran,
    // leaving an idle thread that had acted in place for the next turn.
    @Test(arguments: [
        #"{"method":"item/mcpToolCall/progress","params":{"threadId":"t","itemId":"i1","message":"working"}}"#,
        // Unreadable, so it could be anything.
        #"{"method":"item/started","params":{"threadId":"t"}}"#,
    ])
    func itemEventWithNoTurnWhileIdleDiscardsTheThread(line: String) throws {
        var turnTracker = CodexTurnTracker()
        turnTracker.threadStarted(codexThreadID: codexThreadID)
        _ = turnTracker.resumeTurnStarts()
        #expect(try receive(line, into: &turnTracker) == [.discardThread])
        // The next turn waits for the fresh thread.
        #expect(turnTracker.submit(firstTurnID).isEmpty)
    }

    // Hooks run the user's own programs, and a turn diff means files changed: both are
    // acting, not answering, whatever their exact name.
    @Test(arguments: [
        #"{"method":"hook/started","params":{"threadId":"t","turnId":"codex-turn-1","run":{}}}"#,
        #"{"method":"hook/completed","params":{"threadId":"t","turnId":"codex-turn-1","run":{}}}"#,
        #"{"method":"hook/progress","params":{"threadId":"t","turnId":"codex-turn-1"}}"#,
        #"{"method":"turn/diff/updated","params":{"threadId":"t","turnId":"codex-turn-1","diff":"+x"}}"#,
    ])
    func hookAndDiffEventsFailAndInterruptTheTurn(line: String) throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = try receive(line, into: &turnTracker)
        #expect(actions.count == 3)
        #expect(actions.first == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[1], of: firstTurnID))
        #expect(actions.last == .discardThread)
    }

    // The legacy approval requests name their thread `conversationId`; a child
    // thread's request is a sub-agent's and fails the running turn.
    @Test(arguments: [
        #"{"id":9,"method":"execCommandApproval","params":{"conversationId":"child-thread","callId":"c","command":["ls"],"cwd":"/","parsedCmd":[]}}"#,
        #"{"id":9,"method":"applyPatchApproval","params":{"conversationId":"child-thread","callId":"c","fileChanges":{}}}"#,
    ])
    func legacyApprovalFromAChildThreadIsScopedToIt(line: String) throws {
        guard case .serverRequest(let requestID, let method, let scope) = try CodexIncomingMessage.decode(line: line) else {
            Issue.record("A legacy approval should decode as a server request")
            return
        }
        #expect(scope == CodexMessageScope(codexThreadID: "child-thread", codexTurnID: nil))
        var turnTracker = trackerWithAcceptedTurn()
        let actions = turnTracker.receiveServerRequest(id: requestID, method: method, scope: scope)
        #expect(actions.count == 4)
        #expect(actions.first == .declineServerRequest(.number(9)))
        #expect(actions[1] == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[2], of: firstTurnID))
        #expect(actions.last == .discardThread)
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
        let actions = try receive(line, into: &turnTracker)
        #expect(actions.first == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(actions.count == 3 && isForbiddenActivityFailure(actions[1], of: firstTurnID))
        #expect(actions[2] == .discardThread)
        // A second violation in the same turn interrupts and answers nobody again.
        #expect(try receive(line, into: &turnTracker) == [.discardThread])
    }

    // Regression: no flag turns `spawn_agent` off (measured on 0.167.0, a turn asked to
    // spawn a sub-agent did). Anything from the child thread interrupts the child's turn
    // in its own thread, fails the running turn and discards the thread.
    @Test func subAgentActivityInterruptsTheChildThreadAndFailsTheTurn() throws {
        var turnTracker = trackerWithAcceptedTurn()
        _ = turnTracker.submit(secondTurnID)
        let actions = try receive(
            #"{"method":"turn/started","params":{"threadId":"child-thread","turn":{"id":"child-turn","items":[],"status":"inProgress","error":null}}}"#,
            into: &turnTracker
        )
        #expect(actions.count == 4)
        #expect(actions[0] == .interruptOtherCodexTurn(codexThreadID: "child-thread", codexTurnID: "child-turn"))
        #expect(actions[1] == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[2], of: firstTurnID))
        #expect(actions[3] == .discardThread)

        // A child item event, even an allowed type, still counts.
        #expect(try receive(
            #"{"method":"item/started","params":{"item":{"type":"agentMessage","id":"m"},"threadId":"child-thread","turnId":"child-turn"}}"#,
            into: &turnTracker
        ) == [.interruptOtherCodexTurn(codexThreadID: "child-thread", codexTurnID: "child-turn"), .discardThread])

        // The running turn's own completion frees its slot, but the waiting turn stays
        // back for the fresh thread.
        #expect(try receive(
            #"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"interrupted","error":null}}}"#,
            into: &turnTracker
        ) == [.runningTurnEnded])
        turnTracker.threadDiscarded()
        turnTracker.threadStarted(codexThreadID: "fresh-thread")
        #expect(turnTracker.resumeTurnStarts() == [.startTurn(secondTurnID)])
    }

    // A child thread's own start, before it names a turn, can't be interrupted by turn;
    // the running turn still fails and the thread (with the child) is discarded.
    @Test func subAgentThreadWithoutATurnStillFailsTheTurn() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = try receive(
            #"{"method":"thread/status/changed","params":{"threadId":"child-thread","status":{"type":"active","activeFlags":[]}}}"#,
            into: &turnTracker
        )
        #expect(actions.count == 3)
        #expect(actions[0] == .interruptRunningTurn(firstTurnID, codexTurnID: codexTurnID))
        #expect(isForbiddenActivityFailure(actions[1], of: firstTurnID))
        #expect(actions[2] == .discardThread)
    }

    @Test func allowedItemEventsPass() throws {
        var turnTracker = trackerWithAcceptedTurn()
        #expect(try receive(#"{"method":"item/started","params":{"item":{"type":"reasoning","id":"r","summary":[],"content":[]},"threadId":"t","turnId":"codex-turn-1","startedAtMs":0}}"#, into: &turnTracker).isEmpty)
        #expect(try receive(#"{"method":"item/reasoning/textDelta","params":{"threadId":"t","turnId":"codex-turn-1","itemId":"r","delta":"…"}}"#, into: &turnTracker).isEmpty)
    }

    @Test func forbiddenItemInACompletedTurnDiscardsTheAnswer() throws {
        var turnTracker = trackerWithAcceptedTurn()
        _ = turnTracker.submit(secondTurnID)
        let actions = try receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[{"type":"commandExecution","id":"c"},{"type":"agentMessage","id":"m","text":"done"}],"status":"completed","error":null}}}"#, into: &turnTracker)
        #expect(actions.count == 3 && isForbiddenActivityFailure(actions[0], of: firstTurnID))
        // The waiting turn doesn't start on this thread.
        #expect(Array(actions.dropFirst()) == [.discardThread, .runningTurnEnded])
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
        let actions = try receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"You've hit your usage limit.","codexErrorInfo":"usageLimitExceeded","additionalDetails":null}}}}"#, into: &turnTracker)
        #expect(actions == [
            .resolveTurnWithoutResult(firstTurnID, .failed(.usageLimitReached(message: "You've hit your usage limit."))),
            .runningTurnEnded,
        ])
    }

    @Test func failureWhileTheAccountIsOverItsLimitIsAUsageLimit() throws {
        var turnTracker = trackerWithAcceptedTurn()
        _ = try receive(#"{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","primary":null,"secondary":null,"rateLimitReachedType":"rate_limit_reached"}}}"#, into: &turnTracker)
        let actions = try receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"stream disconnected","codexErrorInfo":{"responseStreamDisconnected":{"httpStatusCode":429}}}}}}"#, into: &turnTracker)
        #expect(actions.first == .resolveTurnWithoutResult(firstTurnID, .failed(.usageLimitReached(message: "stream disconnected"))))
    }

    @Test func otherFailuresStayAgentErrors() throws {
        var turnTracker = trackerWithAcceptedTurn()
        let actions = try receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"codex-turn-1","items":[],"status":"failed","error":{"message":"model not found","codexErrorInfo":"modelNotFound"}}}}"#, into: &turnTracker)
        #expect(actions.first == .resolveTurnWithoutResult(firstTurnID, .failed(.agentReportedError(message: "model not found"))))
    }

    private func recordedInterruptedCodexTurnID() throws -> String {
        let recordedInterrupt = try #require(try CodexFixtures.sentLines(in: "codex-interrupt-mid-stream.transcript", method: .turnInterrupt).first)
        return try #require((try CodexFixtures.jsonObject(recordedInterrupt)["params"] as? NSDictionary)?["turnId"] as? String)
    }
}
