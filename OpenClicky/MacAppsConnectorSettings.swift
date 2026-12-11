//
//  MacAppsConnectorSettings.swift
//  OpenClicky
//
//  Settings › Connectors › Mac apps: which groups of the built-in connector
//  (Calendar, Reminders, Contacts, Files, and the browser, whose switch is
//  Settings › Browser › Read pages) background jobs get, each permission's
//  status, and whether Files may read Desktop, Documents and Downloads. The
//  connector itself is made from these at each lookup (`currentDefinition()`),
//  never saved.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by CompanionManager and shared with the settings window: the
/// single source of truth for the Mac apps switches, saved in UserDefaults so
/// a job's turn can read them off the main actor (`currentDefinition()`).
///
/// Permissions are only ever asked for from a click (D5): turning a group's
/// switch on, or its status line's Allow access. A job's tool call never asks;
/// without access it returns an error naming the switch. The statuses can't be
/// observed, so they are re-read when the settings window opens or becomes key.
@MainActor
final class MacAppsConnectorSettings: ObservableObject {
    /// The enabled groups, as `MacToolGroup` raw values.
    nonisolated static let enabledGroupsUserDefaultsKey = "macAppsEnabledToolGroups"
    /// The consent-protected folders whose listing worked when the user turned
    /// on Desktop, Documents and Downloads, as paths. Nothing saved means
    /// that switch is off.
    nonisolated static let grantedConsentFolderPathsUserDefaultsKey = "macAppsGrantedConsentFolderPaths"
    nonisolated static let isConsentFolderReadingEnabledUserDefaultsKey = "isMacAppsConsentFolderReadingEnabled"

    @Published private(set) var enabledGroups: Set<MacToolGroup>
    /// Nil for Files, which needs no permission of its own.
    @Published private(set) var accessStatesByGroup: [MacToolGroup: MacToolGroupAccessState] = [:]
    /// While the system's prompt is up for a group, so a second click can't ask twice.
    @Published private(set) var groupBeingAskedAbout: MacToolGroup?
    @Published private(set) var isConsentFolderReadingEnabled: Bool
    /// While the folder prompts are up.
    @Published private(set) var isAskingAboutConsentFolders = false
    /// The folders the last click couldn't read, by name, until the switch is
    /// turned off or on again. Only known from that click: re-reading later
    /// could prompt without one.
    @Published private(set) var consentFolderNamesNotAllowed: [String] = []
    /// The helper isn't in this copy of OpenClicky (a build without the
    /// target): the connector can't be offered, and the tab says so.
    let isHelperMissing: Bool

