//
//  ConnectorsSettingsTab.swift
//  OpenClicky
//
//  Settings › Connectors: the local MCP servers background jobs can use.
//  First the built-in Mac apps connector with a switch per group, then the
//  user's connectors with a switch each, edited one at a time: name,
//  command, arguments, and environment variables, any of which can be a
//  secret kept in the Keychain and never shown again.
//

import AppKit
import OpenClickyCore
import SwiftUI

/// Its own view so it re-renders when the connectors or the autonomy level
/// change (SettingsView observes CompanionManager, which republishes neither).
struct ConnectorsSettingsTab: View {
    @ObservedObject var connectorsSettings: ConnectorsSettings
    @ObservedObject var macAppsConnectorSettings: MacAppsConnectorSettings
    @ObservedObject var jobsModel: JobsModel

    /// Why new jobs get no connector, Mac apps included, while Jobs › Autonomy isn't
    /// "Ask me each time" (`JobAutonomyLevel.canHaveConnectors`), shown once at the
    /// top of the tab.
    static let connectorsNeedAskingLine = "New jobs don't ask before each step (Jobs tab), so they don't get connectors."

    /// The connector being added or edited; nil shows the list.
    @State private var connectorDraft: ConnectorDraft?
    /// Why the last save, removal or switch didn't happen, until the next try.
    @State private var failureDescription: String?
    /// While a Keychain write runs (it can wait on a prompt), so a second
    /// click can't start another.
    @State private var isWritingToKeychain = false

    /// About five connector rows before the list scrolls.
    private static let connectorListMaximumHeight: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let connectorDraft = Binding($connectorDraft) {
                ConnectorEditor(
                    connectorDraft: connectorDraft,
                    isWritingToKeychain: isWritingToKeychain,
                    failureDescription: failureDescription,
                    save: saveDraft,
                    cancel: {
                        self.connectorDraft = nil
                        failureDescription = nil
                    },
                    remove: removeDraftConnector
                )
            } else {
                // Once, above both sections: the level keeps every connector, Mac apps
                // included, from new jobs.
                if !jobsModel.autonomyLevelForNewJobs.canHaveConnectors {
                    Text(Self.connectorsNeedAskingLine)
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 6)
                }

                MacAppsConnectorSection(macAppsConnectorSettings: macAppsConnectorSettings)

                Divider()
                    .background(DS.Colors.borderSubtle)
                    .padding(.vertical, 4)

                connectorList

