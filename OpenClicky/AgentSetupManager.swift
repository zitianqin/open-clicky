//
//  AgentSetupManager.swift
//  OpenClicky
//
//  Finds the user's Claude Code CLI, checks it can run, and owns the
//  long-running harness that answers voice turns. Everything shown in the
//  panel's Agent section (status, sign-in method, models) is read from the
//  CLI itself.
//

import Combine
import Foundation
import OpenClickyCore

/// Whether the agent can answer turns, and if not, what the user should do.
enum AgentSetupStatus: Equatable {
    /// Looking for the CLI and asking it for its version and sign-in state.
    case checking
    case ready
    case notInstalled
    case notLoggedIn
    case needsUpdate(installedVersion: String, minimumTestedVersion: String)
    case failed(message: String)
}

/// A model the agent CLI offers, in the shape the panel shows.
struct AgentModelOption: Identifiable, Equatable {
    /// What the CLI is started with, for example "sonnet".
    let value: String
    let displayName: String
    /// Older and pinned versions, which the panel tucks under "More models".
    let isListedUnderMoreModels: Bool
    /// The CLI's own default, which it runs when no model is passed.
    let isCommandLineDefault: Bool

    var id: String { value }
}

enum AgentSetupError: Error {
    /// A turn was requested while the agent couldn't run one.
    case agentNotReady(AgentSetupStatus)
}

/// OpenClicky drives one agent CLI, Claude Code: the executable, version and
/// sign-in checks and the harness below are all Claude Code's. A second
/// agent will add a harness abstraction with two real implementations; until
/// then the Claude Code specifics are plain constants here.
@MainActor
final class AgentSetupManager: ObservableObject {
    static let agentDisplayName = "Claude Code"
    /// Shown under the status line when the CLI can't be found.
    static let installHint = "Install it with: curl -fsSL https://claude.ai/install.sh | bash"
    /// Shown when the CLI is installed but signed out.
    static let loginHint = "Run claude in Terminal once to log in"
    /// Shown when the installed CLI is older than the oldest version tested.
    static let updateHint = "Run claude update in Terminal"

    private static let selectedModelUserDefaultsKey = "selectedModelValue.claudeCode"

    @Published private(set) var setupStatus = AgentSetupStatus.checking

    /// How the CLI is signed in ("Claude subscription", "API key"…), so the
    /// user can see which account or bill their turns go to. Nil until known.
    @Published private(set) var signInMethodDisplayName: String?

    /// The models the running CLI offers. Empty until its first handshake.
    @Published private(set) var availableModelOptions: [AgentModelOption] = []

    /// The model the user picked, or nil to let the CLI use its own default
    /// (no `--model` is passed). Saved in UserDefaults.
    @Published private(set) var selectedModelValue: String?

    /// Set when the saved model is no longer offered and the CLI's default was
    /// used instead; cleared when the user picks a model.
    @Published private(set) var replacedSavedModelNotice: String?

    /// The persona and rules every session starts with.
    private let baseSystemPrompt: String

    private var claudeCodeHarness: ClaudeCodeHarness?
    private var harnessStatusObservationTask: Task<Void, Never>?
    private var setupCheckTask: Task<Void, Never>?
    /// Set by `shutDown()`, so a setup check that finishes during quit
    /// doesn't start a new agent process.
    private var isShutDown = false

    /// The agent works in an empty folder of its own, so it never picks up
    /// project context from wherever OpenClicky happened to be started.
    private static let agentWorkspaceDirectoryURL = URL.applicationSupportDirectory
        .appending(path: "OpenClicky/agent-workspace", directoryHint: .isDirectory)

    init(baseSystemPrompt: String) {
        self.baseSystemPrompt = baseSystemPrompt
        self.selectedModelValue = UserDefaults.standard.string(forKey: Self.selectedModelUserDefaultsKey)
    }

    /// The model the agent runs: the user's choice, or else the one the CLI
    /// lists as its default. Nil until the CLI has listed its models.
    var activeModelOption: AgentModelOption? {
        if let selectedModelValue {
            return availableModelOptions.first { $0.value == selectedModelValue }
        }
        return availableModelOptions.first(where: \.isCommandLineDefault)
    }

    var isReadyForTurns: Bool {
        setupStatus == .ready
    }

    /// Checks the CLI and, when it can run, starts its session in the
    /// background so the first turn doesn't wait for it.
    func start() {
        startSetupCheck()
    }

    /// The user may have installed, logged in or updated the CLI since the
    /// last check, so anything short of ready is checked again (no restart
    /// needed). A ready agent is left alone.
    func refreshWhenPanelOpens() {
        guard setupStatus != .ready, setupStatus != .checking else { return }
        startSetupCheck()
    }

    /// Saves the model the user picked in the panel. Picking the CLI's own
    /// default entry clears the choice instead of saving its alias, so "use
    /// the CLI's default" is always nil (no `--model`), and picking it while
    /// the default already runs doesn't restart the agent's session.
    func selectModel(value modelValue: String) {
        replacedSavedModelNotice = nil
        let pickedModelOption = availableModelOptions.first { $0.value == modelValue }
        let isCommandLineDefaultPicked = pickedModelOption?.isCommandLineDefault ?? false
        applySelectedModel(value: isCommandLineDefaultPicked ? nil : modelValue)
    }

    /// Sends one turn to the agent, streaming its text through `onTextDelta`.
    /// Waits for a setup check that is still running. Cancelling the calling
    /// task interrupts the agent.
    func respond(
        to turnInput: AgentTurnInput,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        await setupCheckTask?.value
        guard let claudeCodeHarness else {
            throw AgentSetupError.agentNotReady(setupStatus)
        }
        return try await claudeCodeHarness.respond(to: turnInput, onTextDelta: onTextDelta)
    }

