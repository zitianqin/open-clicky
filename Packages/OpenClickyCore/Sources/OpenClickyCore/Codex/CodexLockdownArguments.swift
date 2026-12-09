import Foundation
import os

public enum CodexLockdownArgumentsError: Error, Sendable, Equatable, CustomStringConvertible {
    case mcpServerListFailed(exitStatus: ChildProcessExitStatus, standardError: String)
    case unreadableMCPServerList(decodingError: String)

    public var description: String {
        switch self {
        case .mcpServerListFailed(let exitStatus, let standardError):
            return "`codex mcp list --json` \(exitStatus): \(standardError)"
        case .unreadableMCPServerList(let decodingError):
            return "`codex mcp list --json` printed unreadable output: \(decodingError)"
        }
    }
}

// The `codex app-server` flags that strip Codex down to a model that only answers:
// its tool-bearing features, the user's MCP servers, and the instructions describing
// them. Measured on 0.167.0, these cut a turn's input from about 22k tokens to 6.5k.
//
// These flags are not the safety guarantee: `CodexTurnTracker` stops any turn in which
// Codex acts anyway. They are still required: if they can't be built or Codex refuses
// to start with them, `CodexHarness` fails rather than run Codex without them.
//
// An MCP server whose name contains "." can't be turned off here (see
// `configOverrideDisablingMCPServer`). It is logged and left running; any tool call it
// makes is stopped by the turn tracker's fail-closed item check.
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
    ]

    // Config overrides that drop instruction sections OpenClicky has no use for
    // (permissions, apps, environment, collaboration modes, skills) and the remaining
    // built-in tools (web search, asking the user questions). Measured on 0.167.0.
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

    // `codex mcp list` only reads config files, so it finishes quickly; this bounds a
    // hung Node start-up.
    static let mcpServerListTimeout: Duration = .seconds(15)

    private static let configOverrideFlag = "-c"
    private static let logger = Logger(subsystem: "com.openclicky.core", category: "CodexLockdownArguments")

    static var featureOverrideArguments: [String] {
        disabledFeatureNames.flatMap { featureName in [configOverrideFlag, "features.\(featureName)=false"] }
    }

    // The full flag set for `codex app-server`, given the names of the user's MCP servers.
    static func arguments(disablingMCPServersNamed mcpServerNames: [String]) -> [String] {
        let mcpServerOverrideArguments = mcpServerNames.flatMap { mcpServerName -> [String] in
            guard let configOverride = configOverrideDisablingMCPServer(named: mcpServerName) else {
                logger.error("Can't turn off MCP server \(mcpServerName, privacy: .public) with -c (its name contains \".\"); it stays on, and the turn tracker stops any tool call it makes")
                return []
            }
            return [configOverrideFlag, configOverride]
        }
        return featureOverrideArguments
            + mcpServerOverrideArguments
            + instructionTrimOverrides.flatMap { configOverride in [configOverrideFlag, configOverride] }
    }

    // `mcp_servers.<name>.enabled=false`, or nil when the name can't be addressed.
    // Codex splits a `-c` key at every "." and doesn't understand TOML quoting:
    // measured on 0.167.0, `mcp_servers."board".enabled=false` creates a second,
    // transport-less server and stops start-up with "invalid transport". So the name
    // goes in bare, and a name containing "." can't be turned off this way.
    static func configOverrideDisablingMCPServer(named mcpServerName: String) -> String? {
        guard !mcpServerName.isEmpty, !mcpServerName.contains(".") else { return nil }
        return "mcp_servers.\(mcpServerName).enabled=false"
    }

    // Lists the user's MCP servers with `codex mcp list --json` and builds the full
    // flag set. The listing runs with the feature overrides applied: without them it
    // also lists servers that plugins bring along, and overriding one of those (it
    // isn't in the user's config) stops start-up with "invalid transport" (measured).
    static func query(executableURL: URL, environment: [String: String]) async throws -> [String] {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: featureOverrideArguments + ["mcp", "list", "--json"],
            environment: environment,
            timeout: mcpServerListTimeout
        )
        guard commandOutput.exitStatus == .exited(exitCode: 0) else {
            throw CodexLockdownArgumentsError.mcpServerListFailed(
                exitStatus: commandOutput.exitStatus,
                standardError: commandOutput.standardErrorText
            )
        }
        return arguments(disablingMCPServersNamed: try decodeMCPServerNames(commandOutput.standardOutput))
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
