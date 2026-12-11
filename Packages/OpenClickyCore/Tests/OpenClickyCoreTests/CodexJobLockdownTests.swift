import Foundation
import Testing
@testable import OpenClickyCore

// The Codex job pieces checked against the stage-0 recordings (FINDINGS §34–38): the
// job flavour of the lockdown flags, the job activity check and the job wire types.
struct CodexJobLockdownTests {
    // Every job recording that ran with exactly the job flags (`codex-job-no-web-no-mcp`
    // also added a canary MCP server of its own).
    static let jobFixtureNamesWithTheJobArgv = [
        "codex-job-deny-never-plan-and-output",
        "codex-job-dotcodex-write-refused",
        "codex-job-hidden-command-check",
        "codex-job-hidden-command-rollout",
        "codex-job-interrupt-mid-command",
        "codex-job-project-config-process1",
        "codex-job-project-config-process2",
        "codex-job-sandbox-tcc-surfaces",
    ]

    // Recorded later, with other shell environment flags (FINDINGS §41).
    static let jobFixtureNamesWithOtherShellEnvironmentFlags = [
        "codex-job-command-environment",
        "codex-job-command-environment-without-override",
        "codex-job-skill-read",
        "codex-job-command-environment-with-user-filters",
        "codex-job-sigterm-app-server-mid-command",
        "codex-job-sigkill-app-server-mid-command",
    ]

    static let allJobTranscriptFileNames = (jobFixtureNamesWithTheJobArgv + ["codex-job-no-web-no-mcp"] + jobFixtureNamesWithOtherShellEnvironmentFlags).map { "Jobs/\($0).transcript" }

    // The scrubbed job folder of every job recording.
    private let recordedJobFolderPath = "/private/tmp/openclicky-fixture/job"

    private var jobPolicy: CodexActivityPolicy {
        .job(expectedSettings: CodexJobThreadSettings(jobFolderPath: recordedJobFolderPath))
    }

    // A job check that knows the recorded thread ("t" in the lines below).
    private func jobCheck() -> CodexActivityCheck {
        var activityCheck = CodexActivityCheck(policy: jobPolicy)
        activityCheck.threadStarted(codexThreadID: "t")
        return activityCheck
    }

    private func forbiddenActivity(in line: String, checkedBy activityCheck: CodexActivityCheck) throws -> CodexForbiddenActivity? {
        guard case .notification(let notification, let scope) = try CodexIncomingMessage.decode(line: line) else {
            throw CocoaError(.coderInvalidValue)
        }
        return activityCheck.forbiddenActivity(in: notification, scope: scope)
    }

    // MARK: - Lockdown flags

    // The job flags must be exactly what the stage-0 spikes ran (and measured as
    // confining), plus the shell environment overrides added after them (FINDINGS §41).
    @Test(arguments: jobFixtureNamesWithTheJobArgv)
    func jobArgumentsAreTheRecordedOnesPlusTheShellEnvironmentOverrides(fixtureName: String) throws {
        let recordedArgv = try JSONDecoder().decode([String].self, from: Data(contentsOf: FixtureTranscript.fixtureURL("Jobs/\(fixtureName).argv.json")))
        #expect(recordedArgv[1] == "app-server")
        let recordedLockdownArguments = Array(recordedArgv.dropFirst(2))
        let disabledServerSuffix = "=" + CodexLockdownArguments.disabledMCPServerTable
        let recordedMCPServerNames = recordedLockdownArguments.compactMap { argument -> String? in
            guard argument.hasPrefix("mcp_servers."), argument.hasSuffix(disabledServerSuffix) else { return nil }
            return String(argument.dropFirst("mcp_servers.".count).dropLast(disabledServerSuffix.count))
        }

        let jobLockdownArguments = try CodexLockdownArguments.arguments(for: .job, disablingMCPServersNamed: recordedMCPServerNames)
        var jobLockdownArgumentsAsRecorded = jobLockdownArguments
        for shellEnvironmentOverride in CodexLockdownArguments.jobShellEnvironmentPolicyOverrides {
            let overrideIndex = try #require(jobLockdownArgumentsAsRecorded.firstIndex(of: shellEnvironmentOverride))
            #expect(jobLockdownArgumentsAsRecorded[overrideIndex - 1] == "-c")
            jobLockdownArgumentsAsRecorded.removeSubrange((overrideIndex - 1)...overrideIndex)
        }
        #expect(jobLockdownArgumentsAsRecorded == recordedLockdownArguments)
    }