    /// Ends the agent's session and waits for its process to exit. Called
    /// when OpenClicky quits.
    func shutDown() async {
        isShutDown = true
        harnessStatusObservationTask?.cancel()
        harnessStatusObservationTask = nil
        let harnessToShutDown = claudeCodeHarness
        claudeCodeHarness = nil
        await harnessToShutDown?.shutDown()
    }

    // MARK: - Setup check

    private func startSetupCheck() {
        setupStatus = .checking
        setupCheckTask = Task { [weak self] in
            await self?.runSetupCheck()
        }
    }

    /// Finds the CLI, then asks it for its version and sign-in state. Only a
    /// CLI that passes all three gets a harness.
    private func runSetupCheck() async {
        let executableResolution = await AgentExecutableLocator().resolve(.claudeCode)
        guard case .found(let executableURL, let environment) = executableResolution else {
            await replaceHarness(with: nil)
            signInMethodDisplayName = nil
            setupStatus = .notInstalled
            return
        }

        do {
            let installedVersion = try await ClaudeCodeVersion.query(executableURL: executableURL, environment: environment)
            guard installedVersion.isAtLeastMinimumTestedVersion else {
                await replaceHarness(with: nil)
                signInMethodDisplayName = nil
                setupStatus = .needsUpdate(
                    installedVersion: installedVersion.description,
                    minimumTestedVersion: ClaudeCodeVersion.minimumTestedVersion.description
                )
                return
            }

            let authStatus = try await ClaudeCodeAuthStatus.query(executableURL: executableURL, environment: environment)
            signInMethodDisplayName = authStatus.authenticationMethod.displayName
            guard authStatus.isLoggedIn else {
                await replaceHarness(with: nil)
                setupStatus = .notLoggedIn
                return
            }
        } catch {
            await replaceHarness(with: nil)
            signInMethodDisplayName = nil
            setupStatus = .failed(message: String(describing: error))
            return
        }

        guard !isShutDown else { return }

        let claudeCodeHarness = ClaudeCodeHarness(configuration: .init(
            executableURL: executableURL,
            environment: environment,
            workingDirectoryURL: Self.agentWorkspaceDirectoryURL,
            modelValue: selectedModelValue,
            baseSystemPrompt: baseSystemPrompt
        ))
        await replaceHarness(with: claudeCodeHarness)
        setupStatus = .ready
        await claudeCodeHarness.start()
    }

    /// Shuts down the previous harness (it can't run turns, or it was started
    /// with an executable that may have changed) and observes the new one.
    private func replaceHarness(with newClaudeCodeHarness: ClaudeCodeHarness?) async {
        harnessStatusObservationTask?.cancel()
        harnessStatusObservationTask = nil
        let previousClaudeCodeHarness = claudeCodeHarness
        claudeCodeHarness = newClaudeCodeHarness
        await previousClaudeCodeHarness?.shutDown()

        guard let newClaudeCodeHarness else {
            availableModelOptions = []
            return
        }
        harnessStatusObservationTask = Task { [weak self] in
            for await harnessStatus in newClaudeCodeHarness.statusUpdates {
                self?.applyHarnessStatus(harnessStatus)
            }
        }
    }

    // MARK: - Harness status

    private func applyHarnessStatus(_ harnessStatus: ClaudeCodeHarnessStatus) {
        switch harnessStatus.state {
        case .failed(let failure):
            setupStatus = .failed(message: failure.description)
        case .idle, .launching, .ready, .busy:
            setupStatus = .ready
        }

        let modelOptions = harnessStatus.availableModels.map { claudeCodeModelOption in
            AgentModelOption(
                value: claudeCodeModelOption.value,
                displayName: claudeCodeModelOption.displayName,
                isListedUnderMoreModels: claudeCodeModelOption.isOverflowModel,
                isCommandLineDefault: claudeCodeModelOption.isCommandLineDefault
            )
        }
        if availableModelOptions != modelOptions {
            availableModelOptions = modelOptions
        }
        replaceSelectedModelIfNoLongerOffered()
    }

    /// A saved model can disappear (renamed, retired, or not on the user's
    /// plan). Then the CLI's own default is used and the panel says so.
    private func replaceSelectedModelIfNoLongerOffered() {
        guard let selectedModelValue,
              !availableModelOptions.isEmpty,
              !availableModelOptions.contains(where: { $0.value == selectedModelValue }) else { return }

        let commandLineDefaultDisplayName = availableModelOptions.first(where: \.isCommandLineDefault)?.displayName
            ?? "\(Self.agentDisplayName)'s default"
        replacedSavedModelNotice = "\(selectedModelValue) isn't offered any more, so \(commandLineDefaultDisplayName) is used"
        applySelectedModel(value: nil)
    }

    /// Saves the choice and restarts the agent's session with it; nil clears
    /// the saved choice so the CLI's default is used.
    private func applySelectedModel(value modelValue: String?) {
        guard modelValue != selectedModelValue else { return }
        selectedModelValue = modelValue
        if let modelValue {
            UserDefaults.standard.set(modelValue, forKey: Self.selectedModelUserDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedModelUserDefaultsKey)
        }
        guard let claudeCodeHarness else { return }
        Task {
            await claudeCodeHarness.changeModel(to: modelValue)
        }
    }
}

private extension ClaudeCodeAuthenticationMethod {
    /// How the panel names the sign-in method, or nil when signed out.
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
