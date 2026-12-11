import Foundation
import os

enum CodexLockdownArgumentsError: Error, Sendable, Equatable, CustomStringConvertible {
    case mcpServerListFailed(exitStatus: ChildProcessExitStatus, standardError: String)
    case unreadableMCPServerList(decodingError: String)
    // MCP servers whose names `-c` can't address (see
    // `configOverrideDisablingMCPServer`), so they can't be turned off. The names come
    // from the user's config, so they are only logged privately.
    case mcpServersCannotBeTurnedOff(mcpServerNames: [String])

    var description: String {
        switch self {
        case .mcpServerListFailed(let exitStatus, let standardError):
            return "`codex mcp list --json` \(exitStatus): \(standardError)"
        case .unreadableMCPServerList(let decodingError):
            return "`codex mcp list --json` printed unreadable output: \(decodingError)"
        case .mcpServersCannotBeTurnedOff(let mcpServerNames):
            return mcpServerNames.joined(separator: ", ")
        }
    }
}

// Which kind of Codex session the lockdown is for. Both get the same MCP, notify and
// instruction lockdown; they differ in the tools the model keeps.
enum CodexLockdownProfile: Sendable, Equatable {
    // The chat: a model that only looks and answers, with no tools at all.
    case chat
    // A background job: runs commands and edits files, but only inside Codex's
    // workspace-write sandbox (the job folder writable, no network for commands), which
    // the job's `thread/start` and every `turn/start` ask for. See FINDINGS §7, §34–38.
    case job
}

// The `codex app-server` flags that strip Codex down to what a session of its profile
// needs: its tool-bearing features, the user's MCP servers, and the instructions
// describing them. Measured on 0.167.0, the chat flags cut a turn's input from about
// 22k tokens to 6.5k.
//
// These flags are not the only safety measure: the activity check (see
// `CodexActivityCheck`) stops any turn in which Codex does something its profile
// doesn't allow. They are still required: if they can't be built or Codex refuses to
// start with them, the session fails rather than run Codex without them.
//
// Every MCP server must be turned off, because an MCP tool call goes out before the
// activity check can react, and MCP servers aren't bound by Codex's sandbox. A server
// whose name `-c` can't address stops start-up with
// `CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff`, naming it so the user can
// rename or remove it.
//
// No flag turns off sub-agents: measured on 0.167.0 with every flag here, a turn asked
// to call `spawn_agent` did, and the child thread ran. The activity check stops that
// turn and the child thread's, and the session discards the process with both.
enum CodexLockdownArguments {
    // The features that give the chat's model tools, or describe them in its
    // instructions, measured on 0.167.0. Passed as `-c features.<name>=false` rather
    // than `--disable <name>`: `--disable` stops start-up on a name the installed
    // version doesn't know, while `-c` only logs a warning, so a renamed or removed
    // feature can't break OpenClicky.
    static let disabledFeatureNamesForChat = [
        "shell_tool",
        "unified_exec",
        "apps",
        "plugins",
        "multi_agent",
        "multi_agent_v2",
        "view_image",
        "image_generation",
        "browser_use",
        "computer_use",
        "goals",
        "sleep_tool",
        "tool_suggest",
        "skill_search",
        "hooks",
        "in_app_browser",
        "shell_snapshot",
        "incremental_tools",
        "deferred_tool_world_state",
        "tool_call_mcp_elicitation",
        "auth_elicitation",
        "in_app_chat",
        "workspace_dependencies",
        "fast_mode",
        "ultrafast_mode",
        "browser_use_external",
        "browser_use_full_cdp_access",
        "in_app_local_automation",
        "remote_plugin",
        "skill_mcp_dependency_install",
        "guardian_approval",
        // Not `code_mode_host`: measured on 0.167.0, turning it off fails every turn
        // ("Code Mode is unavailable… fail closed"), even though no code-mode tool is
        // offered with the flags above.
    ]

    // The chat features a job keeps: the shell, through which it runs commands and
    // edits files in its sandbox.
    static let featureNamesJobsKeep = [
        "shell_tool",
        "unified_exec",
    ]

    // Features only jobs turn off. Code mode runs commands through its own `exec` tool,
    // which reports no items (FINDINGS §7, §38). Turning these off doesn't remove that
    // path on 0.167.0 (§38): the sandbox, not the activity check, is what bounds a
    // job's commands; this only makes the path rarer.
    static let featureNamesOnlyJobsTurnOff = [
        "code_mode",
        "code_mode_only",
    ]

