//
//  ConnectorsSettings.swift
//  OpenClicky
//
//  The connectors (local MCP servers) background jobs can use, as set up in
//  Settings › Connectors. New jobs that ask before each step get a snapshot
//  of the enabled ones; the chat agent only learns their names, through the
//  abilities block (`JobAbilitiesBlock`). Secret values live only in the
//  Keychain (`ConnectorSecretKeychain`).
//

import Combine
import Foundation
import OpenClickyCore
import os

/// One saved connector and whether new jobs get it. Nonisolated so a job's
/// turn can read the saved list off the main actor (`SavedConnectorLookup`).
nonisolated struct SavedConnector: Codable, Equatable, Identifiable, Sendable {
    var connector: JobConnector
    var isEnabled: Bool

    var id: JobConnectorID { connector.id }
}

/// What the Connectors tab edits: a new connector, or a copy of a saved one.
/// A secret row's value is only what the user typed this time; a saved
/// secret is never read back into it.
struct ConnectorDraft: Equatable {
    struct EnvironmentRow: Equatable, Identifiable {
        let id = UUID()
        var name = ""
        var isSecret = false
        /// The plain value, or a new secret typed in this edit.
        var value = ""
        /// The secret already in the Keychain under this row's name when the
        /// edit began, kept unless the user types a new one.
        var hasSavedSecret = false
    }

    let connectorID: JobConnectorID
    var displayName = ""
    var executablePath = ""
    /// One argument per line, so no quoting rules are needed.
    var argumentsText = ""
    var environmentRows: [EnvironmentRow] = []
    let isNew: Bool

    static func newConnector() -> ConnectorDraft {
        ConnectorDraft(connectorID: JobConnectorID(uuid: UUID()), isNew: true)
    }

    init(connectorID: JobConnectorID, isNew: Bool) {
        self.connectorID = connectorID
        self.isNew = isNew
    }

    init(editing connector: JobConnector) {
        connectorID = connector.id
        isNew = false
        displayName = connector.displayName
        executablePath = connector.executablePath
        argumentsText = connector.arguments.joined(separator: "\n")
        environmentRows = connector.environmentVariables.map { environmentVariable in
            switch environmentVariable.value {
            case .plain(let plainValue):
                return EnvironmentRow(name: environmentVariable.name, isSecret: false, value: plainValue)
            case .keychainSecret:
                return EnvironmentRow(name: environmentVariable.name, isSecret: true, value: "", hasSavedSecret: true)
            }
        }
    }

    /// Each line one argument; a trailing empty line is the editor's, not an argument.
    var arguments: [String] {
        guard !argumentsText.isEmpty else { return [] }
        var argumentLines = argumentsText.components(separatedBy: "\n")
        if argumentLines.last == "" {
            argumentLines.removeLast()
        }
        return argumentLines
    }
}

/// Created once by CompanionManager and shared with the jobs and the settings
/// window: the single source of truth for the saved connectors.
///
/// Saved in UserDefaults, like the other settings (skills' enabled names, the
/// autonomy level): connectors are the user's preferences, not job data, so
/// they stay out of the jobs store, whose folder a job's records live in and
/// which another OpenClicky copy may hold locked. Nothing secret is saved here:
/// a secret variable is only a reference to its Keychain item.
@MainActor
final class ConnectorsSettings: ObservableObject {
    /// The saved connectors as JSON (`[SavedConnector]`).
    nonisolated static let savedConnectorsUserDefaultsKey = "jobConnectors"

    @Published private(set) var savedConnectors: [SavedConnector]
    /// Why the saved connectors couldn't be read at launch. Then nothing can
    /// be changed until the next launch (every change answers with this), so
    /// what's saved is never written over; the tab says so. Same rule as
    /// routines.json (`RoutineStore`).
    let savedConnectorsReadFailureDescription: String?