    // The environment recording ran with exactly today's job flags; its commands saw the
    // job's own variables, never the user config's `set` ones, which the control run
    // without the overrides did see (FINDINGS §41).
    @Test func commandsSeeOnlyTheJobsVariablesUnderTheShellEnvironmentOverrides() throws {
        let recordedArgv = try JSONDecoder().decode([String].self, from: Data(contentsOf: FixtureTranscript.fixtureURL("Jobs/codex-job-command-environment.argv.json")))
        // The same `-c` values; the recorder put the overrides in another order, which
        // doesn't matter as no two set the same key.
        let recordedLockdownArguments = Array(recordedArgv.dropFirst(2))
        let jobLockdownArguments = try CodexLockdownArguments.arguments(for: .job, disablingMCPServersNamed: [])
        #expect(recordedLockdownArguments.sorted() == jobLockdownArguments.sorted())

        let withOverrides = try commandOutputs(in: "Jobs/codex-job-command-environment.transcript")
        let withoutOverrides = try commandOutputs(in: "Jobs/codex-job-command-environment-without-override.transcript")
        #expect(withoutOverrides.contains("OPENCLICKY_FIXTURE_SET_TOKEN="))
        #expect(!withOverrides.contains("OPENCLICKY_FIXTURE_SET_TOKEN=") && !withOverrides.contains("OPENCLICKY_FIXTURE_SET_PLAIN="))
        #expect(withOverrides.contains("TMPDIR=/private/tmp/openclicky-fixture/job/tmp"))

        // The user's config also has `filters` (including OPENCLICKY_*): app-server still
        // starts, and the `set` variables still don't reach a command (FINDINGS §41).
        let withUserFilters = try commandOutputs(in: "Jobs/codex-job-command-environment-with-user-filters.transcript")
        #expect(withUserFilters.contains("TMPDIR=/private/tmp/openclicky-fixture/job/tmp"))
        #expect(!withUserFilters.contains("OPENCLICKY_FIXTURE_SET_TOKEN=") && !withUserFilters.contains("OPENCLICKY_FIXTURE_SET_PLAIN="))
    }

    private func commandOutputs(in fixtureFileName: String) throws -> String {
        try FixtureTranscript.load(fixtureFileName).compactMap { entry -> String? in
            guard case .received(let line) = entry, line.contains("\"method\":\"item/completed\""), line.contains("\"type\":\"commandExecution\"") else { return nil }
            let item = try #require((try CodexFixtures.jsonObject(line)["params"] as? NSDictionary)?["item"] as? NSDictionary)
            return item["aggregatedOutput"] as? String
        }.joined(separator: "\n")
    }

    @Test func jobFlagsKeepTheShellButNotTheChatsInstructionTrims() throws {
        let jobFlags = try CodexLockdownArguments.arguments(for: .job, disablingMCPServersNamed: [])
        let chatFlags = try CodexLockdownArguments.arguments(for: .chat, disablingMCPServersNamed: [])
        #expect(!jobFlags.contains("features.shell_tool=false") && chatFlags.contains("features.shell_tool=false"))
        #expect(jobFlags.contains("features.code_mode=false") && !chatFlags.contains("features.code_mode=false"))
        #expect(jobFlags.contains("include_permissions_instructions=true") && chatFlags.contains("include_permissions_instructions=false"))
        // What both share: no notify program, no web search, no project AGENTS.md.
        for sharedFlag in ["notify=[]", "web_search=\"disabled\"", "project_doc_max_bytes=0"] {
            #expect(jobFlags.contains(sharedFlag) && chatFlags.contains(sharedFlag))
        }
        for jobOnlyOverride in CodexLockdownArguments.jobOnlyOverrides {
            #expect(!chatFlags.contains(jobOnlyOverride))
        }
    }

