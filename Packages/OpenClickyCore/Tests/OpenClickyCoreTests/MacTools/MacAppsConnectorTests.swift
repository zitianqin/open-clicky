import Contacts
import Darwin
import EventKit
import Foundation
import Testing
@testable import OpenClickyCore

// The built-in Mac apps connector: its reserved id and name, the helper's command line,
// the job folder a turn adds, the init check that holds its tools to the enabled groups,
// and what the helper builds from its arguments. Nothing here touches the user's data.
struct MacAppsConnectorTests {
    private static let helperPath = "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools"

    @Test func definitionNamesTheEnabledGroupsInAFixedOrderAndNoJobFolder() throws {
        let connector = try #require(MacAppsConnector.definition(helperExecutablePath: Self.helperPath, enabledGroups: [.files, .calendar], grantedConsentFolderPaths: ["/Users/someone/Documents"]))
        #expect(connector.id == MacAppsConnector.connectorID)
        #expect(connector.displayName == "Mac apps")
        #expect(connector.environmentVariables.isEmpty)
        #expect(connector.arguments == ["--group", "calendar", "--group", "files", "--granted-folder", "/Users/someone/Documents"])
        try connector.validate()
        #expect(MacAppsConnector.definition(helperExecutablePath: Self.helperPath, enabledGroups: [], grantedConsentFolderPaths: []) == nil)
    }

    @Test func argumentsRoundTripAndTheParserIsStrict() throws {
        let helperArguments = MacAppsHelperArguments(enabledGroups: [.reminders, .contacts], jobFolderPath: "/Users/someone/OpenClicky Jobs/plan-abc", grantedConsentFolderPaths: ["/a", "/b"])
        #expect(try MacAppsHelperArguments.parse(helperArguments.commandLineArguments) == helperArguments)
        #expect(helperArguments.allowedToolNames == ["reminders_list", "reminders_create", "reminders_complete", "contacts_search"])

        let refusals: [([String], MacAppsHelperArgumentsError)] = [
            (["--group", "calendar"], .jobFolderMissing),
            (["--job-folder", "/j"], .noGroupEnabled),
            (["--group", "mail", "--job-folder", "/j"], .unknownGroup("mail")),
            (["--group", "files", "--group", "files", "--job-folder", "/j"], .groupNamedTwice("files")),
            (["--group", "files", "--job-folder", "/j", "--job-folder", "/k"], .jobFolderGivenTwice),
            (["--group", "files", "--job-folder", "relative"], .pathNotAbsolute("relative")),
            (["--group", "files", "--granted-folder", "Documents", "--job-folder", "/j"], .pathNotAbsolute("Documents")),
            (["--group", "files", "--verbose", "1", "--job-folder", "/j"], .unknownOption("--verbose")),
            (["--group", "files", "--job-folder"], .missingValue(option: "--job-folder")),
        ]
        for (commandLineArguments, expectedError) in refusals {
            #expect(throws: expectedError) { try MacAppsHelperArguments.parse(commandLineArguments) }
        }
    }

