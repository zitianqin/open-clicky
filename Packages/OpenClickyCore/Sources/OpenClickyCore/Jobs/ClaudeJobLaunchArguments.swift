import Foundation

// The tools a Claude job's session has. Each is named in `--tools` one by one:
// `--tools default` brings subagents, skills, cron and worktree tools, and leaves the
// plan tools out (FINDINGS §1).
enum ClaudeJobToolName: String, CaseIterable, Sendable {
    // File work, confined to the job folder by `--restricted`; Glob and Grep refuse an
    // outside path too (FINDINGS §10).
    case read = "Read"
    case write = "Write"
    case edit = "Edit"
    case glob = "Glob"
    case grep = "Grep"
    // Research. Every call asks the user first (FINDINGS §10). WebFetch would be an
    // exfiltration path next to a shell, which is why there is no Bash (plan revision 6).
    // Left out under `denyAndCarryOn`; only WebSearch, pre-allowed, under
    // `searchWithoutAsking` (see `requestedTools(for:)`).
    case webFetch = "WebFetch"
    case webSearch = "WebSearch"
    // The plan the card shows.
    case taskCreate = "TaskCreate"
    case taskUpdate = "TaskUpdate"
    case taskList = "TaskList"
    // Not requested: the CLI adds it for `--json-schema`, and the model answers through it.
    case structuredOutput = "StructuredOutput"

    // The tools that ask the user on every call. Under `--restricted` plus `acceptEdits`
    // they are the only ones that ever ask: in-folder file work runs without asking and
    // anything outside the folder is refused outright (FINDINGS §10, §13).
    static let toolsThatAskOnEveryCall: [ClaudeJobToolName] = [.webFetch, .webSearch]

    // The tools named in `--tools` for a job at `autonomyLevel`. The one source of the
    // tool set per level: the launch arguments and the lockdown check both read it.
    // - askEachTime: every tool; web calls wait for the user's answer.
    // - denyAndCarryOn: without the tools that ask, so the job can't reach the web even
    //   if the CLI stopped honouring `--permission-prompts none` (which would otherwise
    //   be the only thing between a web call and the network).
    // - searchWithoutAsking: as denyAndCarryOn plus WebSearch, which is pre-allowed
    //   (`preAllowedTools(for:)`). WebFetch stays out: with it, a page could have the job
    //   put its folder's contents in an address; with search alone, the only thing that
    //   leaves the Mac is the queries (FINDINGS §28).
    static func requestedTools(for autonomyLevel: JobAutonomyLevel) -> [ClaudeJobToolName] {
        let requestableTools = allCases.filter { $0 != .structuredOutput }
        let toolsThatNeverAsk = requestableTools.filter { !toolsThatAskOnEveryCall.contains($0) }
        switch autonomyLevel {
        case .askEachTime:
            return requestableTools
        case .denyAndCarryOn:
            return toolsThatNeverAsk
        case .searchWithoutAsking:
            // In `allCases` order, so the list reads the same as the other levels'.
            return requestableTools.filter { toolsThatNeverAsk.contains($0) || preAllowedTools(for: autonomyLevel).contains($0) }
        }
    }

    // The tools that run without asking at `autonomyLevel` although they would otherwise
    // ask, passed as `--allowedTools`. Only `searchWithoutAsking` has any: the one
    // job-wide approval grant (AGENTS.md invariants). Each must also be requested.
    static func preAllowedTools(for autonomyLevel: JobAutonomyLevel) -> [ClaudeJobToolName] {
        switch autonomyLevel {
        case .askEachTime, .denyAndCarryOn:
            return []
        case .searchWithoutAsking:
            return [.webSearch]
        }
    }

    // What `system/init` must list for a job at `autonomyLevel`: the requested tools plus
    // StructuredOutput, which the CLI adds for `--json-schema`.
    static func toolsExpectedAtInitialization(for autonomyLevel: JobAutonomyLevel) -> [ClaudeJobToolName] {
        requestedTools(for: autonomyLevel) + [.structuredOutput]
    }
}

// The Claude Code session one turn's process runs in.
enum ClaudeJobSessionChoice: Sendable, Equatable {
    // No conversation is saved yet: a new session under an id made for this spawn
    // (`--session-id`). The record keeps the id only once the model has answered, so a
    // turn that ends sooner leaves nothing behind to resume (FINDINGS §11).
    case startNewSession(sessionID: String)
    // The record's established session (`--resume`).
    case resumeEstablishedSession(sessionID: String)

