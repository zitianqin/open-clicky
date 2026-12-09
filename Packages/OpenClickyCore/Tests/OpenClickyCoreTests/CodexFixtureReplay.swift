import Foundation
@testable import OpenClickyCore

// The Codex fixtures were recorded from `codex app-server` 0.167.0 with the default
// model (gpt-6-luna), reasoning effort low and the same lockdown flags and thread
// settings `CodexHarness` uses, then scrubbed: ids replaced with numbered
// placeholders, local paths and the host name replaced, the account's plan type
// nulled. The `without-lockdown` and `approval-request` recordings ran without the
// lockdown flags (the second also with approvalPolicy "untrusted") to capture what a
// forbidden command and a server request really look like.
enum CodexFixtures {
    static let allTranscriptFileNames = [
        "codex-image-turn.transcript",
        "codex-interrupt-mid-stream.transcript",
        "codex-interrupt-after-completion.transcript",
        "codex-model-list.transcript",
        "codex-shell-request-with-lockdown.transcript",
        "codex-shell-request-without-lockdown.transcript",
        "codex-approval-request-declined.transcript",
    ]

    static func receivedMessages(in fixtureFileName: String) throws -> [CodexIncomingMessage] {
        try FixtureTranscript.load(fixtureFileName).compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            return try CodexIncomingMessage.decode(line: line)
        }
    }

    static func sentLines(in fixtureFileName: String, method: CodexClientMethod) throws -> [String] {
        try FixtureTranscript.load(fixtureFileName).compactMap { entry in
            guard case .sent(let line) = entry, line.contains("\"method\":\"\(method.rawValue)\"") else { return nil }
            return line
        }
    }

    static func jsonObject(_ line: String) throws -> NSDictionary {
        guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary else {
            throw CocoaError(.coderInvalidValue)
        }
        return object
    }
}

// Plays a recorded transcript through a `CodexTurnTracker` the way `CodexHarness`
// would: the `thread/start` answer names OpenClicky's thread, our `turn/start`
// requests are tied to the turn the tracker started, their answers are reported back,
// and everything Codex sent is fed in. The test decides
// when to submit and cancel turns.
struct CodexFixtureReplay {
    var turnTracker = CodexTurnTracker()
    private(set) var actions: [CodexTurnTracker.Action] = []
    private var startedAgentTurnIDsAwaitingRequest: [AgentTurnID] = []
    private var turnStartRequestOwners: [CodexRequestID: AgentTurnID] = [:]

    init() {
        record(turnTracker.resumeTurnStarts())
    }

    mutating func submit(_ agentTurnID: AgentTurnID) {
        record(turnTracker.submit(agentTurnID))
    }

    mutating func cancel(_ agentTurnID: AgentTurnID) {
        record(turnTracker.cancel(agentTurnID))
    }

    // Returns the actions this entry caused.
    @discardableResult
    mutating func feed(_ entry: FixtureTranscriptEntry) throws -> [CodexTurnTracker.Action] {
        switch entry {
        case .sent(let line):
            let sentObject = try CodexFixtures.jsonObject(line)
            if sentObject["method"] as? String == CodexClientMethod.turnStart.rawValue, let requestNumber = sentObject["id"] as? Int {
                turnStartRequestOwners[.number(requestNumber)] = startedAgentTurnIDsAwaitingRequest.removeFirst()
            }
            return []
        case .received(let line):
            let resultingActions = try actions(for: CodexIncomingMessage.decode(line: line))
            record(resultingActions)
            return resultingActions
        case .signal, .endOfOutput:
            return []
        }
    }

    private mutating func actions(for incomingMessage: CodexIncomingMessage) throws -> [CodexTurnTracker.Action] {
        switch incomingMessage {
        case .response(let response):
            if case .success(let resultLine) = response.outcome,
               let threadStartResult = try? CodexResponse.decodeResult(CodexThreadStartResult.self, fromResultLine: resultLine) {
                turnTracker.threadStarted(codexThreadID: threadStartResult.thread.id)
                return []
            }
            guard let agentTurnID = turnStartRequestOwners[response.id] else { return [] }
            switch response.outcome {
            case .success(let resultLine):
                let codexTurnID = try CodexResponse.decodeResult(CodexTurnStartResult.self, fromResultLine: resultLine).turn.id
                return turnTracker.turnStartAccepted(agentTurnID: agentTurnID, codexTurnID: codexTurnID)
            case .failure(let error):
                return turnTracker.turnStartRejected(agentTurnID: agentTurnID, message: error.message)
            }
        case .serverRequest(let requestID, let method, let scope):
            return turnTracker.receiveServerRequest(id: requestID, method: method, scope: scope)
        case .notification(let notification, let scope):
            return turnTracker.receive(notification, scope: scope)
        }
    }

    private mutating func record(_ newActions: [CodexTurnTracker.Action]) {
        for action in newActions {
            if case .startTurn(let agentTurnID) = action {
                startedAgentTurnIDsAwaitingRequest.append(agentTurnID)
            }
        }
        actions += newActions
    }

    var completedAnswers: [AgentTurnID: String] {
        var completedAnswers: [AgentTurnID: String] = [:]
        for case .completeTurn(let agentTurnID, let answerText) in actions {
            completedAnswers[agentTurnID] = answerText
        }
        return completedAnswers
    }
}
