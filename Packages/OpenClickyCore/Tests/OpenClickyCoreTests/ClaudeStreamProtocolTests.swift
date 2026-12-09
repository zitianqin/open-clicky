import Foundation
import Testing
@testable import OpenClickyCore

struct ClaudeStreamProtocolTests {
    private func receivedEvents(in fixtureFileName: String) throws -> [ClaudeStreamEvent] {
        try FixtureTranscript.load(fixtureFileName).compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            return try ClaudeStreamEvent.decode(line: line)
        }
    }

    private func results(in events: [ClaudeStreamEvent]) -> [ClaudeTurnResult] {
        events.compactMap { event in
            guard case .result(let turnResult) = event else { return nil }
            return turnResult
        }
    }

    @Test(arguments: FixtureTranscript.allClaudeTranscriptFileNames)
    func everyRecordedLineDecodes(fixtureFileName: String) throws {
        _ = try receivedEvents(in: fixtureFileName)
    }

    @Test func imageTurnStreamsTheSameTextItsResultReports() throws {
        let events = try receivedEvents(in: "claude-initialize-then-image-turn.transcript")

        guard case .controlResponse(let initializeResponse) = events.first,
              case .success(let initializePayload) = initializeResponse.outcome,
              let models = initializePayload.models
        else {
            Issue.record("The first event should be the successful initialize answer")
            return
        }
        #expect(initializeResponse.requestID == "req_init")
        #expect(models.contains { $0.value == "haiku" && !$0.isOverflowModel })
        #expect(models.contains { $0.isOverflowModel })
        // Exactly one entry is the CLI's own default, which the app shows when no model was picked.
        #expect(models.filter(\.isCommandLineDefault).count == 1)

        let streamedText = events.compactMap { event -> String? in
            guard case .textDelta(let textDelta) = event else { return nil }
            return textDelta
        }.joined()
        let turnResults = results(in: events)
        #expect(turnResults.count == 1)
        #expect(turnResults.first?.isError == false)
        #expect(turnResults.first?.resultText == streamedText)
        #expect(!streamedText.isEmpty)

        let systemInitializations = events.compactMap { event -> ClaudeSystemInitialization? in
            guard case .systemInitialization(let systemInitialization) = event else { return nil }
            return systemInitialization
        }
        #expect(systemInitializations.first?.capabilities.contains(.interruptReceipt) == true)
        #expect(events.contains(.unknown(description: "rate_limit_event")))
    }

    // Measured: a mid-stream control interrupt is acknowledged, then the turn ends with
    // exactly one error result.
    @Test func midStreamInterruptEndsTheTurnWithOneErrorResult() throws {
        let events = try receivedEvents(in: "claude-interrupt-mid-stream.transcript")
        let turnResults = results(in: events)
        #expect(turnResults.count == 1)
        #expect(turnResults.first?.isError == true)
        #expect(turnResults.first?.subtype == "error_during_execution")
        #expect(turnResults.first?.resultText == nil)
        #expect(events.contains(.controlResponse(ClaudeControlResponseFixtures.interruptAcknowledged(requestID: "req_int1"))))
    }

    // Measured: an interrupt sent before any output still yields exactly one result for
    // that turn, and the next turn works normally.
    @Test func interruptBeforeFirstOutputStillYieldsOneResultPerTurn() throws {
        let transcript = try FixtureTranscript.load("claude-interrupt-before-first-output.transcript")
        try expectOneResultPerSentUserMessage(transcript)
    }

    // Measured: an interrupt that arrives after the turn's result is acknowledged and
    // produces no second result; the next turn gets exactly its own result.
    @Test func lateInterruptProducesNoExtraResult() throws {
        let transcript = try FixtureTranscript.load("claude-interrupt-after-result.transcript")
        try expectOneResultPerSentUserMessage(transcript)
        let turnResults = results(in: try receivedEvents(in: "claude-interrupt-after-result.transcript"))
        #expect(turnResults.map(\.resultText) == ["ok", "second"])
    }

    // Measured: SIGINT ends the turn with one result, then the process exits.
    @Test func sigintEndsTheTurnAndThenTheProcess() throws {
        let transcript = try FixtureTranscript.load("claude-sigint-mid-stream.transcript")
        let entriesAfterSignal = transcript.drop { $0 != .signal("SIGINT") }.dropFirst()
        let eventsAfterSignal = try entriesAfterSignal.compactMap { entry -> ClaudeStreamEvent? in
            guard case .received(let line) = entry else { return nil }
            return try ClaudeStreamEvent.decode(line: line)
        }
        let turnResults = results(in: eventsAfterSignal)
        #expect(turnResults.count == 1)
        #expect(turnResults.first?.subtype == "error_during_execution")
        #expect(transcript.last == .endOfOutput)
        guard case .result = eventsAfterSignal.last else {
            Issue.record("The result should be the last event before the process exits")
            return
        }
    }

    @Test func unknownModelIsAnErrorResultWithAReadableMessage() throws {
        let turnResults = results(in: try receivedEvents(in: "claude-unknown-model-turn.transcript"))
        #expect(turnResults.count == 1)
        #expect(turnResults.first?.isError == true)
        // The CLI reports API errors with subtype "success"; only is_error tells them apart.
        #expect(turnResults.first?.subtype == "success")
        #expect(turnResults.first?.resultText?.contains("no-such-model-xyz") == true)
    }

    @Test func unsupportedControlRequestDecodesAsFailure() throws {
        let events = try receivedEvents(in: "claude-unsupported-control-request.transcript")
        #expect(events == [.controlResponse(ClaudeControlResponseFixtures.failure(
            requestID: "req_bogus",
            message: "Unsupported control request subtype: definitely_not_real"
        ))])
    }

    // Guards against drift between what we send and what the CLI was recorded accepting.
    @Test func encodedUserMessageMatchesTheRecordedOne() throws {
        let transcript = try FixtureTranscript.load("claude-initialize-then-image-turn.transcript")
        let recordedUserMessageLines = transcript.compactMap { entry -> String? in
            guard case .sent(let line) = entry, line.contains("\"type\":\"user\"") else { return nil }
            return line
        }
        let recordedUserMessageLine = try #require(recordedUserMessageLines.first)
        let testImageData = try Data(contentsOf: FixtureTranscript.fixtureURL("red-and-blue-test-image.jpg"))
        let encodedUserMessageLine = ClaudeStreamInputLine.userMessage(for: AgentTurnInput(
            userText: "What two colours are in this image? One short sentence.",
            images: [AgentTurnImage(label: "Screen 1 (test image):", base64EncodedJPEG: testImageData.base64EncodedString())]
        ))
        #expect(!encodedUserMessageLine.contains("\n"))
        #expect(try jsonObject(encodedUserMessageLine) == jsonObject(recordedUserMessageLine))

        let encodedInterruptLine = ClaudeStreamInputLine.controlRequest(requestID: "req_int", subtype: .interrupt)
        let recordedInterruptLine = try #require(try FixtureTranscript.load("claude-interrupt-before-first-output.transcript").compactMap { entry -> String? in
            guard case .sent(let line) = entry, line.contains("control_request") else { return nil }
            return line
        }.first)
        #expect(try jsonObject(encodedInterruptLine) == jsonObject(recordedInterruptLine))
    }

    @Test func authStatusDecodesSignedInAndSignedOut() throws {
        let signedIn = try ClaudeCodeAuthStatus.decode(Data(contentsOf: FixtureTranscript.fixtureURL("claude-auth-status-logged-in.json")))
        #expect(try signedIn == ClaudeCodeAuthStatus.decode(Data(#"{"loggedIn":true,"authMethod":"claude.ai"}"#.utf8)))
        #expect(signedIn.isLoggedIn)
        #expect(signedIn.authenticationMethod == .claudeSubscription)

        let signedOut = try ClaudeCodeAuthStatus.decode(Data(contentsOf: FixtureTranscript.fixtureURL("claude-auth-status-logged-out.json")))
        #expect(!signedOut.isLoggedIn)
        #expect(signedOut.authenticationMethod == ClaudeCodeAuthenticationMethod.none)
    }

    @Test func versionParsingAndMinimum() {
        let installedVersion = ClaudeCodeVersion.parse(versionOutput: "2.1.340 (Claude Code)\n")
        #expect(installedVersion == ClaudeCodeVersion.minimumTestedVersion)
        #expect(installedVersion?.isAtLeastMinimumTestedVersion == true)
        #expect(ClaudeCodeVersion.parse(versionOutput: "2.1.99 (Claude Code)")?.isAtLeastMinimumTestedVersion == false)
        #expect(ClaudeCodeVersion.parse(versionOutput: "2.10.0 (Claude Code)")?.isAtLeastMinimumTestedVersion == true)
        #expect(ClaudeCodeVersion.parse(versionOutput: "command not found") == nil)
    }

    private func expectOneResultPerSentUserMessage(_ transcript: [FixtureTranscriptEntry], sourceLocation: SourceLocation = #_sourceLocation) throws {
        var userMessagesAwaitingResult = 0
        for entry in transcript {
            switch entry {
            case .sent(let line) where line.contains("\"type\":\"user\""):
                #expect(userMessagesAwaitingResult == 0, "A new turn was sent before the previous one's result", sourceLocation: sourceLocation)
                userMessagesAwaitingResult += 1
            case .received(let line):
                if case .result = try ClaudeStreamEvent.decode(line: line) {
                    userMessagesAwaitingResult -= 1
                    #expect(userMessagesAwaitingResult == 0, "A result arrived with no turn waiting for it", sourceLocation: sourceLocation)
                }
            case .sent, .signal, .endOfOutput:
                break
            }
        }
        #expect(userMessagesAwaitingResult == 0, sourceLocation: sourceLocation)
    }

    private func jsonObject(_ line: String) throws -> NSDictionary {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? NSDictionary)
    }
}

enum ClaudeControlResponseFixtures {
    static func interruptAcknowledged(requestID: String) -> ClaudeControlResponse {
        decodeControlResponse(#"{"subtype":"success","request_id":"\#(requestID)","response":{"still_queued":[]}}"#)
    }

    static func failure(requestID: String, message: String) -> ClaudeControlResponse {
        decodeControlResponse(#"{"subtype":"error","request_id":"\#(requestID)","error":"\#(message)"}"#)
    }

    private static func decodeControlResponse(_ json: String) -> ClaudeControlResponse {
        // Building the value by decoding keeps the type's initialiser private to decoding.
        try! JSONDecoder().decode(ClaudeControlResponse.self, from: Data(json.utf8))
    }
}