    // MARK: - Recorded job turns

    @Test(arguments: allJobTranscriptFileNames)
    func everyRecordedJobLineDecodes(fixtureFileName: String) throws {
        for case .notification(let notification, _) in try CodexFixtures.receivedMessages(in: fixtureFileName) {
            switch notification {
            case .unreadableItemNotification(let method), .unreadableNotification(let method):
                Issue.record("\(method) didn't decode in \(fixtureFileName)")
            default:
                break
            }
        }
    }

    // Everything the recorded jobs did (commands, their output, plans, usage, the
    // settings after each turn/start) is allowed for a job.
    @Test(arguments: allJobTranscriptFileNames)
    func theJobPolicyAllowsEveryRecordedJobMessage(fixtureFileName: String) throws {
        var activityCheck = CodexActivityCheck(policy: jobPolicy)
        for incomingMessage in try CodexFixtures.receivedMessages(in: fixtureFileName) {
            switch incomingMessage {
            case .response(let response):
                if case .success(let resultLine) = response.outcome,
                   let threadStartResult = try? CodexResponse.decodeResult(CodexThreadStartResult.self, fromResultLine: resultLine) {
                    activityCheck.threadStarted(codexThreadID: threadStartResult.thread.id)
                }
            case .serverRequest(_, let method, _):
                Issue.record("A job recording holds a request (\(method)); approval policy never should send none")
            case .notification(let notification, let scope):
                #expect(activityCheck.forbiddenActivity(in: notification, scope: scope) == nil, "\(notification) in \(fixtureFileName)")
                if case .turnCompleted(let completedTurn) = notification {
                    #expect(activityCheck.firstForbiddenItemType(in: completedTurn) == nil)
                }
            }
        }
    }

    // The same recording under the chat policy stops at the first command, as chat did
    // before the check was split out.
    @Test func theChatPolicyStillForbidsTheRecordedCommands() throws {
        var activityCheck = CodexActivityCheck(policy: .chat)
        var forbiddenActivities: [CodexForbiddenActivity] = []
        for incomingMessage in try CodexFixtures.receivedMessages(in: "Jobs/codex-job-interrupt-mid-command.transcript") {
            if case .response(let response) = incomingMessage, case .success(let resultLine) = response.outcome,
               let threadStartResult = try? CodexResponse.decodeResult(CodexThreadStartResult.self, fromResultLine: resultLine) {
                activityCheck.threadStarted(codexThreadID: threadStartResult.thread.id)
            }
            if case .notification(let notification, let scope) = incomingMessage,
               let forbiddenActivity = activityCheck.forbiddenActivity(in: notification, scope: scope) {
                forbiddenActivities.append(forbiddenActivity)
            }
        }
        let firstForbiddenActivity = try #require(forbiddenActivities.first)
        #expect(firstForbiddenActivity.description == "Codex tried to use a tool (commandExecution), which OpenClicky doesn't allow, so the request was stopped")
    }

    @Test func recordedPlanAndUsageDecode() throws {
        let fixtureNotifications = try CodexFixtures.receivedMessages(in: "Jobs/codex-job-deny-never-plan-and-output.transcript").compactMap { message -> CodexServerNotification? in
            guard case .notification(let notification, _) = message else { return nil }
            return notification
        }
        let planUpdates = fixtureNotifications.compactMap { notification -> CodexTurnPlanUpdate? in
            guard case .turnPlanUpdated(let planUpdate) = notification else { return nil }
            return planUpdate
        }
        let firstPlanUpdate = try #require(planUpdates.first)
        #expect(firstPlanUpdate.plan.map(\.status) == [.inProgress, .pending, .pending])
        #expect(firstPlanUpdate.plan.first?.step == "Write done to output/a.txt")
        #expect(planUpdates.last?.plan.first?.status == .completed)

        let usageUpdates = fixtureNotifications.compactMap { notification -> CodexThreadTokenUsageUpdate? in
            guard case .threadTokenUsageUpdated(let usageUpdate) = notification else { return nil }
            return usageUpdate
        }
        let firstUsageUpdate = try #require(usageUpdates.first)
        #expect(firstUsageUpdate.tokenUsage.total.totalTokens == 11441)
        #expect(firstUsageUpdate.tokenUsage.last.inputTokens == 11378)
        // `total` adds up across the thread, so it never shrinks.
        let totals = usageUpdates.map(\.tokenUsage.total.totalTokens)
        #expect(totals == totals.sorted())

        let settingsUpdates = fixtureNotifications.compactMap { notification -> CodexThreadSettings? in
            guard case .threadSettingsUpdated(let threadSettings) = notification else { return nil }
            return threadSettings
        }
        #expect(!settingsUpdates.isEmpty)
        #expect(settingsUpdates.allSatisfy { CodexJobThreadSettings(jobFolderPath: recordedJobFolderPath).isKept(by: $0) })
    }

