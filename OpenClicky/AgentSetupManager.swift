//
//  AgentSetupManager.swift
//  OpenClicky
//
//  Finds the user's agent CLI, checks it can run, and owns the long-running
//  harness that answers voice turns. Everything shown in the panel's Agent
//  section (status, sign-in method, models) is read from the CLI itself.
//

import Combine
import Foundation
import OpenClickyCore

/// The agent CLIs OpenClicky can talk through. Each kind knows how to name
/// itself and how to tell the user to fix its setup; the manager's public
/// surface is the same for every kind, so another CLI slots in as a new case.
enum AgentKind: String {
    case claudeCode

    var displayName: String {
        switch self {
        case .claudeCode:
            return "Claude Code"
        }
    }

    var commandLineTool: AgentCommandLineTool {
        switch self {
        case .claudeCode:
            return .claudeCode
        }
    }

    /// Shown under the status line when the CLI can't be found.
    var installHint: String {
        switch self {
        case .claudeCode:
            return "Install it with: curl -fsSL https://claude.ai/install.sh | bash"
        }
    }

    /// Shown when the CLI is installed but signed out.
    var loginHint: String {
        switch self {
        case .claudeCode:
            return "Run claude in Terminal once to log in"
        }
    }

    /// Shown when the installed CLI is older than the oldest version tested.
    var updateHint: String {
        switch self {
        case .claudeCode:
            return "Run claude update in Terminal"
        }
    }

    /// The model picked when nothing (or nothing still offered) was chosen.
    /// The only model name in the app: a spoken companion is latency-bound,
    /// and Sonnet answers screenshots quickly and well. If a future CLI stops
    /// offering it, the CLI's own first listed model is used instead.
    var preferredDefaultModelValue: String {
        switch self {
        case .claudeCode:
            return "sonnet"
        }
    }

    fileprivate var selectedModelUserDefaultsKey: String {
        "selectedModelValue.\(rawValue)"
    }
}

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

/// A model the agent CLI offers, in the agent-neutral shape the panel shows.
struct AgentModelOption: Identifiable, Equatable {
    /// What the CLI is started with, for example "sonnet".
    let value: String
    let displayName: String
    /// Older and pinned versions, which the panel tucks under "More models".
    let isListedUnderMoreModels: Bool

    var id: String { value }
}

enum AgentSetupError: Error {
    /// A turn was requested while the agent couldn't run one.
    case agentNotReady(AgentSetupStatus)
}

@MainActor
final class AgentSetupManager: ObservableObject {
    let agentKind = AgentKind.claudeCode

    @Published private(set) var setupStatus = AgentSetupStatus.checking

    /// How the CLI is signed in ("Claude subscription", "API key"…), so the
    /// user can see which account or bill their turns go to. Nil until known.
    @Published private(set) var signInMethodDisplayName: String?

    /// The models the running CLI offers. Empty until its first handshake.
    @Published private(set) var availableModelOptions: [AgentModelOption] = []

    @Published private(set) var selectedModelValue: String

    /// Set when the saved model is no longer offered and the default was used
    /// instead; cleared when the user picks a model.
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
        self.selectedModelValue = UserDefaults.standard.string(forKey: agentKind.selectedModelUserDefaultsKey)
            ?? agentKind.preferredDefaultModelValue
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

    func selectModel(value modelValue: String) {
        replacedSavedModelNotice = nil
        applySelectedModel(value: modelValue)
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
        let executableResolution = await AgentExecutableLocator().resolve(agentKind.commandLineTool)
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
                isListedUnderMoreModels: claudeCodeModelOption.isOverflowModel
            )
        }
        if availableModelOptions != modelOptions {
            availableModelOptions = modelOptions
        }
        replaceSelectedModelIfNoLongerOffered()
    }

    /// A saved model can disappear (renamed, retired, or not on the user's
    /// plan). Then the default is used and the panel says so.
    private func replaceSelectedModelIfNoLongerOffered() {
        guard !availableModelOptions.isEmpty,
              !availableModelOptions.contains(where: { $0.value == selectedModelValue }) else { return }

        let fallbackModelOption = availableModelOptions.first { $0.value == agentKind.preferredDefaultModelValue }
            ?? availableModelOptions[0]
        replacedSavedModelNotice = "\(selectedModelValue) isn't offered any more, so \(fallbackModelOption.displayName) is used"
        applySelectedModel(value: fallbackModelOption.value)
    }

    private func applySelectedModel(value modelValue: String) {
        guard modelValue != selectedModelValue else { return }
        selectedModelValue = modelValue
        UserDefaults.standard.set(modelValue, forKey: agentKind.selectedModelUserDefaultsKey)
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