    // A new id for every spawn without an established session: an id whose turn ended
    // before the model answered can't be created again ("already in use", FINDINGS §11).
    // Lowercase, as Claude reports it back in `session_id`.
    static func forNextTurn(of jobRecord: JobRecord) -> ClaudeJobSessionChoice {
        guard let establishedClaudeSessionID = jobRecord.establishedClaudeSessionID else {
            return .startNewSession(sessionID: UUID().uuidString.lowercased())
        }
        return .resumeEstablishedSession(sessionID: establishedClaudeSessionID)
    }

    var sessionID: String {
        switch self {
        case .startNewSession(let sessionID), .resumeEstablishedSession(let sessionID):
            return sessionID
        }
    }
}

// How a job's `claude -p` process is launched: its arguments and its environment. Pure,
// so every flag can be tested without a CLI. Each flag below was measured on Claude Code
// 2.1.340 in stage 0 (Tests/OpenClickyCoreTests/Fixtures/Jobs/FINDINGS.md).
enum ClaudeJobLaunchArguments {
    // In-folder edits run without asking; `--restricted` refuses anything outside the
    // folder outright (FINDINGS §2). What is left (WebFetch, WebSearch) needs an answer on
    // every call, and no answer covers a later call; only `searchWithoutAsking`
    // pre-allows one tool (`ClaudeJobToolName.preAllowedTools(for:)`). The mode is the
    // same for every autonomy level; `system/init` must report it (`ClaudeJobSession`'s
    // lockdown check).
    static let permissionMode = "acceptEdits"

    // How the requests `permissionMode` leaves are answered, per autonomy level. These
    // flags and the tool list (`ClaudeJobToolName.requestedTools(for:)`) are all that
    // differ between levels.
    // - askEachTime: the hidden flag that routes them to the host as `can_use_tool`
    //   control requests, which the card asks the user about; `--permission-prompts host`
    //   alone sends nothing (FINDINGS §3).
    // - denyAndCarryOn: no approval surface, so the CLI denies each request at once, tells
    //   the model to carry on without it, and lists it in `result.permission_denials`
    //   (FINDINGS §3, §13). No stdio permission tool, so nothing reaches the host. Kept
    //   although the tools that ask are left out too: a second wall if a future CLI adds
    //   a tool that asks.
    // - searchWithoutAsking: `--allowedTools WebSearch`, so searches run unasked, then
    //   the same `--permission-prompts none` as denyAndCarryOn for anything else. Never
    //   stdio: nobody watches a routine run, so a request would leave it waiting on the
    //   user. Measured: WebSearch ran with no control request and no denial (FINDINGS §28).
    static func permissionPromptArguments(for autonomyLevel: JobAutonomyLevel) -> [String] {
        let preAllowedToolNames = ClaudeJobToolName.preAllowedTools(for: autonomyLevel).map(\.rawValue)
        let preAllowedToolArguments = preAllowedToolNames.isEmpty ? [] : ["--allowedTools", preAllowedToolNames.joined(separator: ",")]
        switch autonomyLevel {
        case .askEachTime:
            return ["--permission-prompt-tool", "stdio"]
        case .denyAndCarryOn, .searchWithoutAsking:
            return preAllowedToolArguments + ["--permission-prompts", "none"]
        }
    }

    // `--max-budget-usd` for a routine run that has a spend limit, else nothing. The CLI
    // checks it after each request to the model, so a turn can go over by one request,
    // and ends the turn with `ClaudeJobTurnResult.spendLimitReachedSubtype` (FINDINGS §29).
    // Passed on every turn of the run's job, and each turn is its own process with a
    // fresh budget (measured: a `--resume` isn't charged for the session's earlier turns,
    // FINDINGS §29), so the limit is per turn.
    static func spendLimitArguments(for jobRecord: JobRecord) -> [String] {
        guard let spendLimit = jobRecord.routineRun?.spendLimit else { return [] }
        return ["--max-budget-usd", spendLimit.commandLineValue]
    }

