//
//  AgentSetupManager.swift
//  OpenClicky
//
//  Owns the agent the user picked (Claude Code or Codex): finds its CLI,
//  checks it can run, and owns the long-running harness that answers voice
//  turns. Everything shown in the panel's Agent section (status, sign-in
//  method, models) is read from the CLI itself.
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
    /// The check or the agent's start-up failed; `message` says how, with
    /// the CLI's own error output when there is any.
    case failed(message: String)
}

enum AgentSetupError: Error {
    /// A turn was requested while the agent couldn't run one.
    case agentNotReady(AgentSetupStatus)
}

/// Runs whichever agent the user picked. The agent and each agent's model
/// are saved in UserDefaults; a model of nil means the CLI's own default.
@MainActor
final class AgentSetupManager: ObservableObject {
    private static let selectedAgentKindUserDefaultsKey = "selectedAgentKind"

    @Published private(set) var selectedAgentKind: AgentKind

    @Published private(set) var setupStatus = AgentSetupStatus.checking

    /// How the CLI is signed in ("Claude subscription", "ChatGPT", "API
    /// key"…), so the user can see which account or bill their turns go to.
    /// Nil until known.
    @Published private(set) var signInMethodDisplayName: String?

    /// The models the running CLI offers. Empty until it has listed them.
    @Published private(set) var availableModelOptions: [AgentModelOption] = []

    /// True from making the harness until it reports a state past starting
    /// (`idle` before its launch, `launching` during it): its models may
    /// still be on their way. An empty model list afterwards means the CLI
    /// listed none.
    @Published private(set) var isHarnessStarting = false

    /// The selected agent's model as the user picked it, or nil to let the
    /// CLI use its own default.
    @Published private(set) var selectedModelValue: String?

    /// Set when the saved model is no longer offered and the CLI's default was
    /// used instead; cleared when the user picks a model or another agent.
    @Published private(set) var replacedSavedModelNotice: String?

    /// The persona and rules every session of an agent starts with. Per
    /// agent, because only Claude Code sessions are told about background
    /// jobs (jobs run on Claude Code only).
    private let baseSystemPrompt: (AgentKind) -> String

    private var agentHarness: (any AgentHarness)?
    private var harnessStatusObservationTask: Task<Void, Never>?
    private var setupCheckTask: Task<Void, Never>?
    /// The latest New chat, chained on the ones before it; `respond` waits
    /// for it, so a turn never reaches the harness before it has forgotten.
    private var pendingNewConversationTask: Task<Void, Never>?
    /// Finishes when every harness replaced so far has shut down (they shut
    /// down in the background, all at once), so quitting can wait for them.
    private var replacedHarnessesShutdownTask: Task<Void, Never>?
    /// Set by `shutDown()`, so a setup check that finishes during quit
    /// doesn't start a new agent process.
    private var isShutDown = false

    /// The agent works in an empty folder of its own, so it never picks up
    /// project context from wherever OpenClicky happened to be started.
    private static let agentWorkspaceDirectoryURL = URL.applicationSupportDirectory
        .appending(path: "OpenClicky/agent-workspace", directoryHint: .isDirectory)

    /// OpenClicky's version, which Codex records as its client's version.
    private static let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"

    init(baseSystemPrompt: @escaping (AgentKind) -> String) {
        self.baseSystemPrompt = baseSystemPrompt
        let savedAgentKind = UserDefaults.standard.string(forKey: Self.selectedAgentKindUserDefaultsKey).flatMap(AgentKind.init(rawValue:))
        let selectedAgentKind = savedAgentKind ?? .claudeCode
        self.selectedAgentKind = selectedAgentKind
        self.selectedModelValue = UserDefaults.standard.string(forKey: Self.selectedModelUserDefaultsKey(for: selectedAgentKind))
    }

    /// Each agent's model is saved under its own key, so switching agents
    /// brings back the model last picked for that agent.
    private static func selectedModelUserDefaultsKey(for agentKind: AgentKind) -> String {
        "selectedModelValue.\(agentKind.rawValue)"
    }

    /// The model saved for `agentKind`, whether or not it's the selected
    /// agent, or nil for its CLI's default. Background jobs run on Claude
    /// Code with the chat's saved choice.
    func savedModelValue(for agentKind: AgentKind) -> String? {
        UserDefaults.standard.string(forKey: Self.selectedModelUserDefaultsKey(for: agentKind))
    }