                // Measured (spike R1): every process OpenClicky starts is given
                // its permissions, and that covers Accessibility and Screen
                // Recording too, so a connector program could control or
                // record the screen, not only read data (M5 S4 review).
                Text("Connectors and the jobs that start them run with all of OpenClicky's permissions, including Accessibility and Screen Recording.")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
        }
    }

    private var connectorList: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsRow(
                systemImageName: "point.3.connected.trianglepath.dotted",
                // The tab already says "Connectors"; this row adds one.
                title: "New connector",
                hintText: listHintText,
                isHintAFailure: failureDescription != nil || connectorsSettings.savedConnectorsReadFailureDescription != nil
            ) {
                // Nothing can be added while the saved list is unreadable.
                SettingsSecondaryButton(title: "Add", isEnabled: connectorsSettings.savedConnectorsReadFailureDescription == nil) {
                    failureDescription = nil
                    connectorDraft = .newConnector()
                }
                .accessibilityLabel("Add connector")
            }

            if !connectorsSettings.savedConnectors.isEmpty {
                Divider()
                    .background(DS.Colors.borderSubtle)
                    .padding(.vertical, 4)

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(connectorsSettings.savedConnectors) { savedConnector in
                            ConnectorSettingsRow(
                                savedConnector: savedConnector,
                                isOn: Binding(
                                    get: { savedConnector.isEnabled },
                                    set: { failureDescription = connectorsSettings.setConnector(savedConnector.id, enabled: $0) }
                                ),
                                edit: {
                                    failureDescription = nil
                                    connectorDraft = ConnectorDraft(editing: savedConnector.connector)
                                }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: Self.connectorListMaximumHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A failure first; otherwise what decides whether jobs get connectors.
    private var listHintText: String {
        if let failureDescription {
            return failureDescription
        }
        if let savedConnectorsReadFailureDescription = connectorsSettings.savedConnectorsReadFailureDescription {
            return savedConnectorsReadFailureDescription
        }
        return "New jobs get the ones that are on, and ask you before every connector call."
    }

    private func saveDraft() {
        guard let connectorDraft, !isWritingToKeychain else { return }
        isWritingToKeychain = true
        Task {
            let saveFailureDescription = await connectorsSettings.save(connectorDraft)
            isWritingToKeychain = false
            failureDescription = saveFailureDescription
            if saveFailureDescription == nil {
                self.connectorDraft = nil
            }
        }
    }

    private func removeDraftConnector() {
        guard let connectorDraft, !connectorDraft.isNew, !isWritingToKeychain else { return }
        isWritingToKeychain = true
        Task {
            let removalFailureDescription = await connectorsSettings.remove(connectorDraft.connectorID)
            isWritingToKeychain = false
            failureDescription = removalFailureDescription
            if removalFailureDescription == nil {
                self.connectorDraft = nil
            }
        }
    }
}

/// The built-in Mac apps connector: a header, then one switch per group, each
/// asking for its permission when turned on, with a status line while it's on
/// without access; under Files, the switch for Desktop, Documents and
/// Downloads.
private struct MacAppsConnectorSection: View {
    @ObservedObject var macAppsConnectorSettings: MacAppsConnectorSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(MacAppsConnector.displayName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)

            if macAppsConnectorSettings.isHelperMissing {
                Text("This copy of OpenClicky is missing the Mac apps helper, so jobs can't use it.")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
            }

            // The browser group's switch is on the Browser tab.
            ForEach(MacToolGroup.allCases.filter { !$0.isBrowserGroup }, id: \.self) { toolGroup in
                groupRow(toolGroup)
                if toolGroup == .files && macAppsConnectorSettings.enabledGroups.contains(.files) {
                    consentFoldersRow
                        .padding(.leading, SettingsRowLayout.hintLeadingInset)
                }
            }

            // A job that gets Mac apps runs without Claude Code's --safe-mode, like any
            // connector job, so an organisation's Claude Code plugins load and the job's
            // lockdown check stops it (plan Revision 1 item 8).
            Text("A job gets only the groups it asks for, and only when the work needs them. A job using Mac apps runs without Claude Code's safe mode, so on a Mac whose organisation installs Claude Code plugins it stops as it starts.")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func groupRow(_ toolGroup: MacToolGroup) -> some View {
        let accessLine = accessStatusLine(for: toolGroup)
        return VStack(alignment: .leading, spacing: 0) {
            SettingsToggleRow(
                systemImageName: toolGroup.settingsSystemImageName,
                title: toolGroup.displayName,
                isOn: Binding(
                    get: { macAppsConnectorSettings.enabledGroups.contains(toolGroup) },
                    set: { macAppsConnectorSettings.setGroup(toolGroup, enabled: $0) }
                ),
                hintText: accessLine ?? toolGroup.whatJobsCanDo,
                isHintAFailure: accessLine != nil && macAppsConnectorSettings.groupBeingAskedAbout != toolGroup
            )
            if let accessFixLink = accessFixLink(for: toolGroup) {
                PanelLinkButton(title: accessFixLink.title, color: DS.Colors.blue400, action: accessFixLink.action)
                    .padding(.leading, SettingsRowLayout.hintLeadingInset)
                    .padding(.bottom, 4)
            }
        }
    }

    /// Nil while the switch is off, the group needs no permission, or access
    /// is granted.
    private func accessStatusLine(for toolGroup: MacToolGroup) -> String? {
        guard macAppsConnectorSettings.enabledGroups.contains(toolGroup),
              let accessState = macAppsConnectorSettings.accessStatesByGroup[toolGroup] else { return nil }
        switch accessState {
        case .granted:
            return nil
        case .notAsked:
            return macAppsConnectorSettings.groupBeingAskedAbout == toolGroup
                ? "Waiting for your answer"
                : "OpenClicky hasn't been allowed to use \(toolGroup.displayName) yet"
        case .denied:
            return "OpenClicky isn't allowed to use \(toolGroup.displayName)"
        case .restricted:
            return "\(toolGroup.displayName) access is restricted on this Mac"
        }
    }

    /// Restricted access is set by a profile or Screen Time, so there's
    /// nothing to link to.
    private func accessFixLink(for toolGroup: MacToolGroup) -> (title: String, action: () -> Void)? {
        guard macAppsConnectorSettings.enabledGroups.contains(toolGroup),
              let accessState = macAppsConnectorSettings.accessStatesByGroup[toolGroup] else { return nil }
        switch accessState {
        case .notAsked where macAppsConnectorSettings.groupBeingAskedAbout == nil:
            return ("Allow access", { macAppsConnectorSettings.requestAccessFromUserClick(to: toolGroup) })
        case .denied:
            return ("Open System Settings", { Self.openPrivacySettings(for: toolGroup) })
        case .notAsked, .restricted, .granted:
            return nil
        }
    }

    /// Desktop, Documents and Downloads. Whether OpenClicky may read them
    /// can't be checked without asking, so this switch asks once, when it's
    /// turned on, and the hint says so.
    private var consentFoldersRow: some View {
        let notAllowedFolderNames = macAppsConnectorSettings.consentFolderNamesNotAllowed
        let hintText: String
        if macAppsConnectorSettings.isAskingAboutConsentFolders {
            hintText = "Waiting for your answers"
        } else if !notAllowedFolderNames.isEmpty {
            hintText = "OpenClicky isn't allowed to read \(ListFormatter.localizedString(byJoining: notAllowedFolderNames)). Allow it in System Settings, then turn this off and on."
        } else {
            hintText = "Turning this on asks macOS for each folder. OpenClicky can't check again later without asking, so after a change in System Settings, turn this off and on."
        }
        return VStack(alignment: .leading, spacing: 0) {
            SettingsToggleRow(
                systemImageName: "folder",
                title: "Desktop, Documents and Downloads",
                isOn: Binding(
                    get: { macAppsConnectorSettings.isConsentFolderReadingEnabled },
                    set: { macAppsConnectorSettings.setConsentFolderReading(enabled: $0) }
                ),
                hintText: hintText,
                isHintAFailure: !notAllowedFolderNames.isEmpty && !macAppsConnectorSettings.isAskingAboutConsentFolders
            )
            if !notAllowedFolderNames.isEmpty && !macAppsConnectorSettings.isAskingAboutConsentFolders {
                PanelLinkButton(title: "Open System Settings", color: DS.Colors.blue400) {
                    Self.openPrivacySettings(for: .files)
                }
                .padding(.leading, SettingsRowLayout.hintLeadingInset)
                .padding(.bottom, 4)
            }
        }
    }

    private static func openPrivacySettings(for toolGroup: MacToolGroup) {
        if let privacySettingsURL = MacAppsConnectorSettings.privacySettingsURL(for: toolGroup) {
            NSWorkspace.shared.open(privacySettingsURL)
        }
    }
}

/// One saved connector: its name over its command, Edit, and a switch.
private struct ConnectorSettingsRow: View {
    let savedConnector: SavedConnector
    let isOn: Binding<Bool>
    let edit: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(savedConnector.connector.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                    .lineLimit(1)
                Text(savedConnector.connector.executablePath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            SettingsSecondaryButton(title: "Edit", isEnabled: true, action: edit)
                .accessibilityLabel("Edit \(savedConnector.connector.displayName)")

            Toggle(savedConnector.connector.displayName, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .tint(DS.Colors.accent)
                .pointerCursor()
        }
        .padding(.vertical, 6)
    }
}

/// The add and edit form. A secret's field is always empty: a saved secret
/// is never read back, only replaced (type a new value) or kept (leave it).
private struct ConnectorEditor: View {
    @Binding var connectorDraft: ConnectorDraft
    let isWritingToKeychain: Bool
    let failureDescription: String?
    let save: () -> Void
    let cancel: () -> Void
    let remove: () -> Void

    private static let fieldLabelWidth: CGFloat = 80
    private static let argumentsMaximumVisibleLineCount = 5
    private static let variableNameFieldWidth: CGFloat = 110

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            labelledField("Name") {
                ConnectorTextField(placeholder: "Notes", text: $connectorDraft.displayName)
                    .accessibilityLabel("Name")
            }
            labelledField("Command") {
                ConnectorTextField(placeholder: "/usr/local/bin/notes-mcp", text: $connectorDraft.executablePath, isMonospaced: true)
                    .accessibilityLabel("Command")
            }
            labelledField("Arguments") {
                ConnectorTextField(
                    placeholder: "One per line",
                    text: $connectorDraft.argumentsText,
                    isMonospaced: true,
                    lineLimit: 1...Self.argumentsMaximumVisibleLineCount
                )
                .accessibilityLabel("Arguments, one per line")
            }

            Text("Environment")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)

            ForEach($connectorDraft.environmentRows) { $environmentRow in
                ConnectorEnvironmentRowEditor(
                    environmentRow: $environmentRow,
                    variableNameFieldWidth: Self.variableNameFieldWidth,
                    remove: {
                        connectorDraft.environmentRows.removeAll { $0.id == environmentRow.id }
                    }
                )
            }

            SettingsSecondaryButton(title: "Add variable", isEnabled: true) {
                connectorDraft.environmentRows.append(ConnectorDraft.EnvironmentRow())
            }

            if let failureDescription {
                Text(failureDescription)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if !connectorDraft.isNew {
                    SettingsSecondaryButton(title: "Remove", isEnabled: !isWritingToKeychain, action: remove)
                        .accessibilityLabel("Remove connector")
                }
                Spacer()
                SettingsSecondaryButton(title: "Cancel", isEnabled: !isWritingToKeychain, action: cancel)
                SettingsSecondaryButton(title: "Save", isEnabled: !isWritingToKeychain, action: save)
                    .accessibilityLabel("Save connector")
            }
            .padding(.top, 4)
        }
    }

    private func labelledField(_ label: String, @ViewBuilder field: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(width: Self.fieldLabelWidth, alignment: .leading)
                .accessibilityHidden(true)
            field()
        }
    }
}

