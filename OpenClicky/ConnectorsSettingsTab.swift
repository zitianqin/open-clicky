//
//  ConnectorsSettingsTab.swift
//  OpenClicky
//
//  Settings › Connectors: the local MCP servers background jobs can use.
//  Lists them with a switch each, and edits one at a time: name, command,
//  arguments, and environment variables, any of which can be a secret kept
//  in the Keychain and never shown again.
//

import OpenClickyCore
import SwiftUI

/// Its own view so it re-renders when the connectors or the autonomy level
/// change (SettingsView observes CompanionManager, which republishes neither).
struct ConnectorsSettingsTab: View {
    @ObservedObject var connectorsSettings: ConnectorsSettings
    @ObservedObject var jobsModel: JobsModel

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
                connectorList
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
        if jobsModel.autonomyLevelForNewJobs != .askEachTime {
            return "New jobs don't ask before each step (Jobs tab), so they don't get connectors."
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