    // Settings can't save a connector with the reserved id, or one named like it.
    @Test func savingRefusesTheReservedIdAndName() {
        #expect(throws: JobConnectorProblem.reservedForMacApps) {
            try JobConnector.preparedForSaving(id: MacAppsConnector.connectorID, displayName: "Mine", executablePath: "/bin/echo", arguments: [], environmentVariables: [], otherSavedConnectors: [])
        }
        #expect(throws: JobConnectorProblem.displayNameTaken(displayName: "mac APPS")) {
            try JobConnector.preparedForSaving(id: JobConnectorID(uuid: UUID()), displayName: " mac APPS ", executablePath: "/bin/echo", arguments: [], environmentVariables: [], otherSavedConnectors: [])
        }
    }

    // Each turn adds its own job folder to the helper's command line; a definition that
    // isn't one `MacAppsConnector` makes doesn't start.
    @Test func configurationAddsTheJobFolderForTheMacAppsHelperOnly() async throws {
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: Self.helperPath, enabledGroups: [.contacts], grantedConsentFolderPaths: []))
        let plain = JobConnector(id: JobConnectorID(uuid: UUID()), displayName: "Plain", executablePath: "/bin/cat", arguments: ["--x"], environmentVariables: [])
        let configurationData = try await ClaudeJobMCPConfiguration.configurationData(for: JobConnectorTests.turnConnectors([macApps, plain]), jobFolderPath: "/Users/someone/OpenClicky Jobs/plan-abc", secretReader: FakeConnectorSecretReader())
        let servers = try JSONDecoder().decode(JobJSONValue.self, from: configurationData)["mcpServers"]
        #expect(servers?[macApps.attachment.serverName]?["args"] == .array(["--group", "contacts", "--job-folder", "/Users/someone/OpenClicky Jobs/plan-abc"].map(JobJSONValue.string)))
        #expect(servers?[macApps.attachment.serverName]?["env"] == .object([:]))
        #expect(servers?[plain.attachment.serverName]?["args"] == .array([.string("--x")]))

        let withJobFolderAlready = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: ["--group", "files", "--job-folder", "/elsewhere"], environmentVariables: [])
        let withVariable = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: ["--group", "files"], environmentVariables: [.init(name: "X", value: .plain("1"))])
        let withNoGroup = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: [], environmentVariables: [])
        for invalidDefinition in [withJobFolderAlready, withVariable, withNoGroup] {
            await #expect(throws: ClaudeJobMCPConfigurationError.self) {
                try await ClaudeJobMCPConfiguration.configurationData(for: JobConnectorTests.turnConnectors([invalidDefinition]), jobFolderPath: "/j", secretReader: FakeConnectorSecretReader())
            }
        }
    }

    // The turn's browser token is the one variable the helper may get, plain, in its own
    // server's env; any other variable, or a token that isn't one, stops the turn.
    @Test func theBrowserTurnTokenIsTheOnlyVariableTheHelperGets() async throws {
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: Self.helperPath, enabledGroups: [.contacts], grantedConsentFolderPaths: []))
        let turnToken = BrowserHelperTurnToken.generate()
        let withToken = MacAppsConnector.addingBrowserTurnToken(turnToken, to: macApps)
        let configurationData = try await ClaudeJobMCPConfiguration.configurationData(for: JobConnectorTests.turnConnectors([withToken]), jobFolderPath: "/j", secretReader: FakeConnectorSecretReader())
        let servers = try JSONDecoder().decode(JobJSONValue.self, from: configurationData)["mcpServers"]
        #expect(servers?[withToken.attachment.serverName]?["env"] == .object([BrowserHelperTurnToken.environmentVariableName: .string(turnToken)]))
        #expect(!configurationData.isEmpty && !withToken.arguments.contains(turnToken))

        let malformedToken = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: ["--group", "files"], environmentVariables: [.init(name: BrowserHelperTurnToken.environmentVariableName, value: .plain("not-a-token"))])
        let tokenAsSecret = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: ["--group", "files"], environmentVariables: [.init(name: BrowserHelperTurnToken.environmentVariableName, value: .keychainSecret)])
        let tokenAndAnother = JobConnector(id: MacAppsConnector.connectorID, displayName: "Mac apps", executablePath: Self.helperPath, arguments: ["--group", "files"], environmentVariables: withToken.environmentVariables + [.init(name: "X", value: .plain("1"))])
        for invalidDefinition in [malformedToken, tokenAsSecret, tokenAndAnother] {
            #expect(!MacAppsConnector.hasOnlyTurnEnvironment(invalidDefinition))
            await #expect(throws: ClaudeJobMCPConfigurationError.self) {
                try await ClaudeJobMCPConfiguration.configurationData(for: JobConnectorTests.turnConnectors([invalidDefinition]), jobFolderPath: "/j", secretReader: FakeConnectorSecretReader())
            }
        }
    }

    // A Mac apps server listing a tool of a group the turn didn't enable breaks the lockdown.
    @Test func initCheckHoldsTheMacAppsServerToItsEnabledGroups() throws {
        let macApps = try #require(MacAppsConnector.definition(helperExecutablePath: Self.helperPath, enabledGroups: [.calendar], grantedConsentFolderPaths: []))
        let serverName = macApps.attachment.serverName
        func initialization(listing toolNames: [String]) throws -> ClaudeJobSystemInitialization {
            let toolList = (["Read"] + toolNames.map { "mcp__\(serverName)__\($0)" }).map { "\"\($0)\"" }.joined(separator: ",")
            let line = #"{"type":"system","subtype":"init","cwd":"/j","tools":[\#(toolList)],"permissionMode":"acceptEdits","session_id":"s","mcp_servers":[{"name":"\#(serverName)","status":"connected"}],"skills":[],"slash_commands":[],"plugins":[],"additional_directories":[]}"#
            guard case .systemInitialization(let systemInitialization) = try ClaudeJobStreamEvent.decode(line: line) else {
                throw InitializationNotDecoded()
            }
            return systemInitialization
        }
        let turnConnectors = JobConnectorTests.turnConnectors([macApps])
        let enabledOnly = ClaudeJobConnectorInitializationCheck(systemInitialization: try initialization(listing: ["calendar_list_events", "calendar_create_event"]), turnConnectors: turnConnectors)
        #expect(enabledOnly.lockdownViolations.isEmpty)
        let withContacts = ClaudeJobConnectorInitializationCheck(systemInitialization: try initialization(listing: ["calendar_list_events", "contacts_search"]), turnConnectors: turnConnectors)
        #expect(withContacts.lockdownViolations == ["Mac apps tools that weren't turned on: contacts_search"])
    }

    private struct InitializationNotDecoded: Error {}

    // The helper builds only the enabled groups' tools and refuses a job folder that isn't
    // one job's folder inside the jobs folder. Making the backends touches no data.
    @Test func helperBuildsOnlyTheEnabledGroupsForAJobFolder() throws {
        let jobsFolderURL = URL(filePath: "/Users/someone/OpenClicky Jobs", directoryHint: .isDirectory)
        let toolbox = try MacAppsHelper.makeToolbox(commandLineArguments: ["--group", "reminders", "--group", "files", "--job-folder", "/Users/someone/OpenClicky Jobs/plan-abc"], jobsAgentFolderURL: jobsFolderURL, timeZone: .gmt)
        #expect(toolbox.toolDefinitions.map(\.name) == ["reminders_list", "reminders_create", "reminders_complete", "spotlight_search", "copy_file_into_job"])

        for outsidePath in ["/Users/someone/OpenClicky Jobs", "/Users/someone/OpenClicky Jobs/a/b", "/Users/someone/Documents/x", "/Users/someone/OpenClicky Jobs/../Documents"] {
            #expect(throws: MacAppsHelperStartError.self) {
                try MacAppsHelper.makeToolbox(commandLineArguments: ["--group", "files", "--job-folder", outsidePath], jobsAgentFolderURL: jobsFolderURL, timeZone: .gmt)
            }
        }
        #expect(throws: MacAppsHelperStartError.arguments(.noGroupEnabled)) {
            try MacAppsHelper.makeToolbox(commandLineArguments: ["--job-folder", "/Users/someone/OpenClicky Jobs/plan-abc"], jobsAgentFolderURL: jobsFolderURL, timeZone: .gmt)
        }
    }

    @Test func accessStatesFailClosed() {
        #expect(MacToolGroupAccess.state(fromEventKitStatus: .fullAccess) == .granted)
        #expect(MacToolGroupAccess.state(fromEventKitStatus: .writeOnly) == .denied)
        #expect(MacToolGroupAccess.state(fromEventKitStatus: .notDetermined) == .notAsked)
        #expect(MacToolGroupAccess.state(fromEventKitStatus: .restricted) == .restricted)
        #expect(MacToolGroupAccess.state(fromContactsStatus: .authorized) == .granted)
        #expect(MacToolGroupAccess.state(fromContactsStatus: .denied) == .denied)
        #expect(MacToolGroupAccess.state(fromContactsStatus: .notDetermined) == .notAsked)
        // Files needs no permission of its own.
        #expect(MacToolGroupAccess.currentState(of: .files) == nil)
    }

    // A folder whose listing works is granted; a refusal isn't; a missing folder fails.
    @Test func consentFolderListingOutcomes() throws {
        let readableFolderURL = FileManager.default.temporaryDirectory.appending(path: "openclicky-consent-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: readableFolderURL, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: readableFolderURL) }
        let missingFolderURL = readableFolderURL.appending(path: "missing", directoryHint: .isDirectory)
        let outcomes = ConsentProtectedFolders.readAccessFromUserClick(to: [readableFolderURL, missingFolderURL]).map(\.outcome)
        #expect(outcomes == [.granted, .failed(errorNumber: ENOENT)])
        #expect(ConsentProtectedFolders.outcome(forErrorNumber: EPERM) == .notGranted)
        #expect(ConsentProtectedFolders.outcome(forErrorNumber: EACCES) == .notGranted)
    }
}