/// One environment variable: name, value (a secure field when it's a
/// secret), the Secret switch, and a remove button.
private struct ConnectorEnvironmentRowEditor: View {
    @Binding var environmentRow: ConnectorDraft.EnvironmentRow
    let variableNameFieldWidth: CGFloat
    let remove: () -> Void

    @State private var isHoveringRemove = false

    var body: some View {
        HStack(spacing: 6) {
            ConnectorTextField(placeholder: "NAME", text: $environmentRow.name, isMonospaced: true)
                .frame(width: variableNameFieldWidth)
                .accessibilityLabel("Variable name")

            if environmentRow.isSecret {
                ConnectorSecureField(
                    placeholder: environmentRow.hasSavedSecret ? "Saved" : "Value",
                    text: $environmentRow.value
                )
                .accessibilityLabel(environmentRow.hasSavedSecret ? "Secret value of \(environmentRow.name), saved; type to replace" : "Secret value of \(environmentRow.name)")
            } else {
                ConnectorTextField(placeholder: "Value", text: $environmentRow.value, isMonospaced: true)
                    .accessibilityLabel("Value of \(environmentRow.name)")
            }

            Toggle("Secret", isOn: Binding(
                get: { environmentRow.isSecret },
                set: { isSecret in
                    environmentRow.isSecret = isSecret
                    // A plain value turned secret would otherwise be saved to
                    // the Keychain without the user typing it as a secret; a
                    // secret turned plain must not show the typed secret.
                    environmentRow.value = ""
                }
            ))
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .font(.system(size: 11))
            .foregroundColor(DS.Colors.textSecondary)
            .pointerCursor()
            .accessibilityLabel("\(environmentRow.name.isEmpty ? "Variable" : environmentRow.name) is secret, kept in the Keychain")

            Button(action: remove) {
                Image(systemName: "minus.circle")
                    .font(.system(size: 12))
                    .foregroundColor(isHoveringRemove ? DS.Colors.textSecondary : DS.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .onHover { isHoveringRemove = $0 }
            .pointerCursor()
            .accessibilityLabel("Remove \(environmentRow.name.isEmpty ? "variable" : environmentRow.name)")
        }
    }
}

/// The tab's text field look: plain field on a subtle rounded background.
private struct ConnectorTextField: View {
    let placeholder: String
    @Binding var text: String
    var isMonospaced = false
    var lineLimit: ClosedRange<Int> = 1...1

    var body: some View {
        TextField(placeholder, text: $text, axis: lineLimit.upperBound > 1 ? .vertical : .horizontal)
            .lineLimit(lineLimit)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: isMonospaced ? .monospaced : .default))
            .foregroundColor(DS.Colors.textPrimary)
            .autocorrectionDisabled()
            .modifier(ConnectorFieldBackground())
    }
}