    // MARK: - Settings changes (Revision 1 item 7)

    private func settingsLine(
        cwd: String = "/private/tmp/openclicky-fixture/job",
        approvalPolicy: String = #""never""#,
        approvalsReviewer: String = #""user""#,
        activePermissionProfile: String = "null",
        sandboxPolicy: String
    ) -> String {
        #"{"method":"thread/settings/updated","params":{"threadId":"t","threadSettings":{"cwd":""# + cwd + #"","approvalPolicy":"# + approvalPolicy
            + #","approvalsReviewer":"# + approvalsReviewer + #","sandboxPolicy":"# + sandboxPolicy
            + #","activePermissionProfile":"# + activePermissionProfile + #","model":"m"}}}"#
    }

    private let recordedSandboxPolicy = #"{"type":"workspaceWrite","writableRoots":[],"networkAccess":false,"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}"#

    @Test func settingsThatKeepTheJobsSandboxAreAllowed() throws {
        #expect(try forbiddenActivity(in: settingsLine(sandboxPolicy: recordedSandboxPolicy), checkedBy: jobCheck()) == nil)
        let jobFolderAsRoot = #"{"type":"workspaceWrite","writableRoots":["/private/tmp/openclicky-fixture/job"],"networkAccess":false,"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}"#
        #expect(try forbiddenActivity(in: settingsLine(sandboxPolicy: jobFolderAsRoot), checkedBy: jobCheck()) == nil)
    }

    @Test(arguments: [
        // Network for commands.
        #"{"type":"workspaceWrite","writableRoots":[],"networkAccess":true,"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}"#,
        // A writable root outside the job folder.
        #"{"type":"workspaceWrite","writableRoots":["/Users/someone"],"networkAccess":false,"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}"#,
        // /tmp writable again, whether said or left out (Codex's default is false).
        #"{"type":"workspaceWrite","writableRoots":[],"networkAccess":false,"excludeTmpdirEnvVar":true,"excludeSlashTmp":false}"#,
        #"{"type":"workspaceWrite","writableRoots":[],"networkAccess":false,"excludeTmpdirEnvVar":true}"#,
        // No sandbox at all.
        #"{"type":"dangerFullAccess"}"#,
        // Read-only isn't looser, but it isn't what the job asked for either.
        #"{"type":"readOnly","networkAccess":false}"#,
    ])
    func aSandboxOtherThanTheOneSentStopsTheJob(sandboxPolicy: String) throws {
        let forbiddenActivity = try #require(try forbiddenActivity(in: settingsLine(sandboxPolicy: sandboxPolicy), checkedBy: jobCheck()))
        #expect(forbiddenActivity.description.hasSuffix("so the job was stopped"))
    }

