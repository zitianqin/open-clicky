import Foundation

// The part of a job's `system/init` check that depends on its connectors, pure so the
// recorded inits (FINDINGS M2) can drive it. `ClaudeJobSession.checkLockdown` runs it with
// the rest; anything it finds fails the job before the session may act.
//
// - MCP servers: only the turn's `openclicky-…` servers. One the turn didn't start (a
//   plain job starts none) breaks the lockdown. One of the turn's that is missing (the CLI
//   drops a server entry it can't use without a word, FINDINGS M2 §23) or not connected
//   (failed to start or answer in time, §22) only has no tools: the turn goes on without
//   it and the card says so (`JobConnectorTurnNotice.didNotStart`), so the user can fix
//   its command and Resume.
// - MCP resource tools read connector data without asking (§16): disallowed at launch, so
//   either one listed breaks the lockdown.
// - Plugins, for connector jobs only: these run without `--safe-mode`, which is what
//   otherwise keeps the user's plugins and their hooks off. `--restricted` was measured to
//   keep them off too (§13); this holds it should a later CLI change that. So only
//   Claude Code's builtin plugins are allowed, which means connectors don't work on a Mac
//   with admin-managed plugins (whose path can't be measured without writing admin
//   settings). Plain jobs keep `--safe-mode` and don't check plugins (admin-managed ones
//   load there too).
struct ClaudeJobConnectorInitializationCheck: Equatable {
    static let builtinPluginPath = "builtin"

    // Why a connector of the turn didn't start, when init doesn't list it or gives no status.
    static let notListedReason = "Claude Code didn't list it"
    static let noStatusReason = "no status"

    var lockdownViolations: [String] = []
    // One per connector of the turn that didn't start, for the card.
    var connectorsNotStarted: [JobConnectorTurnNotice] = []

    init(systemInitialization: ClaudeJobSystemInitialization, attachedConnectors: [JobAttachedConnector]) {
        let attachedServerNames = Set(attachedConnectors.map(\.serverName))
        let unattachedServerNames = systemInitialization.mcpServers.map(\.name).filter { !attachedServerNames.contains($0) }
        if !unattachedServerNames.isEmpty {
            lockdownViolations.append("MCP servers that weren't attached: \(unattachedServerNames.joined(separator: ", "))")
        }
        let listedResourceToolNames = ClaudeJobMCPConfiguration.resourceToolNames.filter(systemInitialization.toolNames.contains)
        if !listedResourceToolNames.isEmpty {
            lockdownViolations.append("MCP resource tools, which read connector data without asking: \(listedResourceToolNames.joined(separator: ", "))")
        }
        if !attachedConnectors.isEmpty {
            let nonBuiltinPluginNames = systemInitialization.plugins.filter { $0.path != Self.builtinPluginPath }.map(\.name)
            if !nonBuiltinPluginNames.isEmpty {
                lockdownViolations.append("plugins that aren't Claude Code's own: \(nonBuiltinPluginNames.joined(separator: ", ")). Connectors don't work while plugins are installed by an administrator: turn the job's connectors off in Settings › Connectors, then Resume")
            }
        }
        for attachedConnector in attachedConnectors {
            guard let reportedServer = systemInitialization.mcpServers.first(where: { $0.name == attachedConnector.serverName }) else {
                connectorsNotStarted.append(.didNotStart(connectorName: attachedConnector.displayName, reason: Self.notListedReason))
                continue
            }
            if reportedServer.status != ClaudeJobSystemInitialization.MCPServer.connectedStatus {
                connectorsNotStarted.append(.didNotStart(connectorName: attachedConnector.displayName, reason: reportedServer.status ?? Self.noStatusReason))
            }
        }
    }

    // Whether `toolName` is one of the job's connectors' tools, which init lists after the
    // built-in tools (FINDINGS M2 §15) and which the general tool check must let through.
    static func isAttachedConnectorTool(_ toolName: String, attachedConnectors: [JobAttachedConnector]) -> Bool {
        attachedConnectors.contains { toolName.hasPrefix($0.toolNamePrefix) }
    }

    // Whether `toolName` is any MCP tool (`mcp__<server>__<tool>`).
    static func isMCPTool(_ toolName: String) -> Bool {
        toolName.hasPrefix(JobAttachedConnector.mcpToolNamePrefix)
    }
}