private struct ConnectorSecureField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        SecureField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundColor(DS.Colors.textPrimary)
            .modifier(ConnectorFieldBackground())
    }
}

private struct ConnectorFieldBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                    .fill(DS.Colors.surfaceSelected)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 1)
            )
    }
}

/// Each Mac apps group's row in Settings: its icon and what jobs can do with it.
/// The browser group's row is Read pages on the Browser tab.
extension MacToolGroup {
    /// Calendar's says it adds events: its permission prompt only mentions
    /// reading, and macOS doesn't ask again before a write (M5 S4 review).
    var whatJobsCanDo: String {
        switch self {
        case .calendar: return "Jobs can read your events and add new ones."
        case .reminders: return "Jobs can list, add and complete reminders."
        case .contacts: return "Jobs can look up names, emails and phone numbers."
        case .files: return "Jobs can search with Spotlight and copy a file they found."
        case .browserRead: return "Jobs can list the tabs you share in the extension and read one's text. They ask you before every read."
        }
    }

    var settingsSystemImageName: String {
        switch self {
        case .calendar: return "calendar"
        case .reminders: return "checklist"
        case .contacts: return "person.crop.circle"
        case .files: return "doc.text.magnifyingglass"
        case .browserRead: return "doc.text"
        }
    }
}
