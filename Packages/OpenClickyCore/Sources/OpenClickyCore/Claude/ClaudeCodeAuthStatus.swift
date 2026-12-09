import Foundation

// How Claude Code is signed in, from `claude auth status --json`. The panel shows it
// so a user is never surprised by which account or bill a turn goes to (an API key
// exported in a shell rc file silently takes precedence over a subscription login).
enum ClaudeCodeAuthenticationMethod: Sendable, Equatable {
    // Signed in with a Claude subscription ("claude.ai").
    case claudeSubscription
    // `ANTHROPIC_API_KEY` ("api_key").
    case apiKey
    // `CLAUDE_CODE_OAUTH_TOKEN` ("oauth_token").
    case oauthToken
    // Bedrock, Vertex and other cloud providers ("third_party").
    case thirdPartyProvider
    // Not signed in ("none").
    case none
    // A value this version of OpenClicky doesn't know yet, shown as-is.
    case unrecognized(String)

    init(rawValue: String) {
        switch rawValue {
        case "claude.ai":
            self = .claudeSubscription
        case "api_key":
            self = .apiKey
        case "oauth_token":
            self = .oauthToken
        case "third_party":
            self = .thirdPartyProvider
        case "none":
            self = .none
        default:
            self = .unrecognized(rawValue)
        }
    }

    // How the panel names the sign-in method, or nil when signed out.
    var displayName: String? {
        switch self {
        case .claudeSubscription:
            return "Claude subscription"
        case .apiKey:
            return "API key"
        case .oauthToken:
            return "OAuth token"
        case .thirdPartyProvider:
            return "Cloud provider"
        case .none:
            return nil
        case .unrecognized(let rawAuthenticationMethod):
            return rawAuthenticationMethod
        }
    }
}

enum ClaudeCodeAuthStatusError: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadableOutput(exitStatus: ChildProcessExitStatus, decodingError: String, standardError: String)

    var description: String {
        switch self {
        case .unreadableOutput(let exitStatus, let decodingError, let standardError):
            return "`claude auth status` \(exitStatus) without readable output (\(decodingError)): \(standardError)"
        }
    }
}

// The output also includes email, organisation and plan details; only these two fields
// are decoded, so nothing account-identifying is ever held.
struct ClaudeCodeAuthStatus: Sendable, Equatable, Decodable {
    let isLoggedIn: Bool
    let authenticationMethod: ClaudeCodeAuthenticationMethod

    // Reading local credentials is quick, but the CLI may refresh an expiring login
    // token over the network first.
    static let commandTimeout: Duration = .seconds(15)

    private enum CodingKeys: String, CodingKey {
        case isLoggedIn = "loggedIn"
        case authenticationMethod = "authMethod"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isLoggedIn = try container.decode(Bool.self, forKey: .isLoggedIn)
        authenticationMethod = ClaudeCodeAuthenticationMethod(rawValue: try container.decode(String.self, forKey: .authenticationMethod))
    }

    // Runs `claude auth status --json`. It exits 1 when signed out but still prints the
    // JSON (measured on 2.1.340), so the output is decoded whatever the exit status.
    static func query(executableURL: URL, environment: [String: String]) async throws -> ClaudeCodeAuthStatus {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: ["auth", "status", "--json"],
            environment: environment,
            timeout: commandTimeout
        )
        do {
            return try decode(commandOutput.standardOutput)
        } catch {
            throw ClaudeCodeAuthStatusError.unreadableOutput(
                exitStatus: commandOutput.exitStatus,
                decodingError: String(describing: error),
                standardError: commandOutput.standardErrorText
            )
        }
    }

    static func decode(_ authStatusJSON: Data) throws -> ClaudeCodeAuthStatus {
        try JSONDecoder().decode(ClaudeCodeAuthStatus.self, from: authStatusJSON)
    }
}
