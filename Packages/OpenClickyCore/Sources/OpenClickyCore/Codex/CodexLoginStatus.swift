import Foundation

// How Codex is signed in. The panel shows it so the user knows which account or bill a
// turn goes to. OpenClicky only reads this; it never touches Codex's credentials.
enum CodexAuthenticationMethod: Sendable, Equatable {
    // "Logged in using ChatGPT": the user's ChatGPT plan.
    case chatGPT
    // Anything else Codex reports, as it words it after "Logged in using", for example
    // "an API key" or "Amazon Bedrock API key". The masked key Codex prints after
    // " - " is cut off, so no part of a key is ever held.
    case other(description: String)

    // How the panel names the sign-in method: "ChatGPT", or Codex's own wording with
    // a capital ("An API key"); nil when Codex didn't say.
    var displayName: String? {
        switch self {
        case .chatGPT:
            return "ChatGPT"
        case .other(let description):
            guard let firstCharacter = description.first else { return nil }
            return firstCharacter.uppercased() + description.dropFirst()
        }
    }
}

enum CodexLoginStatus: Sendable, Equatable {
    case loggedIn(CodexAuthenticationMethod)
    case notLoggedIn
}

enum CodexLoginStatusError: Error, Sendable, Equatable, CustomStringConvertible {
    case unexpectedExitStatus(ChildProcessExitStatus, standardError: String)

    var description: String {
        switch self {
        case .unexpectedExitStatus(let exitStatus, let standardError):
            return "`codex login status` \(exitStatus): \(standardError)"
        }
    }
}

// Reads `codex login status`. Measured on 0.167.0: it exits 0 and prints "Logged in
// using ChatGPT" when signed in, exits 1 and prints "Not logged in" otherwise, and
// writes both to stderr.
enum CodexLoginStatusQuery {
    // Reading local credentials is quick, but `codex` is a Node script; a cold start on
    // a busy machine takes a few seconds.
    static let commandTimeout: Duration = .seconds(15)

    private static let loggedInExitStatus = ChildProcessExitStatus.exited(exitCode: 0)
    private static let notLoggedInExitStatus = ChildProcessExitStatus.exited(exitCode: 1)
    private static let loggedInMessagePrefix = "Logged in using "
    private static let chatGPTMethodDescription = "ChatGPT"
    // Codex follows the method with " - " and a masked key for API-key logins.
    private static let credentialSuffixSeparator = " - "

    static func parse(exitStatus: ChildProcessExitStatus, outputText: String) throws -> CodexLoginStatus {
        switch exitStatus {
        case loggedInExitStatus:
            return .loggedIn(authenticationMethod(fromOutputText: outputText))
        case notLoggedInExitStatus:
            return .notLoggedIn
        default:
            throw CodexLoginStatusError.unexpectedExitStatus(exitStatus, standardError: outputText)
        }
    }

    // The exit status alone says the user is signed in; the wording only names how.
    private static func authenticationMethod(fromOutputText outputText: String) -> CodexAuthenticationMethod {
        let loggedInLine = outputText
            .split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix(loggedInMessagePrefix) }
        guard let loggedInLine else {
            return .other(description: "")
        }
        let methodWithCredentialSuffix = loggedInLine.dropFirst(loggedInMessagePrefix.count)
        let methodDescription = methodWithCredentialSuffix
            .components(separatedBy: credentialSuffixSeparator)
            .first?
            .trimmingCharacters(in: .whitespaces) ?? ""
        return methodDescription == chatGPTMethodDescription ? .chatGPT : .other(description: methodDescription)
    }
}

extension CodexLoginStatus {
    static func query(executableURL: URL, environment: [String: String]) async throws -> CodexLoginStatus {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: ["login", "status"],
            environment: environment,
            timeout: CodexLoginStatusQuery.commandTimeout
        )
        // Measured on stderr; stdout is read too so a later version moving the message
        // doesn't hide the method.
        let outputText = String(decoding: commandOutput.standardOutput, as: UTF8.self) + commandOutput.standardErrorText
        return try CodexLoginStatusQuery.parse(exitStatus: commandOutput.exitStatus, outputText: outputText)
    }
}