    /// The model the agent runs: the user's choice, or else the one the CLI
    /// lists as its default. Nil until the CLI has listed its models.
    var activeModelOption: AgentModelOption? {
        if let selectedModelValue {
            return availableModelOptions.first { $0.value == selectedModelValue }
        }
        return availableModelOptions.first(where: \.isDefault)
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

    /// Switches to `agentKind` and saves the choice. The old agent's session
    /// ends (a turn it was running is dropped) and the new one is checked and
    /// started in the background with the model last picked for it.
    func selectAgent(_ agentKind: AgentKind) {
        guard agentKind != selectedAgentKind else { return }
        selectedAgentKind = agentKind
        UserDefaults.standard.set(agentKind.rawValue, forKey: Self.selectedAgentKindUserDefaultsKey)
        selectedModelValue = savedModelValue(for: agentKind)
        replacedSavedModelNotice = nil
        signInMethodDisplayName = nil
        replaceHarness(with: nil)
        startSetupCheck()
    }

    /// Saves the model the user picked in the panel. Picking the entry the
    /// harness marks as the default (only once it knows that is the model
    /// the CLI really runs with no choice) clears the choice instead of
    /// saving it, so "use the CLI's default" is always nil (no model is
    /// passed), and picking it while the default already runs doesn't
    /// restart the agent's session.
    func selectModel(value modelValue: String) {
        replacedSavedModelNotice = nil
        let pickedModelOption = availableModelOptions.first { $0.value == modelValue }
        let isDefaultPicked = pickedModelOption?.isDefault ?? false
        applySelectedModel(value: isDefaultPicked ? nil : modelValue)
    }

    /// New chat: the agent forgets the conversation. Its session is replaced
    /// once idle (see `AgentHarness.startNewConversation`). With no harness
    /// running there's nothing remembered to forget: the next one starts
    /// with no earlier exchanges.
    func startNewConversation() {
        guard let agentHarness else { return }
        // Chained, so New chats clicked in a row reach the harness in order.
        let previousNewConversationTask = pendingNewConversationTask
        pendingNewConversationTask = Task {
            await previousNewConversationTask?.value
            await agentHarness.startNewConversation()
        }
    }

    /// Sends one turn to the agent, streaming its text through `onTextDelta`.
    /// Waits for a setup check that is still running, including one started
    /// by switching agents while waiting. Cancelling the calling task
    /// interrupts the agent.
    func respond(
        to turnInput: AgentTurnInput,
        onTextDelta: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        var setupCheckTaskToAwait = setupCheckTask
        while let awaitedSetupCheckTask = setupCheckTaskToAwait {
            await awaitedSetupCheckTask.value
            setupCheckTaskToAwait = setupCheckTask == awaitedSetupCheckTask ? nil : setupCheckTask
        }
        // A message sent right after New chat must reach a harness that has
        // already forgotten the old conversation.
        await pendingNewConversationTask?.value
        guard let agentHarness else {
            throw AgentSetupError.agentNotReady(setupStatus)
        }
        return try await agentHarness.respond(to: turnInput, onTextDelta: onTextDelta)
    }

    /// Ends the agent's session and waits for its process to exit. Called
    /// when OpenClicky quits.
    func shutDown() async {
        isShutDown = true
        setupCheckTask?.cancel()
        harnessStatusObservationTask?.cancel()
        harnessStatusObservationTask = nil
        let harnessToShutDown = agentHarness
        agentHarness = nil
        await harnessToShutDown?.shutDown()
        await replacedHarnessesShutdownTask?.value
    }

    // MARK: - Setup check

    /// Starts a check of the selected agent, replacing any check still
    /// running (it may be for the agent the user just switched away from).
    private func startSetupCheck() {
        setupCheckTask?.cancel()
        setupStatus = .checking
        let agentKind = selectedAgentKind
        setupCheckTask = Task { [weak self] in
            await self?.runSetupCheck(for: agentKind)
        }
    }

    /// Finds the CLI, then asks it for its version and sign-in state. Only a
    /// CLI that passes all three gets a harness. A check that was replaced
    /// while it waited on the CLI leaves everything to its replacement.
    private func runSetupCheck(for agentKind: AgentKind) async {
        let executableResolution = await AgentExecutableLocator().resolve(agentKind)
        guard !Task.isCancelled else { return }
        guard case .found(let executableURL, let environment) = executableResolution else {
            showSetupProblem(.notInstalled)
            return
        }

        let setupCheckResult: AgentSetupCheckResult
        do {
            setupCheckResult = try await agentKind.checkSetup(executableURL: executableURL, environment: environment)
        } catch {
            guard !Task.isCancelled else { return }
            showSetupProblem(.failed(message: String(describing: error)))
            return
        }
        guard !Task.isCancelled else { return }

        switch setupCheckResult {
        case .needsUpdate(let installedVersion, let minimumTestedVersion):
            showSetupProblem(.needsUpdate(installedVersion: installedVersion, minimumTestedVersion: minimumTestedVersion))
        case .notLoggedIn:
            showSetupProblem(.notLoggedIn)
        case .ready(let signInMethodDisplayName):
            guard !isShutDown else { return }
            self.signInMethodDisplayName = signInMethodDisplayName
            let agentHarness = agentKind.makeHarness(
                executableURL: executableURL,
                environment: environment,
                workingDirectoryURL: Self.agentWorkspaceDirectoryURL,
                modelValue: selectedModelValue,
                baseSystemPrompt: baseSystemPrompt(agentKind),
                clientVersion: Self.appVersion
            )
            replaceHarness(with: agentHarness)
            setupStatus = .ready
            await agentHarness.start()
        }
    }

    /// The agent can't run: drops its harness and sign-in details and shows
    /// `problemStatus` instead.
    private func showSetupProblem(_ problemStatus: AgentSetupStatus) {
        replaceHarness(with: nil)
        signInMethodDisplayName = nil
        setupStatus = problemStatus
    }

    /// Swaps in a new harness (or none) and observes it. The previous one
    /// can't run turns any more, was started with an executable that may have
    /// changed, or belongs to the agent the user switched away from; it shuts
    /// down in the background so the new one starts without waiting for the
    /// old process to exit.
    private func replaceHarness(with newAgentHarness: (any AgentHarness)?) {
        harnessStatusObservationTask?.cancel()
        harnessStatusObservationTask = nil
        if let previousAgentHarness = agentHarness {
            let previousHarnessShutdownTask = Task {
                await previousAgentHarness.shutDown()
            }
            let earlierHarnessesShutdownTask = replacedHarnessesShutdownTask
            replacedHarnessesShutdownTask = Task {
                await earlierHarnessesShutdownTask?.value
                await previousHarnessShutdownTask.value
            }
        }
        agentHarness = newAgentHarness
        isHarnessStarting = newAgentHarness != nil

        guard let newAgentHarness else {
            availableModelOptions = []
            return
        }
        harnessStatusObservationTask = Task { [weak self] in
            for await harnessStatus in newAgentHarness.statusUpdates {
                self?.applyHarnessStatus(harnessStatus)
            }
        }
    }

    // MARK: - Harness status

    private func applyHarnessStatus(_ harnessStatus: AgentHarnessStatus) {
        switch harnessStatus.state {
        case .failed(let failure):
            setupStatus = .failed(message: failure.description)
        case .idle, .launching, .ready, .busy:
            setupStatus = .ready
        }
        let isHarnessStillStarting = harnessStatus.state == .idle || harnessStatus.state == .launching
        if isHarnessStarting != isHarnessStillStarting {
            isHarnessStarting = isHarnessStillStarting
        }

        if availableModelOptions != harnessStatus.availableModels {
            availableModelOptions = harnessStatus.availableModels
        }
        replaceSelectedModelIfNoLongerOffered()
    }

    /// A saved model can disappear (renamed, retired, or not on the user's
    /// plan). Then the CLI's own default is used and the panel says so.
    private func replaceSelectedModelIfNoLongerOffered() {
        guard let selectedModelValue,
              !availableModelOptions.isEmpty,
              !availableModelOptions.contains(where: { $0.value == selectedModelValue }) else { return }

        let defaultModelDisplayName = availableModelOptions.first(where: \.isDefault)?.displayName
            ?? "\(selectedAgentKind.displayName)'s default"
        replacedSavedModelNotice = "\(selectedModelValue) isn't offered any more, so \(defaultModelDisplayName) is used"
        applySelectedModel(value: nil)
    }

    /// Saves the choice for the selected agent and restarts its session with
    /// it; nil clears the saved choice so the CLI's default is used.
    private func applySelectedModel(value modelValue: String?) {
        guard modelValue != selectedModelValue else { return }
        selectedModelValue = modelValue
        let selectedModelUserDefaultsKey = Self.selectedModelUserDefaultsKey(for: selectedAgentKind)
        if let modelValue {
            UserDefaults.standard.set(modelValue, forKey: selectedModelUserDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: selectedModelUserDefaultsKey)
        }
        guard let agentHarness else { return }
        Task {
            await agentHarness.changeModel(to: modelValue)
        }
    }
}
