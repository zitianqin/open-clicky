//
//  SkillsSettings.swift
//  OpenClicky
//
//  The skills background jobs get: OpenClickyCore's `SkillLibrary` (the
//  bundled skills and the user's own folder) as last read, and which of them
//  the user enabled in Settings › Skills. New jobs and routine runs get a
//  copy of the enabled ones; the chat agent only learns their names, through
//  the abilities block (`JobAbilitiesBlock`).
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by CompanionManager and shared with the jobs and the settings
/// window: the single source of truth for the skill library as last read and
/// the enabled skill names.
///
/// The library is read at launch, when the settings window becomes key, and
/// right before each new job is created, rather than watched: the user adds
/// skills by dropping folders into the skills folder, which they open from
/// the Skills tab, so coming back to the window re-reads it, and a job always
/// gets the folders as they are at its creation.
@MainActor
final class SkillsSettings: ObservableObject {
    /// The enabled skills' names, a string array. Nothing saved means none:
    /// every skill is off until the user turns it on.
    private static let enabledSkillNamesUserDefaultsKey = "enabledSkillNames"

    /// The library as last read; nil until the first read finishes.
    @Published private(set) var skillLibrary: SkillLibrary?
    /// What the user turned on, by name. A name whose skill is missing or
    /// can't be used stays saved but isn't used, so fixing the skill (or
    /// putting its folder back) brings it back as the user left it.
    @Published private(set) var enabledSkillNames: Set<String>
    /// Why the last Open skills folder click didn't open it, until the next one.
    @Published private(set) var openSkillsFolderFailureDescription: String?

    /// Identifies the latest library read, so an older read finishing later
    /// doesn't overwrite a newer one.
    private var latestLibraryReadIdentifier = UUID()

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "SkillsSettings")

    init() {
        enabledSkillNames = Set(UserDefaults.standard.stringArray(forKey: Self.enabledSkillNamesUserDefaultsKey) ?? [])
        refreshSkillLibrary()
    }

    /// The enabled skills that can be used, as of the last read, sorted by name.
    var enabledUsableSkills: [LibrarySkill] {
        skillLibrary?.skills(enabledSkillNames: enabledSkillNames) ?? []
    }

    func isSkillEnabled(_ librarySkill: LibrarySkill) -> Bool {
        enabledSkillNames.contains(librarySkill.name)
    }

    /// A Skills tab toggle. Only a skill the library can use can be turned
    /// on; the tab shows the others without a working toggle.
    func setSkill(_ librarySkill: LibrarySkill, enabled isEnabled: Bool) {
        if isEnabled {
            guard skillLibrary?.skills.contains(librarySkill) == true else { return }
            enabledSkillNames.insert(librarySkill.name)
        } else {
            enabledSkillNames.remove(librarySkill.name)
        }
        UserDefaults.standard.set(enabledSkillNames.sorted(), forKey: Self.enabledSkillNamesUserDefaultsKey)
    }

    /// Re-reads both skill folders, off the main actor. Called at launch and
    /// when the settings window becomes key.
    func refreshSkillLibrary() {
        Task {
            _ = await readSkillLibrary()
        }
    }

    /// The enabled skills a job created now gets: the library is read again
    /// first, so a skill removed, broken or renamed since the last read is
    /// left out rather than failing the job's copy, and the Skills tab shows
    /// the same state the job got.
    func enabledSkillsForNewJob() async -> [LibrarySkill] {
        let freshSkillLibrary = await readSkillLibrary()
        return freshSkillLibrary.skills(enabledSkillNames: enabledSkillNames)
    }

    /// The names-only abilities block for a chat turn on `chatAgentKind`, or
    /// nil. Jobs run on Claude Code only, so a Codex turn gets none; so does
    /// a turn with no usable skill enabled. Read from the library as last
    /// read, so the turn doesn't wait on the disk.
    func makeAbilitiesBlock(forChatAgentKind chatAgentKind: AgentKind) -> JobAbilitiesBlock? {
        guard chatAgentKind == .claudeCode else { return nil }
        do {
            return try JobAbilitiesBlock(enabledSkillNames: enabledUsableSkills.map(\.name))
        } catch {
            Self.logger.error("Couldn't make the job abilities block: \(String(describing: error), privacy: .private)")
            return nil
        }
    }

    /// Settings › Skills › Open skills folder: creates the user's skills
    /// folder if it isn't there yet, without following links
    /// (`SkillLibrary.createUserSkillsFolder`), then shows it in Finder. A
    /// linked folder shows the same reason as its row in the list and
    /// nothing is created.
    func openUserSkillsFolder() {
        openSkillsFolderFailureDescription = nil
        let userSkillsFolderURL = SkillLibrary.userSkillsFolderURL
        do throws(SkillLibraryProblemReason) {
            try SkillLibrary.createUserSkillsFolder()
        } catch {
            Self.logger.error("Couldn't open the skills folder: \(error.description, privacy: .private)")
            openSkillsFolderFailureDescription = error.description
            return
        }
        if !NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: userSkillsFolderURL.path) {
            Self.logger.error("Finder didn't open the skills folder")
            openSkillsFolderFailureDescription = "Finder didn't open the skills folder."
        }
    }

    /// Reads the library off the main actor and publishes it, unless a newer
    /// read started meanwhile. Returns what this read found either way.
    private func readSkillLibrary() async -> SkillLibrary {
        let libraryReadIdentifier = UUID()
        latestLibraryReadIdentifier = libraryReadIdentifier
        let freshSkillLibrary = await Self.scanSkillFolders()
        if libraryReadIdentifier == latestLibraryReadIdentifier, skillLibrary != freshSkillLibrary {
            skillLibrary = freshSkillLibrary
        }
        for skillLibraryProblem in freshSkillLibrary.problems {
            Self.logger.notice("Skill folder \(skillLibraryProblem.folderURL.lastPathComponent, privacy: .private) can't be used: \(skillLibraryProblem.reason.description, privacy: .private)")
        }
        return freshSkillLibrary
    }

    /// Synchronous file reads, so they run on the concurrent executor.
    @concurrent
    private static func scanSkillFolders() async -> SkillLibrary {
        SkillLibrary.scan(
            bundledSkillsFolderURL: SkillLibrary.bundledSkillsFolderURL,
            userSkillsFolderURL: SkillLibrary.userSkillsFolderURL
        )
    }
}
