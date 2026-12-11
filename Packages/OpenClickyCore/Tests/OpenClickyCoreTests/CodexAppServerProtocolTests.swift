import Foundation
import Testing
@testable import OpenClickyCore

struct CodexAppServerProtocolTests {
    private func notifications(in fixtureFileName: String) throws -> [CodexServerNotification] {
        try CodexFixtures.receivedMessages(in: fixtureFileName).compactMap { message in
            guard case .notification(let notification, _) = message else { return nil }
            return notification
        }
    }

    private func successfulResult<Result: Decodable>(_ resultType: Result.Type, answering method: CodexClientMethod, in fixtureFileName: String) throws -> Result {
        let requestObject = try CodexFixtures.jsonObject(try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: method).first))
        let requestID = CodexRequestID.number(try #require(requestObject["id"] as? Int))
        for case .response(let response) in try CodexFixtures.receivedMessages(in: fixtureFileName) where response.id == requestID {
            guard case .success(let resultLine) = response.outcome else { break }
            return try CodexResponse.decodeResult(resultType, fromResultLine: resultLine)
        }
        throw CocoaError(.coderValueNotFound)
    }

    // Every recorded line decodes, and none of the lines OpenClicky reads comes out
    // unreadable (which would mean the types drifted from 0.167.0's protocol).
    @Test(arguments: CodexFixtures.allTranscriptFileNames)
    func everyRecordedLineDecodes(fixtureFileName: String) throws {
        for notification in try notifications(in: fixtureFileName) {
            switch notification {
            case .unreadableItemNotification(let method), .unreadableNotification(let method):
                Issue.record("\(method) didn't decode in \(fixtureFileName)")
            default:
                break
            }
        }
    }

    @Test func imageTurnStreamsItsAnswerAndOnlyAllowedItems() throws {
        let fixtureNotifications = try notifications(in: "codex-image-turn.transcript")
        let streamedText = fixtureNotifications.compactMap { notification -> String? in
            guard case .agentMessageDelta(_, let delta) = notification else { return nil }
            return delta
        }.joined()
        #expect(streamedText.lowercased().contains("red") && streamedText.lowercased().contains("blue"))

        let itemTypes = fixtureNotifications.compactMap { notification -> CodexThreadItemType? in
            guard case .itemLifecycle(_, let item, _) = notification else { return nil }
            return item.type
        }
        #expect(Set(itemTypes) == [.userMessage, .agentMessage])

        let completedTurns = fixtureNotifications.compactMap { notification -> CodexTurn? in
            guard case .turnCompleted(let turn) = notification else { return nil }
            return turn
        }
        #expect(completedTurns.map(\.status) == [.completed])
        #expect(fixtureNotifications.contains(.rateLimitsUpdated(CodexRateLimitSnapshot(rateLimitReachedType: nil))))

        let threadStartResult = try successfulResult(CodexThreadStartResult.self, answering: .threadStart, in: "codex-image-turn.transcript")
        #expect(!threadStartResult.thread.id.isEmpty)
        #expect(!threadStartResult.model.isEmpty)
        // Codex adds the user's global AGENTS.md on its own and says so in the answer's
        // `instructionSources` (the README documents this limit).
        let imageTurnTranscriptText = try String(contentsOf: FixtureTranscript.fixtureURL("codex-image-turn.transcript"), encoding: .utf8)
        #expect(imageTurnTranscriptText.contains("/.codex/AGENTS.md\""))
    }

    // With the lockdown flags no MCP server starts, so the token-heavy tool
    // descriptions are gone (the guard, not this, is the safety check).
    @Test func lockdownFlagsKeepMCPServersFromStarting() throws {
        for fixtureFileName in ["codex-image-turn.transcript", "codex-shell-request-with-lockdown.transcript"] {
            #expect(!(try notifications(in: fixtureFileName)).contains(.unknown(method: "mcpServer/startupStatus/updated")))
        }
        #expect(try notifications(in: "codex-shell-request-without-lockdown.transcript").contains(.unknown(method: "mcpServer/startupStatus/updated")))
    }

    @Test func modelListOffersVisibleModelsFirstAndHidesTheInternalReviewer() throws {
        let modelList = try successfulResult(CodexModelListResult.self, answering: .modelList, in: "codex-model-list.transcript")
        #expect(modelList.nextCursor == nil)
        #expect(modelList.data.filter(\.isListedDefault).count == 1)
        #expect(modelList.data.contains { $0.model == "codex-auto-review" })

        let offeredModels = CodexModelOption.agentModelOptions(offeredFrom: modelList.data, modelRunWithoutChoice: nil)
        #expect(!offeredModels.contains { $0.value == "codex-auto-review" })
        let primaryModels = offeredModels.filter { !$0.isOverflow }
        let moreModels = offeredModels.filter(\.isOverflow)
        // The user wants both the Luna and the Terra models; Terra is hidden in 0.167.0.
        #expect(primaryModels.contains { $0.displayName.contains("Luna") })
        #expect(moreModels.contains { $0.displayName.contains("Terra") })
    }

    // The user's own Codex config can name a model other than the one `model/list`
    // marks, and picking the default stores no choice. So no model is marked default
    // until a thread without a chosen model has run; then exactly the one it ran is.
    @Test func onlyTheModelRunWithoutAChoiceIsTheDefault() throws {
        let modelList = try successfulResult(CodexModelListResult.self, answering: .modelList, in: "codex-model-list.transcript")
        #expect(!CodexModelOption.agentModelOptions(offeredFrom: modelList.data, modelRunWithoutChoice: nil).contains { $0.isDefault })
        let configuredModel = try #require(modelList.data.first { !$0.isListedDefault && $0.acceptsImageInput && !$0.isHidden })
        let offeredModels = CodexModelOption.agentModelOptions(offeredFrom: modelList.data, modelRunWithoutChoice: configuredModel.model)
        #expect(offeredModels.filter(\.isDefault).map(\.value) == [configuredModel.model])
    }

    // Low effort is asked for only when the model the thread runs (as `thread/start`
    // answered) accepts it; nothing is guessed before that answer.
    @Test func lowReasoningEffortOnlyForThreadModelsThatAcceptIt() throws {
        let modelList = try successfulResult(CodexModelListResult.self, answering: .modelList, in: "codex-model-list.transcript")
        #expect(modelList.data.allSatisfy { $0.supportedReasoningEfforts.contains("low") })
        let recordedThreadModel = try successfulResult(CodexThreadStartResult.self, answering: .threadStart, in: "codex-image-turn.transcript").model
        #expect(CodexModelOption.reasoningEffortToRequest(forThreadModel: recordedThreadModel, availableModels: modelList.data) == "low")

        let highOnlyModel = try JSONDecoder().decode(
            CodexModelOption.self,
            from: Data(#"{"model":"high-only","displayName":"High only","hidden":false,"isDefault":false,"inputModalities":["text","image"],"supportedReasoningEfforts":[{"reasoningEffort":"high","description":"Deep"}]}"#.utf8)
        )
        #expect(CodexModelOption.reasoningEffortToRequest(forThreadModel: "high-only", availableModels: modelList.data + [highOnlyModel]) == nil)
        // A model the list doesn't know about, or a list that hasn't arrived.
        #expect(CodexModelOption.reasoningEffortToRequest(forThreadModel: "unlisted", availableModels: modelList.data) == nil)
        #expect(CodexModelOption.reasoningEffortToRequest(forThreadModel: recordedThreadModel, availableModels: []) == nil)
    }

    @Test func modelsThatCantSeeScreenshotsAreNotOffered() throws {
        let textOnlyModel = try JSONDecoder().decode(
            CodexModelOption.self,
            from: Data(#"{"model":"text-only","displayName":"Text only","hidden":false,"isDefault":false,"inputModalities":["text"]}"#.utf8)
        )
        #expect(CodexModelOption.agentModelOptions(offeredFrom: [textOnlyModel], modelRunWithoutChoice: nil).isEmpty)
    }

    // Guards against drift between what we send and what Codex was recorded accepting.
    @Test func encodedRequestsMatchTheRecordedOnes() throws {
        let fixtureFileName = "codex-image-turn.transcript"
        let recordedInitialize = try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .initialize).first)
        #expect(try CodexFixtures.jsonObject(CodexClientLine.initializeRequest(requestID: .number(1), clientIdentity: CodexClientIdentity(version: "0.1.0"), lockdownProfile: .chat))
            == CodexFixtures.jsonObject(recordedInitialize))
        // Regression: a job's initialize without the experimental API got no
        // `thread/settings/updated`, so every live job failed closed (FINDINGS §41).
        let recordedJobInitialize = try #require(try CodexFixtures.sentLines(in: "Jobs/codex-job-deny-never-plan-and-output.transcript", method: .initialize).first)
        #expect(try CodexFixtures.jsonObject(CodexClientLine.initializeRequest(requestID: .number(1), clientIdentity: CodexClientIdentity(version: "0.1.0"), lockdownProfile: .job))
            == CodexFixtures.jsonObject(recordedJobInitialize))

        let recordedInitialized = try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .initialized).first)
        #expect(try CodexFixtures.jsonObject(CodexClientLine.initializedNotification()) == CodexFixtures.jsonObject(recordedInitialized))

        // The recording asked for low effort in the thread's `config`; the effort now
        // goes on each `turn/start` instead, so the thread asks for nothing else.
        let recordedThreadStartObject = try CodexFixtures.jsonObject(try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .threadStart).first))
        let recordedThreadStartParameters = try #require((recordedThreadStartObject["params"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary)
        recordedThreadStartParameters.removeObject(forKey: "config")
        let encodedThreadStart = CodexClientLine.threadStartRequest(requestID: .number(2), threadConfiguration: CodexThreadConfiguration(
            workingDirectoryPath: "/private/tmp/openclicky-fixture-workspace",
            baseInstructions: "You are a concise assistant. Plain text only. Answer in one short sentence.",
            model: nil
        ))
        let encodedThreadStartObject = try CodexFixtures.jsonObject(encodedThreadStart)
        #expect(encodedThreadStartObject["params"] as? NSDictionary == recordedThreadStartParameters)
        #expect(encodedThreadStartObject["method"] as? String == recordedThreadStartObject["method"] as? String)

        let recordedTurnStartObject = try CodexFixtures.jsonObject(try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .turnStart).first))
        let recordedThreadID = try #require((recordedTurnStartObject["params"] as? NSDictionary)?["threadId"] as? String)
        let testImageData = try Data(contentsOf: FixtureTranscript.fixtureURL("red-and-blue-test-image.jpg"))
        let recordedTurnInput = AgentTurnInput(
            userText: "What two colours are in this image? One short sentence.",
            images: [AgentTurnImage(label: "Screen 1 (test image):", base64EncodedJPEG: testImageData.base64EncodedString())]
        )
        let encodedTurnStart = CodexClientLine.turnStartRequest(requestID: .number(3), threadID: recordedThreadID, turnInput: recordedTurnInput, reasoningEffort: nil)
        #expect(!encodedTurnStart.contains("\n"))
        #expect(try CodexFixtures.jsonObject(encodedTurnStart) == recordedTurnStartObject)

        // With an effort, `turn/start` carries it as `effort`, the field the stage-0 job
        // probes on 0.167.0 sent on `turn/start` and Codex accepted.
        let encodedLowEffortTurnStartParameters = try #require(try CodexFixtures.jsonObject(CodexClientLine.turnStartRequest(
            requestID: .number(3),
            threadID: recordedThreadID,
            turnInput: recordedTurnInput,
            reasoningEffort: CodexModelOption.preferredReasoningEffort
        ))["params"] as? NSDictionary)
        let recordedJobTurnStartLine = try #require(try CodexFixtures.sentLines(in: "Jobs/codex-jobs-approvals-after-respawn-resume.transcript", method: .turnStart).first)
        let recordedJobTurnStartParameters = try #require(try CodexFixtures.jsonObject(recordedJobTurnStartLine)["params"] as? NSDictionary)
        #expect(encodedLowEffortTurnStartParameters["effort"] as? String == recordedJobTurnStartParameters["effort"] as? String)
        let lowEffortParametersWithoutEffort = try #require(encodedLowEffortTurnStartParameters.mutableCopy() as? NSMutableDictionary)
        lowEffortParametersWithoutEffort.removeObject(forKey: "effort")
        #expect(lowEffortParametersWithoutEffort == recordedTurnStartObject["params"] as? NSDictionary)

        let recordedInterrupt = try #require(try CodexFixtures.sentLines(in: "codex-interrupt-mid-stream.transcript", method: .turnInterrupt).first)
        let recordedInterruptParameters = try #require(try CodexFixtures.jsonObject(recordedInterrupt)["params"] as? NSDictionary)
        let encodedInterrupt = CodexClientLine.turnInterruptRequest(
            requestID: .number(4),
            threadID: try #require(recordedInterruptParameters["threadId"] as? String),
            codexTurnID: try #require(recordedInterruptParameters["turnId"] as? String)
        )
        #expect(try CodexFixtures.jsonObject(encodedInterrupt) == CodexFixtures.jsonObject(recordedInterrupt))
    }

    // Measured: Codex asks for approval with a numeric id, accepts a JSON-RPC error as
    // the refusal ("serverRequest/resolved"), and the command never runs.
    @Test func serverRequestDecodesAndOurDeclineHasTheRecordedShape() throws {
        let fixtureFileName = "codex-approval-request-declined.transcript"
        let serverRequests = try CodexFixtures.receivedMessages(in: fixtureFileName).compactMap { message -> (CodexRequestID, String, CodexMessageScope)? in
            guard case .serverRequest(let requestID, let method, let scope) = message else { return nil }
            return (requestID, method, scope)
        }
        let serverRequest = try #require(serverRequests.first)
        #expect(serverRequests.count == 1)
        #expect(serverRequest.0 == .number(0))
        #expect(serverRequest.1 == "item/commandExecution/requestApproval")
        #expect(serverRequest.2.codexThreadID != nil && serverRequest.2.codexTurnID != nil)
        #expect(try notifications(in: fixtureFileName).contains(.unknown(method: "serverRequest/resolved")))

        let recordedDecline = try #require(try FixtureTranscript.load(fixtureFileName).compactMap { entry -> String? in
            guard case .sent(let line) = entry, line.contains("\"error\"") else { return nil }
            return line
        }.first)
        let recordedDeclineObject = try CodexFixtures.jsonObject(recordedDecline)
        let encodedDeclineObject = try CodexFixtures.jsonObject(CodexClientLine.declineServerRequest(requestID: serverRequest.0, message: CodexActivityPolicy.chat.declinedServerRequestMessage))
        #expect(encodedDeclineObject["id"] as? Int == recordedDeclineObject["id"] as? Int)
        #expect((encodedDeclineObject["error"] as? NSDictionary)?["code"] as? Int == (recordedDeclineObject["error"] as? NSDictionary)?["code"] as? Int)
        #expect(encodedDeclineObject["method"] == nil)
    }

    @Test func errorInfoDecodesBothWireShapes() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(CodexErrorInfo.self, from: Data(#""usageLimitExceeded""#.utf8)) == .usageLimitExceeded)
        #expect(try decoder.decode(CodexErrorInfo.self, from: Data(#"{"responseStreamDisconnected":{"httpStatusCode":502}}"#.utf8)) == .other("responseStreamDisconnected"))
    }

    // MARK: - Lockdown flags

    @Test func lockdownArgumentsReplaceEveryListedMCPServerWithADisabledOne() throws {
        let mcpServerNames = try CodexLockdownArguments.decodeMCPServerNames(Data(contentsOf: FixtureTranscript.fixtureURL("codex-mcp-list.json")))
        #expect(mcpServerNames == ["board", "computer-use"])

        let lockdownArguments = try CodexLockdownArguments.arguments(for: .chat, disablingMCPServersNamed: mcpServerNames)
        let configOverrides = stride(from: 1, to: lockdownArguments.count, by: 2).map { lockdownArguments[$0] }
        // Every value is a `-c` override; `--disable` would stop start-up on an unknown name.
        #expect(stride(from: 0, to: lockdownArguments.count, by: 2).allSatisfy { lockdownArguments[$0] == "-c" })
        #expect(configOverrides.contains(#"mcp_servers.board={command="/usr/bin/true",enabled=false}"#))
        // Hyphens are fine bare; quoting the name would break start-up (measured).
        #expect(configOverrides.contains(#"mcp_servers.computer-use={command="/usr/bin/true",enabled=false}"#))
        #expect(configOverrides.contains("features.shell_tool=false"))
        #expect(configOverrides.contains("features.guardian_approval=false"))
        // Turning code mode's host off fails every turn (measured).
        #expect(!configOverrides.contains("features.code_mode_host=false"))
        #expect(configOverrides.contains("web_search=\"disabled\""))
        #expect(configOverrides.count == CodexLockdownArguments.specification(for: .chat).disabledFeatureNames.count + 2 + CodexLockdownArguments.specification(for: .chat).instructionTrimOverrides.count + CodexLockdownArguments.backgroundProgramOverrides.count)
    }

    // Regression: the user's `notify` program ran after every turn, and one started a
    // runaway process chain during OpenClicky's probes.
    @Test func lockdownArgumentsTurnOffTheNotifyProgram() throws {
        let lockdownArguments = try CodexLockdownArguments.arguments(for: .chat, disablingMCPServersNamed: [])
        #expect(lockdownArguments.contains("notify=[]"))
    }

    // Regression: a server `-c` can't address used to be logged and left running, and
    // MCP tool calls go out before the turn tracker can stop them.
    @Test func anMCPServerThatCantBeTurnedOffStopsStartUp() {
        #expect(throws: CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff(mcpServerNames: ["team.tools", "my server"])) {
            try CodexLockdownArguments.arguments(for: .chat, disablingMCPServersNamed: ["board", "team.tools", "my server"])
        }
    }

    @Test func onlyBareKeyMCPServerNamesCanBeAddressed() {
        #expect(CodexLockdownArguments.configOverrideDisablingMCPServer(named: "node_repl") == #"mcp_servers.node_repl={command="/usr/bin/true",enabled=false}"#)
        #expect(CodexLockdownArguments.configOverrideDisablingMCPServer(named: "team.tools") == nil)
        #expect(CodexLockdownArguments.configOverrideDisablingMCPServer(named: "my server") == nil)
        #expect(CodexLockdownArguments.configOverrideDisablingMCPServer(named: "café") == nil)
        #expect(CodexLockdownArguments.configOverrideDisablingMCPServer(named: "") == nil)
    }

    // MARK: - Version and login

    @Test func versionParsingAndMinimum() {
        let installedVersion = CodexVersion.parse(versionOutput: "codex-cli 0.167.0\n")
        #expect(installedVersion == CodexVersion.minimumTestedVersion)
        #expect(installedVersion?.isAtLeastMinimumTestedVersion == true)
        #expect(CodexVersion.parse(versionOutput: "codex-cli 0.166.9")?.isAtLeastMinimumTestedVersion == false)
        #expect(CodexVersion.parse(versionOutput: "codex-cli 0.1000.0")?.isAtLeastMinimumTestedVersion == true)
        #expect(CodexVersion.parse(versionOutput: "codex-cli 1.0")?.isAtLeastMinimumTestedVersion == true)
        #expect(CodexVersion.parse(versionOutput: "command not found") == nil)
        // Equality is the shared component comparison, not a synthesized array compare.
        #expect(CodexVersion(numericComponents: [0, 167]) == CodexVersion.minimumTestedVersion)
    }

    // Outputs as measured on 0.167.0 (both printed on stderr).
    @Test func loginStatusFollowsTheExitStatus() throws {
        #expect(try CodexLoginStatusQuery.parse(exitStatus: .exited(exitCode: 0), outputText: "Logged in using ChatGPT\n") == .loggedIn(.chatGPT))
        #expect(try CodexLoginStatusQuery.parse(exitStatus: .exited(exitCode: 1), outputText: "Not logged in\n") == .notLoggedIn)
        #expect(try CodexLoginStatusQuery.parse(exitStatus: .exited(exitCode: 0), outputText: "Logged in using an API key - sk-proj-***ABCDE\n")
            == .loggedIn(.other(description: "an API key")))
        #expect(throws: CodexLoginStatusError.self) {
            try CodexLoginStatusQuery.parse(exitStatus: .killedBySignal(signalNumber: SIGKILL), outputText: "")
        }
    }
}
