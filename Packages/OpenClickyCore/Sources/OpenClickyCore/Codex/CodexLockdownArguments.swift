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

// The `codex app-server` flags that strip Codex down to a model that only answers:
// its tool-bearing features, the user's MCP servers, and the instructions describing
// them. Measured on 0.167.0, these cut a turn's input from about 22k tokens to 6.5k.
//
// These flags are not the only safety measure: `CodexTurnTracker` stops any turn in
// which Codex acts anyway. They are still required: if they can't be built or Codex
// refuses to start with them, `CodexHarness` fails rather than run Codex without them.
//
// Every MCP server must be turned off, because an MCP tool call goes out before the
// turn tracker can react, and MCP servers aren't bound by Codex's sandbox. A server
// whose name `-c` can't address stops start-up with
// `CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff`, naming it so the user can
// rename or remove it.
//
// No flag turns off sub-agents: measured on 0.167.0 with every flag here, a turn asked
// to call `spawn_agent` did, and the child thread ran. The turn tracker stops that turn
// and interrupts the child thread, and the harness discards the process with both.
enum CodexLockdownArguments {
    // The features that give the model tools, or describe them in its instructions,
    // measured on 0.167.0. Passed as `-c features.<name>=false` rather than
    // `--disable <name>`: `--disable` stops start-up on a name the installed version
    // doesn't know, while `-c` only logs a warning, so a renamed or removed feature
    // can't break OpenClicky.
    static let disabledFeatureNames = [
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

    // Config overrides that drop instruction sections OpenClicky has no use for
    // (permissions, apps, environment, collaboration modes, skills) and the remaining
    // built-in tools (web search, asking the user questions). Measured on 0.167.0.
    // A key a later version renames or removes is safe: Codex only reports an unknown
    // key as a `configWarning` and starts anyway (measured). A value it can't parse
    // stops start-up instead, which the harness reports and never retries without
    // these flags.
    static let instructionTrimOverrides = [
        "project_doc_max_bytes=0",
        "include_permissions_instructions=false",
        "include_apps_instructions=false",
        "include_environment_context=false",
        "include_collaboration_mode_instructions=false",
        "web_search=\"disabled\"",
        "skills.include_instructions=false",
        "skills.bundled.enabled=false",
        "tools.experimental_request_user_input.enabled=false",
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

    static var featureOverrideArguments: [String] {
        disabledFeatureNames.flatMap { featureName in [configOverrideFlag, "features.\(featureName)=false"] }
    }

    // The full flag set for `codex app-server`, given the names of the user's MCP
    // servers. Throws `mcpServersCannotBeTurnedOff` when any name can't be addressed.
    static func arguments(disablingMCPServersNamed mcpServerNames: [String]) throws -> [String] {
        let unaddressableMCPServerNames = mcpServerNames.filter { configOverrideDisablingMCPServer(named: $0) == nil }
        guard unaddressableMCPServerNames.isEmpty else {
            logger.error("Can't turn off Codex MCP servers \(unaddressableMCPServerNames.joined(separator: ", "), privacy: .private) with -c; not starting Codex")
            throw CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff(mcpServerNames: unaddressableMCPServerNames)
        }
        let mcpServerOverrides = mcpServerNames.compactMap(configOverrideDisablingMCPServer(named:))
        return featureOverrideArguments
            + (mcpServerOverrides + instructionTrimOverrides + backgroundProgramOverrides)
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
    // flag set. The listing runs with the feature overrides applied, and in
    // `app-server`'s working directory, so it lists exactly the servers `app-server`
    // would start: without the overrides it also lists servers that the plugins turned
    // off here bring along, and elsewhere a project's own config could add or drop some.
    static func query(executableURL: URL, environment: [String: String], workingDirectoryURL: URL) async throws -> [String] {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: featureOverrideArguments + ["mcp", "list", "--json"],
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
        return try arguments(disablingMCPServersNamed: decodeMCPServerNames(commandOutput.standardOutput))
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
