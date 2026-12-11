import Darwin
import Foundation
import Testing
@testable import OpenClickyCore

// A connector job's turn through the real process plumbing, with a shell script standing
// in for `claude` (`FakeClaudeJobCLI`): the configuration on fd 3, the init check, the
// log cleanup, the process group ended after the turn, and secrets kept off the record,
// the argv and the CLI's environment.
struct ConnectorJobSessionTests {
    static let secretValue = "CANARY-SECRET-value"

    private struct Harness {
        let scratchFolderURL: URL
        let store: JobStore
        let jobRecord: JobRecord
        let connector: JobConnector
        let workspace: JobWorkspace
        // Settings › Connectors as the turns see it.
        let connectorLookup: FakeConnectorLookup

        static func make(connector: JobConnector = JobConnectorTests.makeConnector(), requestedMacAppGroups: [MacToolGroup] = []) async throws -> Harness {
            // A space in the agent folder, like `~/OpenClicky Jobs`, so the cache folder name
            // is worked out the way the CLI does it.
            let scratchFolderURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-connector-session-\(UUID().uuidString)", directoryHint: .isDirectory)
            let agentFolderURL = scratchFolderURL.appending(path: "OpenClicky Jobs", directoryHint: .isDirectory)
            let store = JobStore(rootDirectoryURL: scratchFolderURL.appending(path: "store", directoryHint: .isDirectory), agentFolderURL: agentFolderURL, connectorLogsHomeFolderPath: scratchFolderURL.path)
            let jobID = JobID(uuid: UUID())
            let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Notes", inAgentFolder: agentFolderURL)
            let jobRecord = JobRecord(id: jobID, title: "Notes", brief: "Read my notes.", agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: .askEachTime, createdAt: .now, attachedConnectors: [connector.attachment], requestedMacAppGroups: requestedMacAppGroups)
            try await store.create(jobRecord)
            return Harness(scratchFolderURL: scratchFolderURL, store: store, jobRecord: jobRecord, connector: connector, workspace: workspace, connectorLookup: FakeConnectorLookup(connectors: [connector]))
        }

        var reportedWorkingDirectoryPath: String {
            workspace.folderURL.resolvingSymlinksInPath().path
        }

        // As the CLI's `getcwd()` gives it: `/private/var/…`, which Foundation shortens.
        var realWorkingDirectoryPath: String {
            workspace.folderURL.withUnsafeFileSystemRepresentation { fileSystemPath in
                let resolvedPath = realpath(fileSystemPath!, nil)!
                defer { free(resolvedPath) }
                return String(cString: resolvedPath)
            }
        }

        var configurationLogURL: URL { scratchFolderURL.appending(path: "mcp-config.log") }
        var leftoverProcessIdentifierURL: URL { scratchFolderURL.appending(path: "leftover.pid") }

        var connectorLogFolderURL: URL {
            scratchFolderURL
                .appending(path: "Library/Caches/claude-cli-nodejs", directoryHint: .isDirectory)
                .appending(path: ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: realWorkingDirectoryPath), directoryHint: .isDirectory)
                .appending(path: "mcp-logs-\(connector.attachment.serverName)", directoryHint: .isDirectory)
        }

