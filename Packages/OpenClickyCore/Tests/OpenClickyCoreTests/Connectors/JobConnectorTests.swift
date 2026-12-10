import Foundation
import Testing
@testable import OpenClickyCore

// The connector model, the per-turn MCP configuration, the launch flags and the log
// cleanup. The init check and approvals are driven by the recorded M2 fixtures.
struct JobConnectorTests {
    static func makeConnector(
        displayName: String = "Canary Notes",
        environmentVariables: [JobConnectorEnvironmentVariable] = [
            JobConnectorEnvironmentVariable(name: "CANARY_NAME", value: .plain("canary")),
            JobConnectorEnvironmentVariable(name: "CANARY_TOKEN", value: .keychainSecret),
        ]
    ) -> JobConnector {
        JobConnector(
            id: JobConnectorID(uuid: UUID()),
            displayName: displayName,
            executablePath: "/usr/bin/python3",
            arguments: ["/tmp/canary_mcp.py", "stdio"],
            environmentVariables: environmentVariables
        )
    }

    @Test func serverNameIsPrefixedSluggedAndUniquePerConnector() {
        let connector = Self.makeConnector(displayName: "Notion — Work Space!!")
        #expect(connector.attachment.serverName == "openclicky-notion-work-space-" + JobShortID(derivedFrom: connector.id.uuid).rawValue)
        #expect(Self.makeConnector(displayName: "日本").attachment.serverName.hasPrefix("openclicky-connector-"))
        #expect(Self.makeConnector(displayName: "Notion").attachment.serverName != Self.makeConnector(displayName: "Notion").attachment.serverName)
        #expect(connector.attachment.toolNamePrefix == "mcp__\(connector.attachment.serverName)__")
    }

    @Test func validationRefusesWhatCouldMisleadOrBeRewritten() {
        func problem(_ connector: JobConnector) -> JobConnectorProblem? {
            do throws(JobConnectorProblem) {
                try connector.validate()
                return nil
            } catch {
                return error
            }
        }
        let valid = Self.makeConnector()
        #expect(problem(valid) == nil)
        #expect(problem(Self.makeConnector(displayName: "  ")) == .displayNameEmpty)
        #expect(problem(Self.makeConnector(displayName: "Notes\u{202E}evil")) == .displayNameHasHiddenCharacters)
        #expect(problem(Self.makeConnector(displayName: String(repeating: "a", count: 41))) == .displayNameTooLong(maximumCharacterCount: 40))
        #expect(problem(JobConnector(id: valid.id, displayName: "x", executablePath: "npx", arguments: [], environmentVariables: [])) == .executablePathNotAbsolute)
        #expect(problem(JobConnector(id: valid.id, displayName: "x", executablePath: "/bin/x", arguments: ["${HOME}"], environmentVariables: [])) == .containsVariableExpansion)
        #expect(problem(Self.makeConnector(environmentVariables: [.init(name: "1TOKEN", value: .plain(""))])) == .environmentVariableNameInvalid(name: "1TOKEN"))
        #expect(problem(Self.makeConnector(environmentVariables: [.init(name: "A", value: .plain("")), .init(name: "A", value: .keychainSecret)])) == .environmentVariableNamedTwice(name: "A"))
    }

    // Every MCP call asks (FINDINGS M2 §16): only a job that can ask gets connectors.
    @Test(arguments: JobAutonomyLevel.allCases)
    func onlyJobsThatAskGetConnectors(autonomyLevel: JobAutonomyLevel) {
        let connectors = [Self.makeConnector()]
        #expect(JobConnector.attachable(connectors, toJobAt: autonomyLevel) == (autonomyLevel == .askEachTime ? connectors : []))
    }

