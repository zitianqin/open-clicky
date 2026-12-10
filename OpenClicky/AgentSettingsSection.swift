//
//  AgentSettingsSection.swift
//  OpenClicky
//
//  The panel's Agent section: which agent answers (Claude Code or Codex) and
//  which model it uses (one menu, `AgentAndModelMenuContent`, shared with the
//  shelf's composer), whether its CLI is ready (and what to do if it isn't)
//  and how it's signed in. Every list here comes from the system at runtime.
//  The voice that speaks answers is picked in the settings window.
//

import OpenClickyCore
import SwiftUI

struct AgentSettingsSection: View {
    @ObservedObject var agentSetupManager: AgentSetupManager
    @ObservedObject var speechRecognitionSettings: SpeechRecognitionSettings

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

                if let replacedSavedModelNotice = agentSetupManager.replacedSavedModelNotice {
                    Text(replacedSavedModelNotice)
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 24)
                }
            }

            if !speechRecognitionSettings.isOnDeviceRecognitionAvailable {
                PanelLinkButton(
                    title: "Turn on Dictation and download your language in System Settings",
                    color: DS.Colors.warning
                ) {
                    openSystemSettings(SpeechRecognitionSettings.dictationSystemSettingsURL)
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

                    agentAndModelMenu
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
            Text(agentSetupManager.setupStatus.shortDisplayText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        case .ready:
            HStack(spacing: 4) {
                Circle()
                    .fill(DS.Colors.success)
                    .frame(width: 6, height: 6)
                Text(agentSetupManager.setupStatus.shortDisplayText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.success)
            }
        case .notInstalled, .notLoggedIn, .needsUpdate, .failed:
            Text(agentSetupManager.setupStatus.shortDisplayText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.warning)
        }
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

    // MARK: - Agent and model

    /// "<agent> · <model>" as a menu that switches either. The section header
    /// already says this is the agent, so the label is the row's only text.
    /// Capped so a long model name can't push the status badge out.
    private var agentAndModelMenu: some View {
        PanelMenu(
            selectedOptionDisplayName: AgentAndModelMenuContent.menuLabel(for: agentSetupManager),
            maximumWidth: Self.agentAndModelMenuMaximumWidth
        ) {
            AgentAndModelMenuContent(agentSetupManager: agentSetupManager)
        }
        .accessibilityLabel("Agent and model")
        .accessibilityValue(AgentAndModelMenuContent.menuLabel(for: agentSetupManager))
    }

    /// The panel is 320 wide less its padding; this leaves room for the
    /// terminal icon and the widest status badge beside the menu.
    private static let agentAndModelMenuMaximumWidth: CGFloat = 190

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