    // Config overrides that drop instruction sections a session has no use for (apps,
    // collaboration modes, skills, the project's own AGENTS.md) and the built-in tools
    // neither profile offers (web search, asking the user questions). Measured on
    // 0.167.0. A job keeps the permissions and environment sections, which tell its
    // model it is sandboxed without network (FINDINGS §34–35, run with them on); the
    // chat has no sandbox to describe.
    // A key a later version renames or removes is safe: Codex only reports an unknown
    // key as a `configWarning` and starts anyway (measured). A value it can't parse
    // stops start-up instead, which the session reports and never retries without
    // these flags.
    private static func instructionTrimOverrides(describingTheSandbox describesTheSandbox: Bool) -> [String] {
        [
            "project_doc_max_bytes=0",
            "include_permissions_instructions=\(describesTheSandbox)",
            "include_apps_instructions=false",
            "include_environment_context=\(describesTheSandbox)",
            "include_collaboration_mode_instructions=false",
            "web_search=\"disabled\"",
            "skills.include_instructions=false",
            "skills.bundled.enabled=false",
            "tools.experimental_request_user_input.enabled=false",
        ]
    }

    // Overrides only jobs get, so the user's own config can't loosen a job's sandbox:
    // - the plan tool, which the lockdown otherwise leaves out (FINDINGS §7); plans
    //   arrive as `turn/plan/updated`;
    // - no network for commands and no writable roots beyond the job folder, even if
    //   the user's `[sandbox_workspace_write]` table grants them (each `turn/start` also
    //   names the job folder as the only root);
    // - the commands' environment (`jobShellEnvironmentPolicyOverrides`).
    static let jobOnlyOverrides = [
        "tools.update_plan.enabled=true",
        "sandbox_workspace_write.network_access=false",
        "sandbox_workspace_write.writable_roots=[]",
    ] + jobShellEnvironmentPolicyOverrides

    // What a job's commands see of the job process's environment
    // (`JobProcessEnvironment`). Each key of the user's `[shell_environment_policy]` that
    // could add to it is set on its own: measured on 0.167.0, a `-c` table is merged into
    // the user's rather than replacing it, so replacing the whole table kept the user's
    // `set` variables (FINDINGS §41). `include_only` is what drops those: Codex applies
    // it after `set`, so commands see only the job's own variables plus what Codex adds
    // itself (`CODEX_SANDBOX`, `CODEX_THREAD_ID`…). Variables the user's shell sets as it
    // starts (.zshenv, and .zprofile in Codex's login shell) still reach them: no setting
    // here reaches those, and the job can read those files anyway.
    static let jobShellEnvironmentPolicyOverrides = [
        "shell_environment_policy.inherit=\"all\"",
        "shell_environment_policy.ignore_default_excludes=false",
        "shell_environment_policy.experimental_use_profile=false",
        "shell_environment_policy.include_only=["
            + JobProcessEnvironment.variableNames(for: .codex).map { variableName in "\"\(variableName)\"" }.joined(separator: ",")
            + "]",
    ]

    // Overrides that stop Codex running anything on its own outside a turn. `notify`
    // runs the user's configured program after every turn; measured during
    // OpenClicky's probes, a user's notify hook started a runaway chain of about 2,000
    // processes. Only `app-server` runs turns, so `codex mcp list` doesn't need it.
    static let backgroundProgramOverrides = [
        "notify=[]",
    ]

    // What a turned-off MCP server's table is replaced with. The command never runs
    // (the server is disabled); it is only there because a server table without a
    // transport stops start-up.
    static let disabledMCPServerTable = "{command=\"/usr/bin/true\",enabled=false}"

    // The characters of a TOML bare key, the only kind of key `-c` can address.
    private static let addressableMCPServerNameCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

    // `codex mcp list` only reads config files, so it finishes quickly; this bounds a
    // hung Node start-up.
    static let mcpServerListTimeout: Duration = .seconds(15)

    private static let configOverrideFlag = "-c"
    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexLockdownArguments")

    // What sets one profile's flags apart: the features it turns off, its instruction
    // trims, and the overrides only it gets.
    struct ProfileSpecification: Sendable, Equatable {
        let disabledFeatureNames: [String]
        let instructionTrimOverrides: [String]
        let profileOnlyOverrides: [String]
    }