        // The init of a connector job whose server reported `serverStatus` (nil: not listed).
        func initialization(serverStatus: String?, listedToolNames: [String] = ["list_items"]) -> String {
            let mcpServers = serverStatus.map { #"[{"name":"\#(connector.attachment.serverName)","status":"\#($0)","source":"dynamic"}]"# } ?? "[]"
            let toolNames = FakeClaudeJobCLI.allExpectedToolNames + listedToolNames.map { "\(connector.attachment.toolNamePrefix)\($0)" }
            return #"{"type":"system","subtype":"init","cwd":"\#(reportedWorkingDirectoryPath)","session_id":"\#(FakeClaudeJobCLI.sessionIDPlaceholder)","tools":[\#(toolNames.map { "\"\($0)\"" }.joined(separator: ","))],"permissionMode":"acceptEdits","mcp_servers":\#(mcpServers),"slash_commands":[],"skills":[],"plugins":[{"name":"cc-plugin-agents-md","path":"builtin","source":"cc-plugin-agents-md@builtin"}],"additional_directories":[]}"#
        }

        // Script lines run before init, as a CLI starting its servers would: read the
        // configuration from fd 3, leave a server log, and leave a process in the group that
        // outlives the CLI, as a wrapper's server does (it holds none of the CLI's pipes).
        var startServersLikeTheCLI: String {
            """
            cat <&3 > '\(configurationLogURL.path)'
            mkdir -p '\(connectorLogFolderURL.path)'
            printf 'server said %s\\n' 'token' > '\(connectorLogFolderURL.path)/1.jsonl'
            sleep 600 < /dev/null > /dev/null 2>&1 &
            printf '%s' "$!" > '\(leftoverProcessIdentifierURL.path)'
            """
        }

        func runTurn(scriptBody: String, secretReader: FakeConnectorSecretReader, browserTurnTokenIssuer: (any BrowserTurnTokenIssuing)? = nil) async throws -> (fakeCLI: FakeClaudeJobCLI, finalRecord: JobRecord) {
            let fakeCLI = try FakeClaudeJobCLI(in: scratchFolderURL, scriptBody: scriptBody)
            let session = ClaudeJobSession(
                jobID: jobRecord.id,
                store: store,
                configuration: .init(
                    executableURL: fakeCLI.executableURL,
                    resolvedEnvironment: ["PATH": "/usr/bin:/bin", "HOME": scratchFolderURL.path, "USER": NSUserName()],
                    connectorLookup: connectorLookup,
                    connectorSecretReader: secretReader,
                    browserTurnTokenIssuer: browserTurnTokenIssuer
                )
            )
            let updates = session.updates
            let drain = Task { for await _ in updates {} }
            try await session.run()
            await drain.value
            return (fakeCLI, try #require(await store.record(for: jobRecord.id)))
        }

        var secretReader: FakeConnectorSecretReader {
            FakeConnectorSecretReader(secretValuesByKey: [.init(connectorID: connector.id, variableName: "CANARY_TOKEN"): ConnectorJobSessionTests.secretValue])
        }

        func remove() {
            try? FileManager.default.removeItem(at: scratchFolderURL)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func connectorTurnGetsItsConfigurationOnFileDescriptor3AndCleansUpAfter() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let (fakeCLI, finalRecord) = try await harness.runTurn(scriptBody: [
            harness.startServersLikeTheCLI,
            FakeClaudeJobCLI.emit(harness.initialization(serverStatus: "connected")),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Read them.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: harness.secretReader)

        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        // The configuration arrived whole on fd 3, secret included, in the server's env.
        let configuration = try JSONDecoder().decode(JobJSONValue.self, from: Data(contentsOf: harness.configurationLogURL))
        #expect(configuration[field: "mcpServers"]?[field: harness.connector.attachment.serverName]?[field: "env"]?[field: "CANARY_TOKEN"] == .string(Self.secretValue))
        #expect(try fakeCLI.loggedArgument(after: "--mcp-config") == "/dev/fd/3")

        // Never in argv, the CLI's environment, its stdin or the record.
        for loggedFileURL in [fakeCLI.argumentsLogURL, fakeCLI.environmentLogURL, fakeCLI.standardInputLogURL] {
            #expect(try !String(contentsOf: loggedFileURL, encoding: .utf8).contains(Self.secretValue))
        }
        #expect(try fakeCLI.loggedLines(at: fakeCLI.environmentLogURL).contains("MCP_TIMEOUT=5000"))
        let recordFileURL = harness.scratchFolderURL.appending(path: "store/\(harness.jobRecord.id.uuid.uuidString)/job.json")
        #expect(try !String(contentsOf: recordFileURL, encoding: .utf8).contains(Self.secretValue))

        // The server's log is gone, and so is what it left in the process group.
        #expect(!FileManager.default.fileExists(atPath: harness.connectorLogFolderURL.path))
        let leftoverProcessIdentifier = try #require(pid_t(String(contentsOf: harness.leftoverProcessIdentifierURL, encoding: .utf8)))
        #expect(SystemJobProcessLivenessChecker.identityOfRunningProcess(processIdentifier: leftoverProcessIdentifier) == nil)
    }

    // Records the tokens a turn is given and gives back.
    private actor FakeBrowserTurnTokenIssuer: BrowserTurnTokenIssuing {
        private(set) var issuedTokens: [String] = []
        private(set) var droppedTokens: [String] = []

        func issueTurnToken() -> String {
            let token = BrowserHelperTurnToken.generate()
            issuedTokens.append(token)
            return token
        }

        func dropTurnToken(_ token: String) {
            droppedTokens.append(token)
        }
    }

    // A turn that starts the Mac apps helper with the browser group gives it a fresh
    // browser token in its own server's env on fd 3 (never argv, the CLI's environment or
    // the record), and drops the token when the turn ends.
    @Test(.timeLimit(.minutes(1)))
    func macAppsTurnGetsABrowserTokenOnlyOnFileDescriptor3AndDropsItAfter() async throws {
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: "/usr/bin/true", enabledGroups: [.contacts, .browserRead], grantedConsentFolderPaths: []))
        let harness = try await Harness.make(connector: macApps, requestedMacAppGroups: [.contacts, .browserRead])
        defer { harness.remove() }
        let tokenIssuer = FakeBrowserTurnTokenIssuer()
        let (fakeCLI, finalRecord) = try await harness.runTurn(scriptBody: [
            "cat <&3 > '\(harness.configurationLogURL.path)'",
            FakeClaudeJobCLI.emit(harness.initialization(serverStatus: "connected", listedToolNames: [])),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Done.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: FakeConnectorSecretReader(), browserTurnTokenIssuer: tokenIssuer)

        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        let issuedTokens = await tokenIssuer.issuedTokens
        #expect(issuedTokens.count == 1)
        let turnToken = try #require(issuedTokens.first)
        #expect(await tokenIssuer.droppedTokens == [turnToken])
        let configuration = try JSONDecoder().decode(JobJSONValue.self, from: Data(contentsOf: harness.configurationLogURL))
        #expect(configuration[field: "mcpServers"]?[field: macApps.attachment.serverName]?[field: "env"] == .object([BrowserHelperTurnToken.environmentVariableName: .string(turnToken)]))
        for loggedFileURL in [fakeCLI.argumentsLogURL, fakeCLI.environmentLogURL, fakeCLI.standardInputLogURL] {
            #expect(try !String(contentsOf: loggedFileURL, encoding: .utf8).contains(turnToken))
        }
        let recordFileURL = harness.scratchFolderURL.appending(path: "store/\(harness.jobRecord.id.uuid.uuidString)/job.json")
        #expect(try !String(contentsOf: recordFileURL, encoding: .utf8).contains(turnToken))
    }

    // A helper without the browser group gets no token, so it can't reach the broker.
    @Test(.timeLimit(.minutes(1)))
    func macAppsTurnWithoutTheBrowserGroupGetsNoToken() async throws {
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: "/usr/bin/true", enabledGroups: [.contacts, .browserRead], grantedConsentFolderPaths: []))
        let harness = try await Harness.make(connector: macApps, requestedMacAppGroups: [.contacts])
        defer { harness.remove() }
        let tokenIssuer = FakeBrowserTurnTokenIssuer()
        let (_, finalRecord) = try await harness.runTurn(scriptBody: [
            "cat <&3 > '\(harness.configurationLogURL.path)'",
            FakeClaudeJobCLI.emit(harness.initialization(serverStatus: "connected", listedToolNames: [])),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Done.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: FakeConnectorSecretReader(), browserTurnTokenIssuer: tokenIssuer)

        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(await tokenIssuer.issuedTokens.isEmpty)
        let configuration = try JSONDecoder().decode(JobJSONValue.self, from: Data(contentsOf: harness.configurationLogURL))
        #expect(configuration[field: "mcpServers"]?[field: macApps.attachment.serverName]?[field: "env"] == .object([:]))
    }

    // A connector that didn't connect only has no tools: the turn goes on and completes,
    // and the card says which one didn't start and why.
    @Test(.timeLimit(.minutes(1)))
    func connectorThatDidNotConnectLeavesTheTurnRunningAndIsShownOnTheCard() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let (_, finalRecord) = try await harness.runTurn(scriptBody: [
            harness.startServersLikeTheCLI,
            FakeClaudeJobCLI.emit(harness.initialization(serverStatus: "failed")),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Did without it.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: harness.secretReader)
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(finalRecord.latestTurnConnectorNotices == [.didNotStart(connectorName: "Canary Notes", reason: "failed")])
        #expect(JobCardPresentation(jobRecord: finalRecord).connectorNoticeLines == ["Canary Notes didn't start: failed. Check its command in Settings › Connectors, then Resume."])
        #expect(!FileManager.default.fileExists(atPath: harness.connectorLogFolderURL.path))
    }

    // A connector removed or switched off in Settings since the job was created is left out
    // of the next turn, which with none left runs as a plain job: `--safe-mode`, no MCP
    // configuration, no `MCP_TIMEOUT`, nothing read from the Keychain.
    @Test(.timeLimit(.minutes(1)))
    func connectorRemovedInSettingsIsLeftOutAndTheTurnRunsAsAPlainJob() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        await harness.connectorLookup.remove(harness.connector.id)
        let plainInitialization = harness.initialization(serverStatus: nil)
            .replacingOccurrences(of: #","\#(harness.connector.attachment.toolNamePrefix)list_items""#, with: "")
        let (fakeCLI, finalRecord) = try await harness.runTurn(scriptBody: [
            FakeClaudeJobCLI.emit(plainInitialization),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.assistantText),
            FakeClaudeJobCLI.emit(FakeClaudeJobCLI.successfulResult(spokenSummary: "Done.")),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: FakeConnectorSecretReader())
        #expect(finalRecord.lifecycleState == .finished(outcome: .completed))
        #expect(finalRecord.latestTurnConnectorNotices == [.leftOut(connectorName: "Canary Notes")])
        let loggedArguments = try fakeCLI.loggedLines(at: fakeCLI.argumentsLogURL)
        #expect(loggedArguments.contains("--safe-mode"))
        #expect(!loggedArguments.contains("--mcp-config"))
        #expect(try !fakeCLI.loggedLines(at: fakeCLI.environmentLogURL).contains("MCP_TIMEOUT=5000"))
    }

    // Deleting a connector job removes its connector logs too, before the folder they're
    // named from is gone; so does launch recovery, for a turn a crash cut short.
    @Test(.timeLimit(.minutes(1)))
    func deletingAConnectorJobRemovesItsLogs() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        // Named from the job folder's real path, so worked out while the folder exists.
        let connectorLogFolderURL = harness.connectorLogFolderURL
        try FileManager.default.createDirectory(at: connectorLogFolderURL, withIntermediateDirectories: true)
        try Data("token".utf8).write(to: connectorLogFolderURL.appending(path: "1.jsonl"))
        await harness.store.removeConnectorLogsOfJobsWithConnectors()
        #expect(!FileManager.default.fileExists(atPath: connectorLogFolderURL.path))

        try FileManager.default.createDirectory(at: connectorLogFolderURL, withIntermediateDirectories: true)
        try await harness.store.deleteJob(harness.jobRecord.id)
        #expect(!FileManager.default.fileExists(atPath: connectorLogFolderURL.path))
    }