    nonisolated private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "ConnectorsSettings")

    init() {
        do {
            savedConnectors = try Self.readSavedConnectors()
            savedConnectorsReadFailureDescription = nil
        } catch {
            Self.logger.error("Couldn't read the saved connectors: \(String(describing: error), privacy: .private)")
            savedConnectors = []
            savedConnectorsReadFailureDescription = "Couldn't read the saved connectors, so they can't be changed or used until OpenClicky is restarted. Nothing was overwritten."
        }
    }

    /// The one reader of the saved list, used here at launch and by every job
    /// turn (`SavedConnectorLookup`). Nothing saved means no connectors. An
    /// entry with the built-in Mac apps connector's reserved id (only a hand
    /// edit can make one) is left out, so the built-in one can't be replaced.
    nonisolated static func readSavedConnectors() throws -> [SavedConnector] {
        guard let savedConnectorsData = UserDefaults.standard.data(forKey: savedConnectorsUserDefaultsKey) else {
            return []
        }
        let savedConnectors = try JSONDecoder().decode([SavedConnector].self, from: savedConnectorsData)
        if savedConnectors.contains(where: { MacAppsConnector.isReserved($0.id) }) {
            logger.error("A saved connector has the Mac apps connector's reserved id; it is left out")
        }
        return savedConnectors.filter { !MacAppsConnector.isReserved($0.id) }
    }

    /// The enabled connectors, for a new job (`JobConnector.attachable` then
    /// keeps them only for jobs that ask before each step) and the chat's
    /// abilities block: the built-in Mac apps connector first, when any of
    /// its groups is on, then the user's.
    var enabledConnectors: [JobConnector] {
        [MacAppsConnectorSettings.currentDefinition()].compactMap { $0 } + savedConnectors.filter(\.isEnabled).map(\.connector)
    }

    /// Returns why it couldn't be changed, or nil.
    func setConnector(_ connectorID: JobConnectorID, enabled isEnabled: Bool) -> String? {
        if let savedConnectorsReadFailureDescription { return savedConnectorsReadFailureDescription }
        guard let savedConnectorIndex = savedConnectors.firstIndex(where: { $0.id == connectorID }) else { return nil }
        savedConnectors[savedConnectorIndex].isEnabled = isEnabled
        return persistSavedConnectors()
    }

    /// Checks the draft, writes its new secrets to the Keychain and removes
    /// the ones it dropped, then saves it (a new connector starts enabled).
    /// Returns why it couldn't be saved, in one line, or nil. Nothing is saved
    /// unless every secret was written, so a saved connector never names a
    /// secret that isn't there.
    func save(_ connectorDraft: ConnectorDraft) async -> String? {
        if let savedConnectorsReadFailureDescription { return savedConnectorsReadFailureDescription }
        let existingConnector = savedConnectors.first { $0.id == connectorDraft.connectorID }?.connector
        // The package's save rules (`JobConnector.preparedForSaving`): trimmed,
        // valid, and a name no other connector has, ignoring case.
        let connector: JobConnector
        do throws(JobConnectorProblem) {
            connector = try JobConnector.preparedForSaving(
                id: connectorDraft.connectorID,
                displayName: connectorDraft.displayName,
                executablePath: connectorDraft.executablePath,
                arguments: connectorDraft.arguments,
                environmentVariables: connectorDraft.environmentRows.map { environmentRow in
                    JobConnectorEnvironmentVariable(name: environmentRow.name, value: environmentRow.isSecret ? .keychainSecret : .plain(environmentRow.value))
                },
                otherSavedConnectors: savedConnectors.map(\.connector)
            )
            for environmentRow in connectorDraft.environmentRows where environmentRow.isSecret {
                try JobConnector.validateValue(environmentRow.value)
            }
        } catch {
            return error.description
        }
        // `preparedForSaving` keeps every row, in order, with its name trimmed, so
        // each row pairs with its variable as the package names it.
        let trimmedRows = zip(connector.environmentVariables, connectorDraft.environmentRows).map { environmentVariable, environmentRow in
            (name: environmentVariable.name, environmentRow: environmentRow)
        }
        let typedSecretVariableNames = Set(trimmedRows.filter { $0.environmentRow.isSecret && !$0.environmentRow.value.isEmpty }.map(\.name))
        do throws(JobConnectorProblem) {
            try connector.validateSecretsForSaving(typedSecretVariableNames: typedSecretVariableNames, previouslySavedConnector: existingConnector)
        } catch {
            return error.description
        }
        let previouslySavedSecretNames = Set(existingConnector?.secretVariableNames ?? [])

        do throws(ConnectorSecretKeychainWriteError) {
            for (variableName, environmentRow) in trimmedRows where environmentRow.isSecret && !environmentRow.value.isEmpty {
                try await ConnectorSecretKeychain.saveSecret(environmentRow.value, ofVariableNamed: variableName, inConnector: connector.id)
            }
            let keptSecretNames = Set(trimmedRows.filter { $0.environmentRow.isSecret }.map(\.name))
            for droppedSecretName in previouslySavedSecretNames.subtracting(keptSecretNames).sorted() {
                try await ConnectorSecretKeychain.deleteSecrets(ofVariableNamed: droppedSecretName, inConnector: connector.id)
            }
        } catch {
            Self.logger.error("Saving a connector's secrets failed: \(error.description, privacy: .public)")
            return "Couldn't save a secret in the Keychain: \(error.description)"
        }

        if let savedConnectorIndex = savedConnectors.firstIndex(where: { $0.id == connector.id }) {
            savedConnectors[savedConnectorIndex].connector = connector
        } else {
            savedConnectors.append(SavedConnector(connector: connector, isEnabled: true))
        }
        return persistSavedConnectors()
    }

    /// Removes the connector's secrets from the Keychain, then the connector.
    /// Returns why the secrets couldn't be removed, keeping the connector so
    /// the user can try again, or nil. Jobs that already have it run their
    /// next turn without it, and their cards say so.
    func remove(_ connectorID: JobConnectorID) async -> String? {
        if let savedConnectorsReadFailureDescription { return savedConnectorsReadFailureDescription }
        do throws(ConnectorSecretKeychainWriteError) {
            try await ConnectorSecretKeychain.deleteSecrets(ofVariableNamed: nil, inConnector: connectorID)
        } catch {
            Self.logger.error("Removing a connector's secrets failed: \(error.description, privacy: .public)")
            return "Couldn't remove its secrets from the Keychain: \(error.description)"
        }
        savedConnectors.removeAll { $0.id == connectorID }
        return persistSavedConnectors()
    }

    /// Returns why the list couldn't be saved, or nil.
    private func persistSavedConnectors() -> String? {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(savedConnectors), forKey: Self.savedConnectorsUserDefaultsKey)
            return nil
        } catch {
            Self.logger.error("Couldn't save the connectors: \(String(describing: error), privacy: .private)")
            return "Couldn't save the connectors: \(error.localizedDescription)"
        }
    }
}

/// How a job's turn finds its connectors' current definitions: the saved list,
/// read again from UserDefaults (the one copy) at each turn, so a connector
/// removed, switched off or fixed in Settings is left out or fixed for every
/// job that has it. The built-in Mac apps connector is made from its switches
/// at the same moment, so a group turned off leaves the next turn without its
/// tools. Runs off the main actor; UserDefaults is safe to read from any thread.
nonisolated struct SavedConnectorLookup: JobConnectorLookup {
    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "ConnectorsSettings")

    func currentDefinition(of connectorID: JobConnectorID) async -> JobConnector? {
        if MacAppsConnector.isReserved(connectorID) {
            return MacAppsConnectorSettings.currentDefinition()
        }
        let savedConnectors: [SavedConnector]
        do {
            savedConnectors = try ConnectorsSettings.readSavedConnectors()
        } catch {
            // Unreadable: no connector is used, as Settings shows none.
            Self.logger.error("Couldn't read the saved connectors for a job: \(String(describing: error), privacy: .private)")
            return nil
        }
        return savedConnectors.first { $0.id == connectorID && $0.isEnabled }?.connector
    }
}