    // The one place the profiles differ.
    static func specification(for profile: CodexLockdownProfile) -> ProfileSpecification {
        switch profile {
        case .chat:
            return ProfileSpecification(
                disabledFeatureNames: disabledFeatureNamesForChat,
                instructionTrimOverrides: instructionTrimOverrides(describingTheSandbox: false),
                profileOnlyOverrides: []
            )
        case .job:
            return ProfileSpecification(
                disabledFeatureNames: disabledFeatureNamesForChat.filter { !featureNamesJobsKeep.contains($0) } + featureNamesOnlyJobsTurnOff,
                instructionTrimOverrides: instructionTrimOverrides(describingTheSandbox: true),
                profileOnlyOverrides: jobOnlyOverrides
            )
        }
    }

    static func featureOverrideArguments(for profile: CodexLockdownProfile) -> [String] {
        specification(for: profile).disabledFeatureNames.flatMap { featureName in [configOverrideFlag, "features.\(featureName)=false"] }
    }

    // The full flag set for a profile's `codex app-server`, given the names of the
    // user's MCP servers. Throws `mcpServersCannotBeTurnedOff` when any name can't be
    // addressed.
    static func arguments(for profile: CodexLockdownProfile, disablingMCPServersNamed mcpServerNames: [String]) throws -> [String] {
        let unaddressableMCPServerNames = mcpServerNames.filter { configOverrideDisablingMCPServer(named: $0) == nil }
        guard unaddressableMCPServerNames.isEmpty else {
            logger.error("Can't turn off Codex MCP servers \(unaddressableMCPServerNames.joined(separator: ", "), privacy: .private) with -c; not starting Codex")
            throw CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff(mcpServerNames: unaddressableMCPServerNames)
        }
        let mcpServerOverrides = mcpServerNames.compactMap(configOverrideDisablingMCPServer(named:))
        let profileSpecification = specification(for: profile)
        return featureOverrideArguments(for: profile)
            + (mcpServerOverrides + profileSpecification.instructionTrimOverrides + profileSpecification.profileOnlyOverrides + backgroundProgramOverrides)
                .flatMap { configOverride in [configOverrideFlag, configOverride] }
    }

    // Replaces the server's whole table with a disabled one, or nil when the name can't
    // be addressed. Measured on 0.167.0:
    // - `mcp_servers.<name>.enabled=false` stops start-up with "invalid transport" as
    //   soon as one listed server isn't defined in the user's config file; replacing
    //   the table works either way.
    // - Codex splits a `-c` key at every "." and doesn't understand TOML quoting
    //   (`mcp_servers."board"…` creates a second, transport-less server), so only a
    //   name made of bare-key characters can be addressed.
    static func configOverrideDisablingMCPServer(named mcpServerName: String) -> String? {
        guard !mcpServerName.isEmpty,
              mcpServerName.unicodeScalars.allSatisfy(addressableMCPServerNameCharacters.contains)
        else { return nil }
        return "mcp_servers.\(mcpServerName)=\(disabledMCPServerTable)"
    }

    // Lists the user's MCP servers with `codex mcp list --json` and builds the full
    // flag set. The listing runs with the profile's feature overrides applied, and in
    // `app-server`'s working directory (a job's folder for a job), so it lists exactly
    // the servers `app-server` would start: without the overrides it also lists servers
    // that the plugins turned off here bring along, and elsewhere a project's own config
    // (one a job wrote into its folder included) could add or drop some.
    static func query(for profile: CodexLockdownProfile, executableURL: URL, environment: [String: String], workingDirectoryURL: URL) async throws -> [String] {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: featureOverrideArguments(for: profile) + ["mcp", "list", "--json"],
            environment: environment,
            workingDirectoryURL: workingDirectoryURL,
            timeout: mcpServerListTimeout
        )
        guard commandOutput.exitStatus == .exited(exitCode: 0) else {
            throw CodexLockdownArgumentsError.mcpServerListFailed(
                exitStatus: commandOutput.exitStatus,
                standardError: commandOutput.standardErrorText
            )
        }
        return try arguments(for: profile, disablingMCPServersNamed: decodeMCPServerNames(commandOutput.standardOutput))
    }

    static func decodeMCPServerNames(_ mcpServerListJSON: Data) throws -> [String] {
        do {
            return try JSONDecoder().decode([MCPServerListEntry].self, from: mcpServerListJSON).map(\.name)
        } catch {
            throw CodexLockdownArgumentsError.unreadableMCPServerList(decodingError: String(describing: error))
        }
    }

    // Each entry also carries the server's command, arguments and environment (which
    // can hold secrets); only the name is decoded.
    private struct MCPServerListEntry: Decodable {
        let name: String
    }
}