    // A removed connector's secret is gone: the turn fails before anything is spawned.
    @Test(.timeLimit(.minutes(1)))
    func unreadableSecretFailsBeforeTheSpawn() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let (fakeCLI, finalRecord) = try await harness.runTurn(scriptBody: FakeClaudeJobCLI.logStandardInputUntilClosed, secretReader: FakeConnectorSecretReader())
        #expect(finalRecord.failureReason?.description.contains("Couldn't read the secret CANARY_TOKEN of the connector Canary Notes") == true)
        #expect(try fakeCLI.loggedLines(at: fakeCLI.invocationsLogURL).isEmpty)
    }

    // A tool of a server the job doesn't have is denied and ends the job.
    @Test(.timeLimit(.minutes(1)))
    func requestForAnUnattachedServersToolIsDeniedAndFailsTheJob() async throws {
        let harness = try await Harness.make()
        defer { harness.remove() }
        let unattachedRequest = #"{"type":"control_request","request_id":"req-1","request":{"subtype":"can_use_tool","tool_name":"mcp__openclicky-other__list_items","display_name":"List Items","input":{},"tool_use_id":"toolu_1"}}"#
        let (fakeCLI, finalRecord) = try await harness.runTurn(scriptBody: [
            FakeClaudeJobCLI.emit(harness.initialization(serverStatus: "connected")),
            FakeClaudeJobCLI.emit(unattachedRequest),
            FakeClaudeJobCLI.logStandardInputUntilClosed,
        ].joined(separator: "\n"), secretReader: harness.secretReader)
        #expect(finalRecord.failureReason?.description.contains("mcp__openclicky-other__list_items, which isn't one of the job's connectors") == true)
        #expect(try fakeCLI.loggedLines(at: fakeCLI.invocationsLogURL).count == 1)
    }
}