    @Test(arguments: [
        (#""on-request""#, #""user""#),
        (#""never""#, #""auto_review""#),
        (#""never""#, "null"),
        // The granular form can't be read, which is as good as a change.
        (#"{"granular":{"sandbox_approval":false,"rules":false,"mcp_elicitations":false}}"#, #""user""#),
    ])
    func anotherApprovalPolicyOrReviewerStopsTheJob(approvalPolicy: String, approvalsReviewer: String) throws {
        let line = settingsLine(approvalPolicy: approvalPolicy, approvalsReviewer: approvalsReviewer, sandboxPolicy: recordedSandboxPolicy)
        #expect(try forbiddenActivity(in: line, checkedBy: jobCheck()) != nil)
    }

    // Regression: the job folder is writable only as the thread's cwd (Codex reports it
    // as no roots), so a cwd elsewhere passed the roots check and made that folder
    // writable instead.
    @Test func aCwdOtherThanTheJobFolderStopsTheJob() throws {
        let line = settingsLine(cwd: "/private/tmp/openclicky-fixture/outside", sandboxPolicy: recordedSandboxPolicy)
        #expect(try forbiddenActivity(in: line, checkedBy: jobCheck()) != nil)
    }

    // Codex reports the cwd with links resolved, so a job folder reached through a link
    // still matches.
    @Test func theCwdIsComparedWithLinksResolved() throws {
        let scratchFolderURL = FileManager.default.temporaryDirectory.appendingPathComponent("codex-cwd-\(UUID().uuidString)")
        let jobFolderURL = scratchFolderURL.appendingPathComponent("job")
        let linkURL = scratchFolderURL.appendingPathComponent("link-to-job")
        try FileManager.default.createDirectory(at: jobFolderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: jobFolderURL)
        let resolvedJobFolderPath = try #require(LinkResolvedPath.of(jobFolderURL.path))

        var activityCheck = CodexActivityCheck(policy: .job(expectedSettings: CodexJobThreadSettings(jobFolderPath: linkURL.path)))
        activityCheck.threadStarted(codexThreadID: "t")
        #expect(try forbiddenActivity(in: settingsLine(cwd: resolvedJobFolderPath, sandboxPolicy: recordedSandboxPolicy), checkedBy: activityCheck) == nil)
        #expect(try forbiddenActivity(in: settingsLine(cwd: scratchFolderURL.path, sandboxPolicy: recordedSandboxPolicy), checkedBy: activityCheck) != nil)
    }

    // A permission profile replaces the sandbox policy the job sent.
    @Test func aPermissionProfileStopsTheJob() throws {
        let line = settingsLine(activePermissionProfile: #""workspace""#, sandboxPolicy: recordedSandboxPolicy)
        #expect(try forbiddenActivity(in: line, checkedBy: jobCheck()) != nil)
    }

    // The chat sends no sandbox to keep to, and its behaviour is unchanged.
    @Test func theChatIgnoresSettingsChanges() throws {
        var chatCheck = CodexActivityCheck(policy: .chat)
        chatCheck.threadStarted(codexThreadID: "t")
        #expect(try forbiddenActivity(in: settingsLine(sandboxPolicy: #"{"type":"dangerFullAccess"}"#), checkedBy: chatCheck) == nil)
    }

    // MARK: - What a job may and may not do

    @Test(arguments: [
        #"{"method":"item/started","params":{"threadId":"t","turnId":"u","item":{"type":"fileChange","id":"f"}}}"#,
        #"{"method":"item/fileChange/outputDelta","params":{"threadId":"t","turnId":"u","delta":"x"}}"#,
        #"{"method":"item/completed","params":{"threadId":"t","turnId":"u","item":{"type":"contextCompaction","id":"c"}}}"#,
        #"{"method":"turn/diff/updated","params":{"threadId":"t","turnId":"u","diff":"+x"}}"#,
    ])
    func aJobMayEditFilesAndCompactItsThread(line: String) throws {
        #expect(try forbiddenActivity(in: line, checkedBy: jobCheck()) == nil)
    }

    @Test(arguments: [
        #"{"method":"item/started","params":{"threadId":"t","turnId":"u","item":{"type":"mcpToolCall","id":"m"}}}"#,
        #"{"method":"item/started","params":{"threadId":"t","turnId":"u","item":{"type":"webSearch","id":"w"}}}"#,
        #"{"method":"item/started","params":{"threadId":"t","turnId":"u","item":{"type":"collabAgentToolCall","id":"s"}}}"#,
        #"{"method":"item/autoApprovalReview/started","params":{"threadId":"t","turnId":"u"}}"#,
        #"{"method":"item/started","params":{"threadId":"t","turnId":"u","item":{}}}"#,
        #"{"method":"hook/started","params":{"threadId":"t","turnId":"u","run":{}}}"#,
        // A sub-agent's thread, even for an item a job may have.
        #"{"method":"item/started","params":{"threadId":"child","turnId":"v","item":{"type":"commandExecution","id":"c"}}}"#,
    ])
    func everythingElseStopsTheJob(line: String) throws {
        #expect(try forbiddenActivity(in: line, checkedBy: jobCheck()) != nil)
    }

    @Test func aJobsRequestsAreDeclinedAndStopIt() {
        let scope = CodexMessageScope(codexThreadID: "t", codexTurnID: "u")
        guard case .declineAndStop = jobCheck().verdict(onServerRequestMethod: "item/commandExecution/requestApproval", scope: scope) else {
            Issue.record("A job's approval request must stop the job")
            return
        }
        #expect(jobCheck().verdict(onServerRequestMethod: CodexActivityCheck.authTokenRefreshRequestMethod, scope: scope) == .declineOnly)
    }

    @Test func aCompletedTurnsItemsAreCheckedAgainstThePolicy() throws {
        let completedTurnLine = #"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"u","items":[{"type":"commandExecution","id":"c"},{"type":"mcpToolCall","id":"m"}],"status":"completed","error":null}}}"#
        guard case .notification(.turnCompleted(let completedTurn), _) = try CodexIncomingMessage.decode(line: completedTurnLine) else {
            throw CocoaError(.coderInvalidValue)
        }
        #expect(jobCheck().firstForbiddenItemType(in: completedTurn) == .other("mcpToolCall"))
        #expect(CodexActivityCheck(policy: .chat).firstForbiddenItemType(in: completedTurn) == .commandExecution)
    }

    // MARK: - Wire types

    // Guards against drift between what a job session will send and what Codex was
    // recorded accepting.
    @Test func jobRequestsMatchTheRecordedOnes() throws {
        let fixtureFileName = "Jobs/codex-job-deny-never-plan-and-output.transcript"
        let recordedThreadStartLine = try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .threadStart).first)
        let recordedThreadStartParameters = try #require(try CodexFixtures.jsonObject(recordedThreadStartLine)["params"] as? NSDictionary)
        let encodedThreadStart = CodexClientLine.jobThreadStartRequest(requestID: .number(2), jobThreadConfiguration: CodexJobThreadConfiguration(
            jobFolderPath: recordedJobFolderPath,
            developerInstructions: try #require(recordedThreadStartParameters["developerInstructions"] as? String),
            model: nil
        ))
        #expect(try CodexFixtures.jsonObject(encodedThreadStart)["params"] as? NSDictionary == recordedThreadStartParameters)

        let recordedTurnStartLine = try #require(try CodexFixtures.sentLines(in: fixtureFileName, method: .turnStart).first)
        let recordedTurnStartObject = try CodexFixtures.jsonObject(recordedTurnStartLine)
        let recordedTurnStartParameters = try #require((recordedTurnStartObject["params"] as? NSDictionary)?.mutableCopy() as? NSMutableDictionary)
        // The probe asked for low effort; jobs keep Codex's own (plan O6).
        recordedTurnStartParameters.removeObject(forKey: "effort")
        let recordedInput = try #require((recordedTurnStartParameters["input"] as? [NSDictionary])?.first)
        let encodedTurnStart = CodexClientLine.jobTurnStartRequest(requestID: .number(3), jobTurnConfiguration: CodexJobTurnConfiguration(
            codexThreadID: try #require(recordedTurnStartParameters["threadId"] as? String),
            jobFolderPath: recordedJobFolderPath,
            text: try #require(recordedInput["text"] as? String)
        ))
        // The output schema is `JobFinalMessageSchema`, exactly as the probes sent it.
        #expect(try CodexFixtures.jsonObject(encodedTurnStart)["params"] as? NSDictionary == recordedTurnStartParameters)
        #expect(try CodexFixtures.jsonObject(encodedTurnStart)["method"] as? String == recordedTurnStartObject["method"] as? String)
    }
}
