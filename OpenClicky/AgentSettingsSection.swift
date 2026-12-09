//
//  AgentSettingsSection.swift
//  OpenClicky
//
//  The panel's Agent section: which agent answers (Claude Code or Codex),
//  whether its CLI is ready (and what to do if it isn't), how it's signed in,
//  and which model it uses. Every list here comes from the system at runtime.
//  The voice that speaks answers is picked in the settings window.
//

import OpenClickyCore
import SwiftUI

struct AgentSettingsSection: View {
    @ObservedObject var agentSetupManager: AgentSetupManager
    @ObservedObject var buddyDictationManager: BuddyDictationManager

    /// System Settings › Keyboard, where Dictation and its languages live.
    private static let dictationSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    /// Names the CLI's own default model while the CLI hasn't listed it
    /// (once listed, the CLI's own name for its default entry is shown).
    private static let unlistedCommandLineDefaultModelDisplayName = "Default"

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("AGENT")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)

            agentStatusRow

            if agentSetupManager.setupStatus == .ready {
                if let signInMethodDisplayName = agentSetupManager.signInMethodDisplayName {
                    valueRow(systemImageName: "person.crop.circle", title: "Account") {
                        Text(signInMethodDisplayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DS.Colors.textTertiary)
                    }
                }

                modelPickerRow
            }

            if !buddyDictationManager.isOnDeviceSpeechRecognitionAvailable {
                PanelLinkButton(
                    title: "Turn on Dictation and download your language in System Settings",
                    color: DS.Colors.warning
                ) {
                    openSystemSettings(Self.dictationSettingsURL)
                }
                .padding(.leading, 24)
                .padding(.bottom, 4)
            }
        }
    }

    // MARK: - Status

    private var agentStatusRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(isAgentStatusAProblem ? DS.Colors.warning : DS.Colors.textTertiary)
                        .frame(width: 16)

                    agentPicker
                }

                Spacer()

                agentStatusBadge
            }

            if let agentStatusHintText {
                Text(agentStatusHintText)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, 24)
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var agentStatusBadge: some View {
        switch agentSetupManager.setupStatus {
        case .checking:
            Text("Checking…")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        case .ready:
            HStack(spacing: 4) {
                Circle()
                    .fill(DS.Colors.success)
                    .frame(width: 6, height: 6)
                Text("Ready")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.success)
            }
        case .notInstalled:
            problemBadge("Not installed")
        case .notLoggedIn:
            problemBadge("Not logged in")
        case .needsUpdate:
            problemBadge("Needs update")
        case .failed:
            problemBadge("Couldn't start")
        }
    }

    private func problemBadge(_ problemText: String) -> some View {
        Text(problemText)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(DS.Colors.warning)
    }

    private var isAgentStatusAProblem: Bool {
        switch agentSetupManager.setupStatus {
        case .checking, .ready:
            return false
        case .notInstalled, .notLoggedIn, .needsUpdate, .failed:
            return true
        }
    }

    /// The one-line fix for a status that isn't ready.
    private var agentStatusHintText: String? {
        let selectedAgentKind = agentSetupManager.selectedAgentKind
        switch agentSetupManager.setupStatus {
        case .checking, .ready:
            return nil
        case .notInstalled:
            return selectedAgentKind.installHint
        case .notLoggedIn:
            return selectedAgentKind.loginHint
        case .needsUpdate(let installedVersion, let minimumTestedVersion):
            return "\(installedVersion) is older than \(minimumTestedVersion). \(selectedAgentKind.updateHint)"
        case .failed(let message):
            return message
        }
    }

    // MARK: - Agent

    /// The agent's name, as a menu that switches to the other agent. The
    /// section header already says this is the agent, so the name is the
    /// row's only label.
    private var agentPicker: some View {
        PanelMenu(selectedOptionDisplayName: agentSetupManager.selectedAgentKind.displayName) {
            Picker("Agent", selection: selectedAgentKindBinding) {
                ForEach(AgentKind.allCases) { agentKind in
                    Text(agentKind.displayName).tag(agentKind)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }

    private var selectedAgentKindBinding: Binding<AgentKind> {
        Binding(
            get: { agentSetupManager.selectedAgentKind },
            set: { agentSetupManager.selectAgent($0) }
        )
    }

    // MARK: - Model

    private var modelPickerRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            valueRow(systemImageName: "cpu", title: "Model") {
                if agentSetupManager.availableModelOptions.isEmpty {
                    // The CLI hasn't listed its models yet (or can't), so it
                    // runs the saved model or its own default.
                    Text(selectedModelDisplayName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                } else {
                    PanelMenu(selectedOptionDisplayName: selectedModelDisplayName) {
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
                    }
                }
            }

            if let replacedSavedModelNotice = agentSetupManager.replacedSavedModelNotice {
                Text(replacedSavedModelNotice)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 24)
            }
        }
    }

    private var selectedModelValueBinding: Binding<String> {
        Binding(
            get: { agentSetupManager.activeModelOption?.value ?? "" },
            set: { agentSetupManager.selectModel(value: $0) }
        )
    }

    /// The listed name of the model the agent runs; while it isn't listed,
    /// the saved model's value or the placeholder for the CLI's default.
    private var selectedModelDisplayName: String {
        agentSetupManager.activeModelOption?.displayName
            ?? agentSetupManager.selectedModelValue
            ?? Self.unlistedCommandLineDefaultModelDisplayName
    }

    // MARK: - Shared row pieces

    private func valueRow<ValueContent: View>(
        systemImageName: String,
        title: String,
        @ViewBuilder valueContent: () -> ValueContent
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: systemImageName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            valueContent()
        }
        .padding(.vertical, 4)
    }

    private func openSystemSettings(_ systemSettingsURL: URL?) {
        guard let systemSettingsURL else { return }
        NSWorkspace.shared.open(systemSettingsURL)
    }
}
