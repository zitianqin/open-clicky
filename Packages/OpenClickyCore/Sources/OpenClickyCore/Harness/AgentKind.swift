import Foundation

// The agent CLIs OpenClicky can drive. Everything that differs between them (the
// executable, how to check it's ready, what to tell the user, which harness runs it)
// is answered here, so the app never switches on the agent itself. Also the agent a
// background job runs on (`JobRecord.agentKind`), stored by its raw value.
public enum AgentKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case claudeCode
    case codex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode:
            return "Claude Code"
        case .codex:
            return "Codex"
        }
    }

    var executableName: String {
        switch self {
        case .claudeCode:
            return "claude"
        case .codex:
            return "codex"
        }
    }

    // Shown when the CLI can't be found: each vendor's documented install command.
    public var installHint: String {
        switch self {
        case .claudeCode:
            return "Install it with: curl -fsSL https://claude.ai/install.sh | bash"
        case .codex:
            return "Install it with: npm install -g @openai/codex"
        }
    }

    // Shown when the CLI is installed but signed out.
    public var loginHint: String {
        switch self {
        case .claudeCode:
            return "Run claude in Terminal once to log in"
        case .codex:
            return "Run codex login in Terminal"
        }
    }

    // Shown when the installed CLI is older than the oldest version tested.
    public var updateHint: String {
        switch self {
        case .claudeCode:
            return "Run claude update in Terminal"
        case .codex:
            return "Run codex update in Terminal"
        }
    }

    // Asks the CLI at `executableURL` for its version and then its sign-in state. Throws
    // when either answer can't be read.
    public func checkSetup(executableURL: URL, environment: [String: String]) async throws -> AgentSetupCheckResult {
        switch self {
        case .claudeCode:
            let installedVersion = try await ClaudeCodeVersion.query(executableURL: executableURL, environment: environment)
            guard installedVersion.isAtLeastMinimumTestedVersion else {
                return .needsUpdate(installedVersion: installedVersion)
            }
            let authStatus = try await ClaudeCodeAuthStatus.query(executableURL: executableURL, environment: environment)
            guard authStatus.isLoggedIn else {
                return .notLoggedIn
            }
            return .ready(signInMethodDisplayName: authStatus.authenticationMethod.displayName)
        case .codex:
            let installedVersion = try await CodexVersion.query(executableURL: executableURL, environment: environment)
            guard installedVersion.isAtLeastMinimumTestedVersion else {
                return .needsUpdate(installedVersion: installedVersion)
            }
            switch try await CodexLoginStatus.query(executableURL: executableURL, environment: environment) {
            case .loggedIn(let authenticationMethod):
                return .ready(signInMethodDisplayName: authenticationMethod.displayName)
            case .notLoggedIn:
                return .notLoggedIn
            }
        }
    }

    // A harness for the CLI at `executableURL`, not yet started. `modelValue` is a
    // `value` from its `availableModels`, or nil for the agent's own default.
    // `clientVersion` is OpenClicky's version, which Codex records as its client's.
    public func makeHarness(
        executableURL: URL,
        environment: [String: String],
        workingDirectoryURL: URL,
        modelValue: String?,
        baseSystemPrompt: String,
        clientVersion: String
    ) -> any AgentHarness {
        switch self {
        case .claudeCode:
            return ClaudeCodeHarness(configuration: ClaudeCodeHarness.Configuration(
                executableURL: executableURL,
                environment: environment,
                workingDirectoryURL: workingDirectoryURL,
                modelValue: modelValue,
                baseSystemPrompt: baseSystemPrompt
            ))
        case .codex:
            return CodexHarness(configuration: CodexHarness.Configuration(
                executableURL: executableURL,
                environment: environment,
                workingDirectoryURL: workingDirectoryURL,
                model: modelValue,
                baseSystemPrompt: baseSystemPrompt,
                clientVersion: clientVersion
            ))
        }
    }
}

// What `AgentKind.checkSetup` found about an installed CLI.
public enum AgentSetupCheckResult: Sendable, Equatable {
    // Recent enough and signed in. `signInMethodDisplayName` names the account or bill
    // turns go to ("Claude subscription", "ChatGPT", "API key"…), nil if the CLI
    // doesn't say.
    case ready(signInMethodDisplayName: String?)
    case notLoggedIn
    // Older than the oldest version this package was tested against.
    case needsUpdate(installedVersion: String, minimumTestedVersion: String)

    static func needsUpdate<InstalledVersion: AgentCLIVersion>(installedVersion: InstalledVersion) -> AgentSetupCheckResult {
        .needsUpdate(
            installedVersion: installedVersion.description,
            minimumTestedVersion: InstalledVersion.minimumTestedVersion.description
        )
    }
}
