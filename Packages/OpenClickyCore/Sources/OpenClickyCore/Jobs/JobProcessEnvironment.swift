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
    static let optionalInheritedEnvironmentVariableNames = ["LANG"]
    static let temporaryDirectoryEnvironmentVariableName = "TMPDIR"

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
        for variableName in optionalInheritedEnvironmentVariableNames {
            jobEnvironment[variableName] = resolvedEnvironment[variableName]
        }
        jobEnvironment[temporaryDirectoryEnvironmentVariableName] = workspace.temporaryFolderURL.path
        return jobEnvironment
    }
}
