import Darwin
import Foundation

public enum LoginShellEnvironmentError: Error, Sendable, Equatable, CustomStringConvertible {
    case loginShellUnknown
    case markerMissingFromShellOutput(exitStatus: ChildProcessExitStatus, standardError: String)

    public var description: String {
        switch self {
        case .loginShellUnknown:
            return "The user database has no login shell for this user"
        case .markerMissingFromShellOutput(let exitStatus, let standardError):
            return "The login shell \(exitStatus) without printing its environment: \(standardError)"
        }
    }
}

// The environment a Terminal window would have, captured from the user's login shell.
//
// Apps launched from Finder or at login get launchd's minimal environment, so their
// PATH has none of the directories (Homebrew, nvm, ~/.local/bin) where agent CLIs are
// installed. Running the login shell interactively (`-ilc`) sources the same rc files a
// Terminal does, and `env -0` prints the result NUL-separated so values containing
// newlines survive.
enum LoginShellEnvironment {
    // Long enough for heavyweight rc setups (oh-my-zsh, nvm, conda) on a busy machine,
    // short enough that a hung rc file can't stall agent discovery for long.
    static let captureTimeout: Duration = .seconds(10)

    static func capture() async throws -> [String: String] {
        let loginShellURL = try loginShellURL()
        // rc files may print banners to stdout; the marker tells us where our output starts.
        let marker = "OPENCLICKY_ENVIRONMENT_FOLLOWS_\(UUID().uuidString)"
        let shellCommand = "printf '%s' '\(marker)'; /usr/bin/env -0"
        let shellOutput = try await OneShotCommandRunner.run(
            executableURL: loginShellURL,
            arguments: ["-ilc", shellCommand],
            environment: ProcessInfo.processInfo.environment,
            timeout: captureTimeout
        )
        guard let environment = parseEnvironment(fromShellStandardOutput: shellOutput.standardOutput, marker: marker) else {
            throw LoginShellEnvironmentError.markerMissingFromShellOutput(
                exitStatus: shellOutput.exitStatus,
                standardError: shellOutput.standardErrorText
            )
        }
        return environment
    }

    // Parses everything after `marker` as `env -0` output: NUL-terminated `NAME=value`
    // entries. Returns nil when the marker never appeared (the shell failed before
    // running our command). Values may contain "=" and newlines; only the first "="
    // separates name from value.
    static func parseEnvironment(fromShellStandardOutput shellStandardOutput: Data, marker: String) -> [String: String]? {
        guard let markerRange = shellStandardOutput.range(of: Data(marker.utf8)) else {
            return nil
        }
        let environmentBytes = shellStandardOutput[markerRange.upperBound...]
        var environment: [String: String] = [:]
        for entryBytes in environmentBytes.split(separator: 0, omittingEmptySubsequences: true) {
            let entry = String(decoding: entryBytes, as: UTF8.self)
            guard let separatorIndex = entry.firstIndex(of: "="), separatorIndex != entry.startIndex else {
                // `env` only prints NAME=value entries; anything else isn't an environment variable.
                continue
            }
            let variableName = String(entry[..<separatorIndex])
            let variableValue = String(entry[entry.index(after: separatorIndex)...])
            environment[variableName] = variableValue
        }
        return environment
    }

    // The shell from the user database rather than $SHELL, which launchd doesn't set
    // for GUI apps and which can be stale after `chsh`.
    private static func loginShellURL() throws -> URL {
        guard let passwordEntry = getpwuid(getuid()), let shellPathPointer = passwordEntry.pointee.pw_shell else {
            throw LoginShellEnvironmentError.loginShellUnknown
        }
        let shellPath = String(cString: shellPathPointer)
        guard !shellPath.isEmpty else {
            throw LoginShellEnvironmentError.loginShellUnknown
        }
        return URL(fileURLWithPath: shellPath)
    }
}
