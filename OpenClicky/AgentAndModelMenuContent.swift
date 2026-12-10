//
//  AgentAndModelMenuContent.swift
//  OpenClicky
//
//  The one menu that picks the agent (Claude Code or Codex) and its model,
//  shared by the menu panel's Agent section and the shelf's composer, so
//  both offer exactly the same choices. Nothing in it is hardcoded: the
//  agents are `AgentKind.allCases` and the models are whatever the running
//  CLI lists, live.
//

import OpenClickyCore
import SwiftUI

extension AgentSetupStatus {
    /// The status in a few words, for the panel's badge and the switcher.
    var shortDisplayText: String {
        switch self {
        case .checking: return "Checking…"
        case .ready: return "Ready"
        case .notInstalled: return "Not installed"
        case .notLoggedIn: return "Not logged in"
        case .needsUpdate: return "Needs update"
        case .failed: return "Couldn't start"
        }
    }
}

/// The menu's items: the agents, then the selected agent's models. Picking
/// an agent switches to it (which starts a new chat, D3); picking a model
/// keeps the chat (the harness carries its memory into the new session).
/// Only the selected agent's status is known (checking another one would
/// launch its CLI), so it is the only one with a status beside its name.
struct AgentAndModelMenuContent: View {
    @ObservedObject var agentSetupManager: AgentSetupManager

    /// Names the CLI's own default model while the CLI hasn't listed it
    /// (once listed, the CLI's own name for its default entry is shown).
    private static let unlistedCommandLineDefaultModelDisplayName = "Default"
    /// Shown while the agent is being checked or its session is starting,
    /// before its CLI has listed its models.
    private static let loadingModelsText = "Loading models…"

    /// "<agent> · <model>" while the agent is ready, else just the agent:
    /// the label of every menu button that opens this menu.
    static func menuLabel(for agentSetupManager: AgentSetupManager) -> String {
        let agentDisplayName = agentSetupManager.selectedAgentKind.displayName
        guard agentSetupManager.setupStatus == .ready else { return agentDisplayName }
        return "\(agentDisplayName) · \(selectedModelDisplayName(for: agentSetupManager))"
    }

    /// The listed name of the model the agent runs; while it isn't listed,
    /// the saved model's value or the placeholder for the CLI's default.
    static func selectedModelDisplayName(for agentSetupManager: AgentSetupManager) -> String {
        agentSetupManager.activeModelOption?.displayName
            ?? agentSetupManager.selectedModelValue
            ?? unlistedCommandLineDefaultModelDisplayName
    }

    var body: some View {
        Section("Agent") {
            Picker("Agent", selection: selectedAgentKindBinding) {
                ForEach(AgentKind.allCases) { agentKind in
                    Text(agentMenuItemTitle(for: agentKind)).tag(agentKind)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        Section("Model") {
            modelItems
        }
    }

    private func agentMenuItemTitle(for agentKind: AgentKind) -> String {
        guard agentKind == agentSetupManager.selectedAgentKind,
              agentSetupManager.setupStatus != .ready
        else { return agentKind.displayName }
        return "\(agentKind.displayName) (\(agentSetupManager.setupStatus.shortDisplayText))"
    }

    @ViewBuilder
    private var modelItems: some View {
        switch agentSetupManager.setupStatus {
        case .checking:
            // A newly picked agent's CLI is being checked and its session
            // started; its models arrive with the session.
            Text(Self.loadingModelsText)
        case .ready where agentSetupManager.availableModelOptions.isEmpty && agentSetupManager.isHarnessStarting:
            Text(Self.loadingModelsText)
        case .ready where agentSetupManager.availableModelOptions.isEmpty:
            // The session started without a list (Claude Code's handshake
            // listed none, or Codex's `model/list` failed), so the CLI runs
            // the saved model or its own default: named, not pickable. A
            // menu shows a `Text` as a disabled item.
            Text(Self.selectedModelDisplayName(for: agentSetupManager))
        case .ready:
            Picker("Model", selection: selectedModelValueBinding) {
                ForEach(agentSetupManager.availableModelOptions.filter { !$0.isOverflow }) { modelOption in
                    Text(modelOption.displayName).tag(modelOption.value)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()

            let moreModelOptions = agentSetupManager.availableModelOptions.filter(\.isOverflow)
            if !moreModelOptions.isEmpty {
                Menu("More models") {
                    Picker("More models", selection: selectedModelValueBinding) {
                        ForEach(moreModelOptions) { modelOption in
                            Text(modelOption.displayName).tag(modelOption.value)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
        case .notInstalled, .notLoggedIn, .needsUpdate, .failed:
            // The fix is in the menu panel's Agent section, which says it in full.
            Text(agentSetupManager.setupStatus.shortDisplayText)
        }
    }

    private var selectedAgentKindBinding: Binding<AgentKind> {
        Binding(
            get: { agentSetupManager.selectedAgentKind },
            set: { agentSetupManager.selectAgent($0) }
        )
    }

    /// Picking the entry marked as the CLI's default clears the saved choice
    /// (`AgentSetupManager.selectModel`).
    private var selectedModelValueBinding: Binding<String> {
        Binding(
            get: { agentSetupManager.activeModelOption?.value ?? "" },
            set: { agentSetupManager.selectModel(value: $0) }
        )
    }
}