    // The turn's command line, in the session `sessionChoice` names, with the connectors
    // this turn starts (the record's, less any removed or switched off since). A turn with
    // none runs like a job that never had any, `--safe-mode` included.
    static func arguments(for jobRecord: JobRecord, sessionChoice: ClaudeJobSessionChoice, turnConnectors: [JobAttachedConnector]) -> [String] {
        let sessionArguments = switch sessionChoice {
        case .startNewSession(let sessionID):
            ["--session-id", sessionID]
        case .resumeEstablishedSession(let sessionID):
            ["--resume", sessionID]
        }
        // An empty model leaves the choice to the CLI's own default.
        let modelArguments = jobRecord.modelIdentifier.isEmpty ? [] : ["--model", jobRecord.modelIdentifier]
        let hasConnectors = !turnConnectors.isEmpty
        let lockdownArguments = hasConnectors ? ClaudeLockdownArguments.argumentsWithoutSafeMode : ClaudeLockdownArguments.arguments
        return lockdownArguments + [
            "--tools", ClaudeJobToolName.requestedTools(for: jobRecord.autonomyLevel).map(\.rawValue).joined(separator: ","),
            "--permission-mode", permissionMode,
        ] + permissionPromptArguments(for: jobRecord.autonomyLevel) + [
            // Passed again on every turn: it holds every turn and after a resume (FINDINGS §5).
            "--json-schema", JobFinalMessageSchema.json,
            "--append-system-prompt", jobInstructions(attachedSkills: jobRecord.attachedSkills, turnConnectors: turnConnectors),
        ] + connectorArguments(turnConnectors: turnConnectors) + sessionArguments + modelArguments + spendLimitArguments(for: jobRecord)
    }

    // For a job with connectors: the configuration read from fd 3 (`ClaudeJobMCPConfiguration`,
    // re-sent every turn) and the MCP resource tools taken away, since they read connector
    // data without asking (FINDINGS M2 §16). Both flags take several values, so each is
    // followed by another flag, never by a value of something else.
    static func connectorArguments(turnConnectors: [JobAttachedConnector]) -> [String] {
        guard !turnConnectors.isEmpty else { return [] }
        return [
            "--mcp-config", ClaudeJobMCPConfiguration.configurationPath,
            "--disallowedTools", ClaudeJobMCPConfiguration.resourceToolNames.joined(separator: ","),
        ]
    }

    // The job's environment (`JobProcessEnvironment`), plus the connectors' startup bound
    // when the turn starts any.
    static func environment(
        inheritingFrom resolvedEnvironment: [String: String],
        workspace: JobWorkspace,
        hasConnectors: Bool
    ) throws(JobProcessEnvironmentError) -> [String: String] {
        var jobEnvironment = try JobProcessEnvironment.environment(inheritingFrom: resolvedEnvironment, workspace: workspace, agentKind: .claudeCode)
        // Every connector inherits this environment (FINDINGS M2 §17), so only the startup
        // bound goes in it, never a connector's own values.
        if hasConnectors {
            jobEnvironment[ClaudeJobMCPConfiguration.serverStartupTimeoutEnvironmentVariableName] = String(ClaudeJobMCPConfiguration.serverStartupTimeoutMilliseconds)
        }
        return jobEnvironment
    }

    // The turn's text (`JobTurn.text`) in the session `sessionChoice` names: a new session
    // has never seen the brief.
    static func turnText(for turn: JobTurn, of jobRecord: JobRecord, sessionChoice: ClaudeJobSessionChoice) -> String {
        let isNewConversation = switch sessionChoice {
        case .startNewSession: true
        case .resumeEstablishedSession: false
        }
        return turn.text(of: jobRecord, isNewConversation: isNewConversation)
    }

    // Appended to Claude Code's own system prompt (which describes its tools): the base
    // instructions, then the job's skills and the connectors this turn starts, if any. Sent
    // on every turn, the skills from the record, so every turn lists the same ones.
    static func jobInstructions(attachedSkills: [JobAttachedSkill], turnConnectors: [JobAttachedConnector]) -> String {
        var instructionLines = [JobInstructions.instructions(agentSpecificLines: claudeInstructionLines, attachedSkills: attachedSkills)]
        if !turnConnectors.isEmpty {
            instructionLines.append(connectorsInstructions)
            instructionLines.append(contentsOf: turnConnectors.map { attachedConnector in
                "- \(attachedConnector.displayName): tools named \(attachedConnector.toolNamePrefix)…"
            })
        }
        return instructionLines.joined(separator: "\n")
    }

    // How a job uses the user's connectors. The names are the user's own; the tools come
    // from the program they added, and every call waits for the user's answer.
    static let connectorsInstructions = """
        Connectors: the user added these programs as tools for jobs. Every call to one asks the user first and waits, \
        so call one only when the job needs it, and never just to look around.
        """

    // Claude's own lines in the instructions every job gets: its file tools are confined
    // by `--restricted`, and the card's plan comes from TaskCreate and TaskUpdate.
    static let claudeInstructionLines = JobInstructions.AgentSpecificLines(
        workingFolderLine: "Your working folder is this job's own folder. Your file tools can't reach outside it, so don't try.",
        planningLine: "For work with several steps, plan it with TaskCreate and keep each task's status current with TaskUpdate."
    )

    // The instructions a Claude job with no skills or connectors gets.
    static let baseJobInstructions = JobInstructions.instructions(agentSpecificLines: claudeInstructionLines, attachedSkills: [])
}
