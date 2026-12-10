import Foundation
import Testing
@testable import OpenClickyCore

// The connector init check and approvals against the inits and requests recorded in M2
// stage 0 (Fixtures/Jobs, FINDINGS M2). The probes named their servers by hand
// (`openclicky-canary`), so each recorded name is replaced with the server name of a
// connector made for the test before decoding.
struct ConnectorFixtureTests {
    private func receivedLines(in fixtureFileName: String) throws -> [String] {
        try FixtureTranscript.load("Jobs/\(fixtureFileName)").compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            return line
        }
    }

    private func initialization(in fixtureFileName: String, renamingServers serverNamesByRecordedName: [String: String] = [:]) throws -> ClaudeJobSystemInitialization {
        for line in try receivedLines(in: fixtureFileName) {
            let renamedLine = serverNamesByRecordedName.reduce(line) { partialLine, renaming in
                partialLine.replacingOccurrences(of: "\"\(renaming.key)\"", with: "\"\(renaming.value)\"")
                    .replacingOccurrences(of: "mcp__\(renaming.key)__", with: "mcp__\(renaming.value)__")
            }
            if case .systemInitialization(let systemInitialization) = try ClaudeJobStreamEvent.decode(line: renamedLine) {
                return systemInitialization
            }
        }
        throw FixtureMissingInitialization()
    }

    private struct FixtureMissingInitialization: Error {}

    @Test func attachedConnectedServerPasses() throws {
        let connector = JobConnectorTests.makeConnector()
        let systemInitialization = try initialization(in: "claude-mcp-config-dev-fd-socketpair.transcript", renamingServers: ["openclicky-fd3-socketpair": connector.attachment.serverName])
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [connector.attachment])
        #expect(check.lockdownViolations.isEmpty)
        #expect(check.connectorsNotStarted.isEmpty)
        #expect(systemInitialization.toolNames.filter { ClaudeJobConnectorInitializationCheck.isAttachedConnectorTool($0, attachedConnectors: [connector.attachment]) }.count == 4)
    }

    // A server that never answered is `failed` (FINDINGS M2 §22): the job fails naming it.
    @Test func failedServerIsAConnectorProblem() throws {
        let hanging = JobConnectorTests.makeConnector(displayName: "Hanging")
        let working = JobConnectorTests.makeConnector(displayName: "Working")
        let systemInitialization = try initialization(in: "claude-mcp-hanging-server-mcp-timeout-5000.transcript", renamingServers: ["openclicky-hang": hanging.attachment.serverName, "openclicky-ok": working.attachment.serverName])
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [hanging.attachment, working.attachment])
        #expect(check.lockdownViolations.isEmpty)
        #expect(check.connectorsNotStarted == [.didNotStart(connectorName: "Hanging", reason: "failed")])
    }

    // The CLI drops an entry it can't use without a word (FINDINGS M2 §23): missing.
    @Test func missingServerIsAConnectorProblem() throws {
        let connector = JobConnectorTests.makeConnector()
        let systemInitialization = try initialization(in: "claude-mcp-config-oauth-false-entry-dropped.transcript")
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [connector.attachment])
        #expect(check.connectorsNotStarted == [.didNotStart(connectorName: "Canary Notes", reason: "Claude Code didn't list it")])
    }

    // An unattached server breaks the lockdown, in a plain job or a connector job.
    @Test func unattachedServerBreaksTheLockdown() throws {
        let systemInitialization = try initialization(in: "claude-mcp-config-dev-fd-socketpair.transcript")
        #expect(ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: []).lockdownViolations == ["MCP servers that weren't attached: openclicky-fd3-socketpair"])
        let otherConnector = JobConnectorTests.makeConnector()
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [otherConnector.attachment])
        #expect(check.lockdownViolations == ["MCP servers that weren't attached: openclicky-fd3-socketpair"])
        #expect(check.connectorsNotStarted == [.didNotStart(connectorName: "Canary Notes", reason: "Claude Code didn't list it")])
    }

    // The resource tools never ask (FINDINGS M2 §16): listed, they break the lockdown.
    @Test func resourceToolsBreakTheLockdown() throws {
        let connector = JobConnectorTests.makeConnector()
        let systemInitialization = try initialization(in: "claude-mcp-tools-flag-resource-tools-named.transcript", renamingServers: ["openclicky-canary": connector.attachment.serverName])
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [connector.attachment])
        #expect(check.lockdownViolations == ["MCP resource tools, which read connector data without asking: ListMcpResourcesTool, ReadMcpResourceTool"])
    }

    // Connector jobs run without `--safe-mode`, so only builtin plugins are allowed there.
    @Test func nonBuiltinPluginBreaksTheLockdownOfConnectorJobsOnly() throws {
        let systemInitialization = try initialization(in: "claude-mcp-plugin-dir-with-disable-slash-commands.transcript")
        let pluginViolations = { (attachedConnectors: [JobAttachedConnector]) in
            ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: attachedConnectors)
                .lockdownViolations.filter { $0.hasPrefix("plugins") }
        }
        #expect(pluginViolations([JobConnectorTests.makeConnector().attachment]).count == 1)
        #expect(pluginViolations([]).isEmpty)
    }

    // Every MCP call asks (FINDINGS M2 §16); the card names the connector as Settings now
    // does (renamed since the job started: the server name stays the record's) and the
    // tool, never the server's own words.
    @Test func connectorToolRequestsNameTheConnectorAndTool() throws {
        let connector = JobConnectorTests.makeConnector(displayName: "My Notes")
        let renamedDefinition = JobConnector(id: connector.id, displayName: "Work Notes", executablePath: connector.executablePath, arguments: connector.arguments, environmentVariables: connector.environmentVariables)
        let turnConnectors = [JobTurnConnector(attachment: connector.attachment, definition: renamedDefinition)]
        let approvalRequests = try receivedLines(in: "claude-mcp-every-call-asks-resource-tools-dont.transcript").compactMap { line -> JobApprovalRequest? in
            let renamedLine = line.replacingOccurrences(of: "mcp__openclicky-canary__", with: "mcp__\(connector.attachment.serverName)__")
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = try ClaudeJobStreamEvent.decode(line: renamedLine) else { return nil }
            return canUseToolRequest.approvalRequest(turnConnectors: turnConnectors)
        }
        try #require(!approvalRequests.isEmpty)
        for approvalRequest in approvalRequests {
            guard case .connectorTool(let connectorName, let toolName) = approvalRequest.target else {
                Issue.record("Expected a connector tool target, got \(approvalRequest.target)")
                continue
            }
            #expect(connectorName == "Work Notes")
            #expect(approvalRequest.toolName == connector.attachment.toolNamePrefix + toolName)
            let cardText = JobApprovalCardText(approvalRequest: approvalRequest)
            #expect(cardText.targetLines == ["Connector: Work Notes", "Tool: \(toolName)"])
            #expect(cardText.toolConfigurationWriteNotice == nil)
        }
        // Without the connector (it isn't the job's), the tool stays unnamed.
        let unattachedRequest = try #require(receivedLines(in: "claude-mcp-every-call-asks-resource-tools-dont.transcript").lazy.compactMap { line -> JobApprovalRequest? in
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = try? ClaudeJobStreamEvent.decode(line: line) else { return nil }
            return canUseToolRequest.approvalRequest(turnConnectors: turnConnectors)
        }.first)
        #expect(unattachedRequest.target == .unspecified)
    }

    // Writes to `.mcp.json`, `.claude/…` and `.git/config` ask (FINDINGS M2 §19); the card
    // labels each as a tool-configuration write.
    @Test func toolConfigurationWritesAreLabelled() throws {
        let approvalRequests = try receivedLines(in: "claude-mcp-job-writes-config-files-ask.transcript").compactMap { line -> JobApprovalRequest? in
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = try ClaudeJobStreamEvent.decode(line: line) else { return nil }
            return canUseToolRequest.approvalRequest(turnConnectors: [])
        }
        try #require(!approvalRequests.isEmpty)
        for approvalRequest in approvalRequests {
            #expect(approvalRequest.decisionReasonType == "safetyCheck")
            #expect(JobApprovalCardText(approvalRequest: approvalRequest).toolConfigurationWriteNotice != nil, "\(approvalRequest.target)")
        }
        // Without the marker, the path is matched ignoring case, as the Mac's file system does.
        let unmarkedWrite = JobApprovalRequest(requestID: "r", toolName: "Write", displayName: "Write", inputSummary: "", toolInput: .null, target: .files(paths: ["/job/.Claude/Settings.json"]))
        #expect(JobApprovalCardText(approvalRequest: unmarkedWrite).toolConfigurationWriteNotice != nil)
        let ordinaryWrite = JobApprovalRequest(requestID: "r", toolName: "Write", displayName: "Write", inputSummary: "", toolInput: .null, target: .files(paths: ["/job/output/claude-notes.md"]))
        #expect(JobApprovalCardText(approvalRequest: ordinaryWrite).toolConfigurationWriteNotice == nil)
    }

    // Elicitation arrives as a control request jobs don't model, so it is refused
    // (FINDINGS M2 §23).
    @Test func elicitationIsAnUnsupportedRequest() throws {
        let elicitationRequests = try receivedLines(in: "claude-mcp-every-call-asks-resource-tools-dont.transcript").compactMap { line -> String? in
            guard case .controlRequest(.unsupported(_, let subtype)) = try ClaudeJobStreamEvent.decode(line: line) else { return nil }
            return subtype
        }
        #expect(elicitationRequests == ["elicitation"])
    }

    // One real turn launched with the shipped argv and configuration (FINDINGS M2 §30):
    // the connector connects, its one call asks, and the card names it.
    @Test func shippedLaunchConnectsAndAsksForTheCall() throws {
        let connector = JobConnectorTests.makeConnector(displayName: "Canary")
        let renaming = ["openclicky-canary-cbjmvce2": connector.attachment.serverName]
        let systemInitialization = try initialization(in: "claude-mcp-connector-job-shipped-argv.transcript", renamingServers: renaming)
        let check = ClaudeJobConnectorInitializationCheck(systemInitialization: systemInitialization, attachedConnectors: [connector.attachment])
        #expect(check.lockdownViolations.isEmpty)
        #expect(check.connectorsNotStarted.isEmpty)
        #expect(systemInitialization.toolNames.filter { !ClaudeJobConnectorInitializationCheck.isAttachedConnectorTool($0, attachedConnectors: [connector.attachment]) && !ClaudeJobConnectorInitializationCheck.isMCPTool($0) }.sorted()
            == ClaudeJobToolName.toolsExpectedAtInitialization(for: .askEachTime).map(\.rawValue).sorted())

        let approvalRequests = try receivedLines(in: "claude-mcp-connector-job-shipped-argv.transcript").compactMap { line -> JobApprovalRequest? in
            let renamedLine = line.replacingOccurrences(of: "openclicky-canary-cbjmvce2", with: connector.attachment.serverName)
            guard case .controlRequest(.canUseTool(let canUseToolRequest)) = try ClaudeJobStreamEvent.decode(line: renamedLine) else { return nil }
            return canUseToolRequest.approvalRequest(turnConnectors: JobConnectorTests.turnConnectors([connector]))
        }
        #expect(approvalRequests.map(\.target) == [.connectorTool(connectorName: "Canary", toolName: "list_items")])
    }

    // FINDINGS M2 §31, positive control: without `--restricted` the user's allow rules are
    // read and nothing asks, which is why connector jobs keep `--restricted`.
    @Test func withoutRestrictedUserAllowRulesSkipTheApproval() throws {
        let lines = try receivedLines(in: "claude-mcp-connector-job-user-settings-without-restricted.transcript")
        let events = try lines.map { try ClaudeJobStreamEvent.decode(line: $0) }
        #expect(!events.contains { if case .controlRequest(.canUseTool) = $0 { return true } else { return false } })
        #expect(lines.contains { $0.contains(#""name":"WebFetch","input""#) })
        #expect(lines.contains { $0.contains(#"__list_items","input""#) })
    }
}