    // The secret goes into its own server's `env` only, read at the turn's start; the
    // record keeps the reference, never the value.
    @Test func configurationCarriesEachSecretInItsOwnServerOnly() async throws {
        let notes = Self.makeConnector(displayName: "Notes")
        let tracker = Self.makeConnector(displayName: "Tracker", environmentVariables: [.init(name: "TRACKER_TOKEN", value: .keychainSecret)])
        let secretReader = FakeConnectorSecretReader(secretValuesByKey: [
            .init(connectorID: notes.id, variableName: "CANARY_TOKEN"): "SECRET-NOTES",
            .init(connectorID: tracker.id, variableName: "TRACKER_TOKEN"): "SECRET-TRACKER",
        ])
        let configurationData = try await ClaudeJobMCPConfiguration.configurationData(for: Self.turnConnectors([notes, tracker]), jobFolderPath: "/tmp/job", secretReader: secretReader)
        let configuration = try JSONDecoder().decode(JobJSONValue.self, from: configurationData)
        #expect(configuration == .object(["mcpServers": .object([
            notes.attachment.serverName: .object([
                "type": .string("stdio"),
                "command": .string("/usr/bin/python3"),
                "args": .array([.string("/tmp/canary_mcp.py"), .string("stdio")]),
                "env": .object(["CANARY_NAME": .string("canary"), "CANARY_TOKEN": .string("SECRET-NOTES")]),
            ]),
            tracker.attachment.serverName: .object([
                "type": .string("stdio"),
                "command": .string("/usr/bin/python3"),
                "args": .array([.string("/tmp/canary_mcp.py"), .string("stdio")]),
                "env": .object(["TRACKER_TOKEN": .string("SECRET-TRACKER")]),
            ]),
        ])]))

        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now, attachedConnectors: [notes.attachment, tracker.attachment])
        let encodedRecord = String(decoding: try JSONEncoder().encode(jobRecord), as: UTF8.self)
        #expect(!encodedRecord.contains("SECRET-"))
        // Only the id and name: no command, argument or variable to go stale.
        #expect(!encodedRecord.contains("canary_mcp.py") && !encodedRecord.contains("TRACKER_TOKEN"))
        #expect(try JSONDecoder().decode(JobRecord.self, from: Data(encodedRecord.utf8)).attachedConnectors == [notes.attachment, tracker.attachment])
    }

    @Test func secretThatCantBeReadOrUsedFailsTheConfiguration() async {
        let connector = Self.makeConnector()
        await #expect(throws: ClaudeJobMCPConfigurationError.secretUnreadable(displayName: "Canary Notes", variableName: "CANARY_TOKEN", readError: .notFound)) {
            try await ClaudeJobMCPConfiguration.configurationData(for: Self.turnConnectors([connector]), jobFolderPath: "/tmp/job", secretReader: FakeConnectorSecretReader())
        }
        let expandingSecretReader = FakeConnectorSecretReader(secretValuesByKey: [.init(connectorID: connector.id, variableName: "CANARY_TOKEN"): "abc${PATH}"])
        await #expect(throws: ClaudeJobMCPConfigurationError.secretUnusable(displayName: "Canary Notes", variableName: "CANARY_TOKEN", problem: .containsVariableExpansion)) {
            try await ClaudeJobMCPConfiguration.configurationData(for: Self.turnConnectors([connector]), jobFolderPath: "/tmp/job", secretReader: expandingSecretReader)
        }
    }

    // A record can't carry connectors at a level that can't ask.
    @Test func recordWithConnectorsAtALevelThatCantAskDoesNotDecode() throws {
        let jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now, attachedConnectors: [Self.makeConnector().attachment])
        let editedRecordText = String(decoding: try JSONEncoder().encode(jobRecord), as: UTF8.self)
            .replacingOccurrences(of: #""autonomyLevel":"askEachTime""#, with: #""autonomyLevel":"denyAndCarryOn""#)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(JobRecord.self, from: Data(editedRecordText.utf8))
        }
    }

    // FINDINGS M2 §13–§16: no `--safe-mode` (it drops `--mcp-config`), the config from fd 3,
    // and the resource tools disallowed; plain jobs keep the full lockdown.
    @Test func connectorJobsDropSafeModeAndReadTheConfigurationFromFileDescriptor3() throws {
        let connector = Self.makeConnector()
        let connectorJob = JobRecord(id: JobID(uuid: UUID()), title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: .askEachTime, createdAt: .now, attachedConnectors: [connector.attachment])
        let plainJob = JobRecord(id: JobID(uuid: UUID()), title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: .askEachTime, createdAt: .now)
        let sessionChoice = ClaudeJobSessionChoice.startNewSession(sessionID: "s")

        let connectorArguments = ClaudeJobLaunchArguments.arguments(for: connectorJob, sessionChoice: sessionChoice, turnConnectors: connectorJob.attachedConnectors)
        #expect(!connectorArguments.contains("--safe-mode"))
        #expect(connectorArguments.contains("--restricted") && connectorArguments.contains("--strict-mcp-config") && connectorArguments.contains("--disable-slash-commands"))
        let mcpConfigurationIndex = try #require(connectorArguments.firstIndex(of: "--mcp-config"))
        #expect(connectorArguments[mcpConfigurationIndex + 1] == "/dev/fd/3")
        #expect(connectorArguments[mcpConfigurationIndex + 2] == "--disallowedTools")
        #expect(connectorArguments[mcpConfigurationIndex + 3] == "ListMcpResourcesTool,ReadMcpResourceTool")
        #expect(connectorArguments[mcpConfigurationIndex + 4].hasPrefix("--"))
        let systemPrompt = try #require(connectorArguments.firstIndex(of: "--append-system-prompt").map { connectorArguments[$0 + 1] })
        #expect(systemPrompt.contains("- Canary Notes: tools named \(connector.attachment.toolNamePrefix)…"))

        // A connector job whose connectors were all removed runs like a plain job.
        #expect(ClaudeJobLaunchArguments.arguments(for: connectorJob, sessionChoice: sessionChoice, turnConnectors: []).contains("--safe-mode"))

        let plainArguments = ClaudeJobLaunchArguments.arguments(for: plainJob, sessionChoice: sessionChoice, turnConnectors: [])
        #expect(plainArguments.contains("--safe-mode"))
        #expect(!plainArguments.contains("--mcp-config") && !plainArguments.contains("--disallowedTools"))

        let workspace = JobWorkspace(folderURL: URL(fileURLWithPath: "/tmp/job", isDirectory: true))
        let inheritedEnvironment = ["PATH": "/usr/bin", "HOME": "/Users/someone", "USER": "someone"]
        #expect(try ClaudeJobLaunchArguments.environment(inheritingFrom: inheritedEnvironment, workspace: workspace, hasConnectors: true)["MCP_TIMEOUT"] == "5000")
        #expect(try ClaudeJobLaunchArguments.environment(inheritingFrom: inheritedEnvironment, workspace: workspace, hasConnectors: false)["MCP_TIMEOUT"] == nil)
    }

    @Test func cacheFolderNameReplacesEveryNonAlphanumericCodeUnit() {
        #expect(ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: "/Users/x/.bc-loop") == "-Users-x--bc-loop")
        #expect(ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: "/Users/x/OpenClicky Jobs/café-ab") == "-Users-x-OpenClicky-Jobs-caf--ab")
    }

    // Only the job's own `mcp-logs-openclicky-*` go; nothing is followed through a link.
    @Test func logCleanupRemovesOnlyTheJobsConnectorLogsAndFollowsNoLink() throws {
        let fileManager = FileManager.default
        let homeURL = fileManager.temporaryDirectory.appending(path: "openclicky-mcp-logs-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: homeURL) }
        let cacheURL = homeURL.appending(path: "Library/Caches/claude-cli-nodejs", directoryHint: .isDirectory)
        let jobFolderPath = "/private/tmp/OpenClicky Jobs/notes-abcdefgh"
        let jobCacheURL = cacheURL.appending(path: ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: jobFolderPath), directoryHint: .isDirectory)
        let otherJobCacheURL = cacheURL.appending(path: ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: "/private/tmp/other"), directoryHint: .isDirectory)
        let outsideURL = homeURL.appending(path: "outside", directoryHint: .isDirectory)
        for folderURL in [jobCacheURL.appending(path: "mcp-logs-openclicky-notes-a"), jobCacheURL.appending(path: "mcp-logs-users-own"), otherJobCacheURL.appending(path: "mcp-logs-openclicky-notes-b"), outsideURL] {
            try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try Data("token".utf8).write(to: folderURL.appending(path: "log.jsonl"))
        }
        // A link inside a log folder is removed as a link; its target stays.
        try fileManager.createSymbolicLink(at: jobCacheURL.appending(path: "mcp-logs-openclicky-notes-a/escape"), withDestinationURL: outsideURL)

        let outcome = ClaudeJobMCPLogCleanup.removeLogFolders(ofWorkingDirectoryPath: jobFolderPath, homeFolderPath: homeURL.path)
        #expect(outcome == .init(removedLogFolderNames: ["mcp-logs-openclicky-notes-a"], isCacheFolderPresent: true, failures: []))
        #expect(!fileManager.fileExists(atPath: jobCacheURL.appending(path: "mcp-logs-openclicky-notes-a").path))
        #expect(fileManager.fileExists(atPath: jobCacheURL.appending(path: "mcp-logs-users-own/log.jsonl").path))
        #expect(fileManager.fileExists(atPath: otherJobCacheURL.appending(path: "mcp-logs-openclicky-notes-b/log.jsonl").path))
        #expect(fileManager.fileExists(atPath: outsideURL.appending(path: "log.jsonl").path))

        // The job's cache folder replaced by a link: refused, the target untouched.
        try fileManager.removeItem(at: jobCacheURL)
        try fileManager.createDirectory(at: outsideURL.appending(path: "mcp-logs-openclicky-x"), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: jobCacheURL, withDestinationURL: outsideURL)
        #expect(ClaudeJobMCPLogCleanup.removeLogFolders(ofWorkingDirectoryPath: jobFolderPath, homeFolderPath: homeURL.path).failures == [
            .notAFolder(path: homeURL.path + "/Library/Caches/claude-cli-nodejs/" + jobCacheURL.lastPathComponent),
        ])
        #expect(fileManager.fileExists(atPath: outsideURL.appending(path: "mcp-logs-openclicky-x").path))

        // No cache folder for the job: nothing to do, and the outcome says there was none.
        #expect(ClaudeJobMCPLogCleanup.removeLogFolders(ofWorkingDirectoryPath: "/private/tmp/never-ran", homeFolderPath: homeURL.path) == .init())
    }

    // One item that can't be removed doesn't stop the rest: every failure is reported.
    @Test func logCleanupCarriesOnPastAFailureAndReportsEach() throws {
        let fileManager = FileManager.default
        let homeURL = fileManager.temporaryDirectory.appending(path: "openclicky-mcp-logs-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: homeURL.path + "/locked")
            try? fileManager.removeItem(at: homeURL)
        }
        let jobFolderPath = "/private/tmp/OpenClicky Jobs/notes-abcdefgh"
        let jobCacheURL = homeURL.appending(path: "Library/Caches/claude-cli-nodejs/" + ClaudeJobMCPLogCleanup.cacheFolderName(forWorkingDirectoryPath: jobFolderPath), directoryHint: .isDirectory)
        let lockedLogFolderURL = jobCacheURL.appending(path: "mcp-logs-openclicky-a", directoryHint: .isDirectory)
        let otherLogFolderURL = jobCacheURL.appending(path: "mcp-logs-openclicky-b", directoryHint: .isDirectory)
        for folderURL in [lockedLogFolderURL, otherLogFolderURL] {
            try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try Data("token".utf8).write(to: folderURL.appending(path: "log.jsonl"))
        }
        // A folder that can't be listed (no read or search permission).
        try fileManager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedLogFolderURL.path)
        defer { try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedLogFolderURL.path) }

        let outcome = ClaudeJobMCPLogCleanup.removeLogFolders(ofWorkingDirectoryPath: jobFolderPath, homeFolderPath: homeURL.path)
        #expect(outcome.removedLogFolderNames == ["mcp-logs-openclicky-b"])
        #expect(outcome.failures.count == 1)
        #expect(!fileManager.fileExists(atPath: otherLogFolderURL.path))
    }

    static func turnConnectors(_ connectors: [JobConnector]) -> [JobTurnConnector] {
        connectors.map { JobTurnConnector(attachment: $0.attachment, definition: $0) }
    }

    // The save rules Settings uses: trimmed, valid, and a name no other connector has,
    // ignoring case.
    @Test func savingTrimsAndRefusesANameTakenIgnoringCase() throws {
        let saved = Self.makeConnector(displayName: "Notes")
        let prepared = try JobConnector.preparedForSaving(id: JobConnectorID(uuid: UUID()), displayName: "  Tracker ", executablePath: " /usr/bin/python3 ", arguments: [" a "], environmentVariables: [.init(name: " TOKEN ", value: .plain(" v "))], otherSavedConnectors: [saved])
        #expect(prepared.displayName == "Tracker" && prepared.executablePath == "/usr/bin/python3")
        #expect(prepared.arguments == [" a "] && prepared.environmentVariables == [.init(name: "TOKEN", value: .plain(" v "))])
        #expect(throws: JobConnectorProblem.displayNameTaken(displayName: "NOTES")) {
            try JobConnector.preparedForSaving(id: JobConnectorID(uuid: UUID()), displayName: "NOTES", executablePath: "/bin/cat", arguments: [], environmentVariables: [], otherSavedConnectors: [saved])
        }
        // Editing a connector may keep its own name.
        #expect(try JobConnector.preparedForSaving(id: saved.id, displayName: "notes", executablePath: "/bin/cat", arguments: [], environmentVariables: [], otherSavedConnectors: [saved]).displayName == "notes")
        #expect(throws: JobConnectorProblem.executablePathNotAbsolute) {
            try JobConnector.preparedForSaving(id: JobConnectorID(uuid: UUID()), displayName: "Other", executablePath: "npx", arguments: [], environmentVariables: [], otherSavedConnectors: [])
        }
    }

    // A new job's list leaves out what breaks a rule, and a repeated id or name, keeping the rest.
    @Test func newJobsLeaveOutUnusableConnectorsAndKeepTheRest() {
        let notes = Self.makeConnector(displayName: "Notes")
        let relativeCommand = JobConnector(id: JobConnectorID(uuid: UUID()), displayName: "Relative", executablePath: "npx", arguments: [], environmentVariables: [])
        let sameName = Self.makeConnector(displayName: "notes")
        let (usable, leftOut) = JobConnector.usableForOneJob([notes, relativeCommand, sameName, notes])
        #expect(usable == [notes])
        #expect(leftOut.map(\.problem) == [.executablePathNotAbsolute, .displayNameTaken(displayName: "notes"), .connectorAttachedTwice(displayName: "Notes")])
    }

    // A secret left empty keeps the saved one only under the same name.
    @Test func aSecretNeedsAValueUnlessOneIsSavedUnderItsName() throws {
        let saved = Self.makeConnector(environmentVariables: [.init(name: "TOKEN", value: .keychainSecret)])
        let edited = Self.makeConnector(environmentVariables: [.init(name: "TOKEN", value: .keychainSecret), .init(name: "OTHER", value: .keychainSecret)])
        #expect(throws: JobConnectorProblem.secretValueMissing(variableName: "OTHER")) {
            try edited.validateSecretsForSaving(typedSecretVariableNames: [], previouslySavedConnector: saved)
        }
        try edited.validateSecretsForSaving(typedSecretVariableNames: ["OTHER"], previouslySavedConnector: saved)
        // A new connector has nothing saved: every secret needs typing.
        #expect(throws: JobConnectorProblem.secretValueMissing(variableName: "TOKEN")) {
            try saved.validateSecretsForSaving(typedSecretVariableNames: [], previouslySavedConnector: nil)
        }
        #expect(edited.secretVariableNames == ["TOKEN", "OTHER"])
    }
}
