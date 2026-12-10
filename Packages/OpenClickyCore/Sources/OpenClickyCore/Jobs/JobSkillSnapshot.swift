import Foundation

// A skill copied into a job's folder when the job was created: what the job's
// instructions list for it on every turn (`ClaudeJobLaunchArguments.jobInstructions`).
// Kept on the record, out of the job's reach, rather than read back from the copy: the
// job can edit files in its folder, so a copy it rewrote could otherwise change what
// every later turn's system prompt says the skill is.
public struct JobAttachedSkill: Codable, Hashable, Sendable {
    public let name: String
    public let description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }

    // Where the job finds the skill's instructions, relative to its folder.
    var skillFileRelativePath: String {
        [JobWorkspace.skillsFolderName, name, SkillFolderContents.skillFileName].joined(separator: "/")
    }
}

public enum JobSkillSnapshotError: Error, Hashable, Sendable, CustomStringConvertible {
    // The skill's folder failed its checks when read again for the copy (it changed since
    // the library was read: a link appeared, it grew past a limit, its SKILL.md broke).
    case skillUnusable(skillName: String, reason: SkillLibraryProblemReason)
    // SKILL.md's name changed since the library was read, so it isn't the skill enabled.
    case skillRenamed(skillName: String, newName: String)
    case couldNotCopy(skillName: String, detail: String)

    public var description: String {
        switch self {
        case .skillUnusable(let skillName, let reason):
            return "The skill \(skillName) can't be used: \(reason.description)"
        case .skillRenamed(let skillName, let newName):
            return "The skill \(skillName) is now named \(newName)"
        case .couldNotCopy(let skillName, let detail):
            return "Couldn't copy the skill \(skillName) into the job folder: \(detail)"
        }
    }
}

// Copies a new job's enabled skills into its folder, `skills/<name>/`, as the job's own
// snapshot: later changes to the library don't reach a job that exists, follow-ups and
// Resume included. A job reads its copies like any file; Claude Code never loads them as
// skills (no `--plugin-dir`, no Skill tool, slash commands off; init must list no skills),
// because a loaded skill's `allowed-tools` pre-approves tools (FINDINGS §20). Not under
// `.claude/`, where writes ask for approval and Claude Code looks for project skills.
//
// The job can edit its copies, which changes only its own later turns, as with memory.md.
// Skills can't run: jobs have no shell.
enum JobSkillSnapshot {
    // Each skill's folder is read again (`SkillLibrary.readSkillFolder`), with every check
    // the library made, and only what was read now is written: the user's folder may have
    // changed since the library was read. Fails on the first skill that can't be copied;
    // the caller removes the half-made job folder. No skills, no `skills/` folder.
    static func copy(_ skills: [LibrarySkill], into workspace: JobWorkspace) throws(JobSkillSnapshotError) -> [JobAttachedSkill] {
        guard !skills.isEmpty else { return [] }
        let fileManager = FileManager.default
        var attachedSkills: [JobAttachedSkill] = []
        for skill in skills {
            let readSkillFolder: SkillLibrary.ReadSkillFolder
            do throws(SkillLibraryProblemReason) {
                readSkillFolder = try SkillLibrary.readSkillFolder(at: skill.folderURL)
            } catch {
                throw .skillUnusable(skillName: skill.name, reason: error)
            }
            guard readSkillFolder.manifest.name == skill.name else {
                throw .skillRenamed(skillName: skill.name, newName: readSkillFolder.manifest.name)
            }
            let skillCopyFolderURL = workspace.skillsFolderURL.appending(path: skill.name, directoryHint: .isDirectory)
            do {
                // Intermediate folders: `skills/` itself is made with the first skill.
                try fileManager.createDirectory(at: workspace.skillsFolderURL, withIntermediateDirectories: true)
                // Fails if two enabled skills share a name rather than merging them.
                try fileManager.createDirectory(at: skillCopyFolderURL, withIntermediateDirectories: false)
                for file in readSkillFolder.contents.files {
                    let fileData = file == readSkillFolder.contents.skillFile
                        ? readSkillFolder.skillFileData
                        : try readSkillFolder.contents.data(of: file)
                    let copiedFileURL = file.relativePathComponents.reduce(skillCopyFolderURL) { partialURL, pathComponent in
                        partialURL.appending(path: pathComponent, directoryHint: .notDirectory)
                    }
                    try fileManager.createDirectory(at: copiedFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fileData.write(to: copiedFileURL, options: .withoutOverwriting)
                }
            } catch let folderError as SkillFolderError {
                throw .skillUnusable(skillName: skill.name, reason: .folder(folderError))
            } catch {
                throw .couldNotCopy(skillName: skill.name, detail: error.localizedDescription)
            }
            attachedSkills.append(JobAttachedSkill(name: readSkillFolder.manifest.name, description: readSkillFolder.manifest.description))
        }
        return attachedSkills
    }
}