    nonisolated private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "MacAppsConnectorSettings")

    init() {
        enabledGroups = Self.readEnabledGroups()
        isConsentFolderReadingEnabled = UserDefaults.standard.bool(forKey: Self.isConsentFolderReadingEnabledUserDefaultsKey)
        isHelperMissing = Self.helperExecutableURL == nil
        refreshAccessStates()
    }

    // MARK: - The connector

    /// The helper in this app's `Contents/MacOS`, found at each lookup so the
    /// path follows the app wherever it is; never stored (plan Revision 1 item 12).
    nonisolated static var helperExecutableURL: URL? {
        Bundle.main.url(forAuxiliaryExecutable: MacAppsConnector.helperExecutableName)
    }

    /// The Mac apps connector as the switches are now, for a new job and for
    /// every turn's lookup: nil when no group is on or the helper is missing.
    nonisolated static func currentDefinition() -> JobConnector? {
        let enabledGroups = readEnabledGroups()
        guard !enabledGroups.isEmpty else { return nil }
        guard let helperExecutableURL else {
            logMissingHelperOnce
            return nil
        }
        let grantedConsentFolderPaths = UserDefaults.standard.bool(forKey: isConsentFolderReadingEnabledUserDefaultsKey)
            ? UserDefaults.standard.stringArray(forKey: grantedConsentFolderPathsUserDefaultsKey) ?? []
            : []
        return MacAppsConnector.definition(helperExecutablePath: helperExecutableURL.path, enabledGroups: enabledGroups, grantedConsentFolderPaths: grantedConsentFolderPaths)
    }

    /// The helper can't appear while the app runs, so its absence is logged the
    /// first time a definition is asked for, not on every chat turn and job turn.
    /// A static `let` runs its initializer once, thread-safely.
    nonisolated private static let logMissingHelperOnce: Void = {
        logger.error("The Mac apps helper \(MacAppsConnector.helperExecutableName, privacy: .public) isn't in the app bundle, so the connector is left out")
    }()

    /// A saved name this version doesn't know is left out (logged), never guessed.
    nonisolated private static func readEnabledGroups() -> Set<MacToolGroup> {
        let savedGroupNames = UserDefaults.standard.stringArray(forKey: enabledGroupsUserDefaultsKey) ?? []
        var enabledGroups = Set<MacToolGroup>()
        for savedGroupName in savedGroupNames {
            if let toolGroup = MacToolGroup(rawValue: savedGroupName) {
                enabledGroups.insert(toolGroup)
            } else {
                logger.error("Unknown Mac apps group \(savedGroupName, privacy: .public) left out")
            }
        }
        return enabledGroups
    }

    // MARK: - Groups and their permissions

    /// A group's switch. Turning it on asks for its permission when it was
    /// never asked (the system shows its prompt once). It stays on when
    /// access is denied, so allowing it in System Settings is all that's left.
    func setGroup(_ toolGroup: MacToolGroup, enabled isEnabled: Bool) {
        if isEnabled {
            enabledGroups.insert(toolGroup)
        } else {
            enabledGroups.remove(toolGroup)
        }
        UserDefaults.standard.set(MacToolGroup.allCases.filter(enabledGroups.contains).map(\.rawValue), forKey: Self.enabledGroupsUserDefaultsKey)
        refreshAccessStates()
        if isEnabled && accessStatesByGroup[toolGroup] == .notAsked {
            requestAccessFromUserClick(to: toolGroup)
        }
    }

    /// The switch's click, or the status line's Allow access.
    func requestAccessFromUserClick(to toolGroup: MacToolGroup) {
        guard groupBeingAskedAbout == nil else { return }
        groupBeingAskedAbout = toolGroup
        Task {
            accessStatesByGroup[toolGroup] = await MacToolGroupAccess.requestAccessFromUserClick(to: toolGroup)
            groupBeingAskedAbout = nil
        }
    }

    /// Called when the settings window opens or becomes key.
    func refreshAccessStates() {
        var accessStatesByGroup: [MacToolGroup: MacToolGroupAccessState] = [:]
        for toolGroup in MacToolGroup.allCases {
            accessStatesByGroup[toolGroup] = MacToolGroupAccess.currentState(of: toolGroup)
        }
        self.accessStatesByGroup = accessStatesByGroup
    }

    // MARK: - Desktop, Documents and Downloads

    /// No API says whether OpenClicky may read these folders without asking
    /// (spike R4), so this explicit switch does: turning it on lists each
    /// folder, which shows macOS's prompt from this click, and saves the ones
    /// that could be read. Turning it off forgets them.
    func setConsentFolderReading(enabled isEnabled: Bool) {
        guard !isAskingAboutConsentFolders else { return }
        consentFolderNamesNotAllowed = []
        guard isEnabled else {
            isConsentFolderReadingEnabled = false
            UserDefaults.standard.set(false, forKey: Self.isConsentFolderReadingEnabledUserDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.grantedConsentFolderPathsUserDefaultsKey)
            return
        }
        isConsentFolderReadingEnabled = true
        isAskingAboutConsentFolders = true
        Task {
            // Off the main actor: each listing blocks while its prompt is up.
            let folderOutcomes = await Task.detached(priority: .userInitiated) {
                ConsentProtectedFolders.readAccessFromUserClick(to: ConsentProtectedFolders.folderURLs)
            }.value
            for (folderURL, outcome) in folderOutcomes where outcome != .granted {
                Self.logger.notice("Mac apps can't read \(folderURL.lastPathComponent, privacy: .public): \(String(describing: outcome), privacy: .public)")
            }
            let grantedFolderPaths = folderOutcomes.filter { $0.outcome == .granted }.map(\.folderURL.path)
            consentFolderNamesNotAllowed = folderOutcomes.filter { $0.outcome != .granted }.map(\.folderURL.lastPathComponent)
            UserDefaults.standard.set(grantedFolderPaths, forKey: Self.grantedConsentFolderPathsUserDefaultsKey)
            UserDefaults.standard.set(true, forKey: Self.isConsentFolderReadingEnabledUserDefaultsKey)
            isAskingAboutConsentFolders = false
        }
    }

    // MARK: - System Settings

    /// System Settings › Privacy & Security, at the pane for the group (Files
    /// and Folders for the consent folders).
    static func privacySettingsURL(for toolGroup: MacToolGroup) -> URL? {
        let paneAnchor: String
        switch toolGroup {
        case .calendar: paneAnchor = "Privacy_Calendars"
        case .reminders: paneAnchor = "Privacy_Reminders"
        case .contacts: paneAnchor = "Privacy_Contacts"
        case .files: paneAnchor = "Privacy_FilesAndFolders"
        case .browserRead: return nil
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(paneAnchor)")
    }
}
