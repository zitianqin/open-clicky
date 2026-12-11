import Foundation

enum JobProcessEnvironmentError: Error, Hashable, Sendable, CustomStringConvertible {
    // The environment the agent's CLI was found with lacks a variable a job can't run without.
    case missingEnvironmentVariable(name: String, agentKind: AgentKind)

    var description: String {
        switch self {
        case .missingEnvironmentVariable(let name, let agentKind):
            return "\(name) isn't set in the environment \(agentKind.displayName) was found with"
        }
    }
}

// The environment a job's agent process gets, whichever agent runs it: the allowlisted
// variables from the environment the CLI was found with, and the job's own tmp/ as
// TMPDIR. Nothing else from the user's shell (tokens, proxies, tool configuration)
// reaches a job; each agent adds only what its own launch needs.
enum JobProcessEnvironment {
    // USER is needed for Claude Code's keychain lookup, or the CLI reports "Not logged
    // in" (FINDINGS, probe layout).
    static let requiredInheritedEnvironmentVariableNames = ["PATH", "HOME", "USER"]
    static let temporaryDirectoryEnvironmentVariableName = "TMPDIR"
    // Where Codex keeps its configuration and sign-in when the user moved it from
    // ~/.codex; a job must use the same account and settings as the chat (plan O8).
    static let codexHomeEnvironmentVariableName = "CODEX_HOME"

    // Passed on when set; LANG for every agent, plus what only one agent's CLI reads.
    static func optionalInheritedEnvironmentVariableNames(for agentKind: AgentKind) -> [String] {
        switch agentKind {
        case .claudeCode:
            return ["LANG"]
        case .codex:
            return ["LANG", codexHomeEnvironmentVariableName]
        }
    }

    // Every variable a job's agent process can get from here, for an agent that filters
    // its commands' environment down to them (Codex's `shell_environment_policy`).
    static func variableNames(for agentKind: AgentKind) -> [String] {
        requiredInheritedEnvironmentVariableNames + optionalInheritedEnvironmentVariableNames(for: agentKind) + [temporaryDirectoryEnvironmentVariableName]
    }

    static func environment(
        inheritingFrom resolvedEnvironment: [String: String],
        workspace: JobWorkspace,
        agentKind: AgentKind
    ) throws(JobProcessEnvironmentError) -> [String: String] {
        var jobEnvironment: [String: String] = [:]
        for variableName in requiredInheritedEnvironmentVariableNames {
            guard let value = resolvedEnvironment[variableName], !value.isEmpty else {
                throw .missingEnvironmentVariable(name: variableName, agentKind: agentKind)
            }
            jobEnvironment[variableName] = value
        }
        for variableName in optionalInheritedEnvironmentVariableNames(for: agentKind) {
            jobEnvironment[variableName] = resolvedEnvironment[variableName]
        }
        jobEnvironment[temporaryDirectoryEnvironmentVariableName] = workspace.temporaryFolderURL.path
        return jobEnvironment
    }
}
