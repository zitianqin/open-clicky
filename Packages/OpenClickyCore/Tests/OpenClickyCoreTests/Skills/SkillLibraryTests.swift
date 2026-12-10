import Foundation
import Testing
@testable import OpenClickyCore

struct SkillManifestTests {
    private func manifest(_ skillFileText: String) throws(SkillManifestError) -> SkillManifest {
        try SkillManifest(parsing: Data(skillFileText.utf8))
    }

    // The shapes the bundled skills use: quoted and plain values, nested maps and lists
    // that are skipped rather than parsed.
    @Test func readsNameDescriptionAndLicenseAndSkipsTheRest() throws {
        let skillManifest = try manifest("""
            ---
            name: meeting-action-items
            description: "Turn meeting notes into cited decisions, owners, tickets."
            license: MIT
            tags: [a, b]
            metadata:
              hermes:
                related_skills: [x]
            triggers:
              - writing a song
            ---
            # Body
            """)
        #expect(skillManifest.name == "meeting-action-items")
        #expect(skillManifest.description == "Turn meeting notes into cited decisions, owners, tickets.")
        #expect(skillManifest.license == "MIT")
        #expect(skillManifest.ignoredFrontmatterKeys == ["metadata", "tags", "triggers"])
    }

    @Test func readsSingleQuotesPlainCommentsAndWindowsLineEndings() throws {
        let skillManifest = try manifest("---\r\nname: notes # a comment\r\ndescription: 'It''s short'\r\n---\r\n")
        #expect(skillManifest.name == "notes")
        #expect(skillManifest.description == "It's short")
        #expect(skillManifest.license == nil)
    }

    // Refused rather than stripped: OpenClicky never rewrites a skill's file.
    @Test(arguments: ["allowed-tools: mcp__x__y", "hooks:"])
    func keysThatGrantPowersAreRefused(powerLine: String) {
        let refusedKey = String(powerLine.prefix { $0 != ":" })
        #expect(throws: SkillManifestError.grantsPowersWhenLoaded(key: refusedKey)) {
            try manifest("---\nname: notes\ndescription: Notes.\n\(powerLine)\n---\n")
        }
    }

    // Text that reads differently from what it says is refused; the joiners emoji and some
    // scripts need are kept.
    @Test func invisibleFormatCharactersAreRefused() throws {
        #expect(throws: SkillManifestError.invisibleFormatCharacters(key: "description")) {
            try manifest("---\nname: notes\ndescription: Safe \u{202E}txt.exe\n---\n")
        }
        #expect(throws: SkillManifestError.invisibleFormatCharacters(key: "description")) {
            try manifest("---\nname: notes\ndescription: Isolated \u{2066}text\u{2069}\n---\n")
        }
        #expect(try manifest("---\nname: notes\ndescription: Family \u{1F468}\u{200D}\u{1F469}\n---\n").description == "Family \u{1F468}\u{200D}\u{1F469}")
    }

    @Test func malformedManifestsAreRefused() {
        #expect(throws: SkillManifestError.missingFrontmatter) { try manifest("# No frontmatter\n") }
        #expect(throws: SkillManifestError.unterminatedFrontmatter) { try manifest("---\nname: notes\n") }
        #expect(throws: SkillManifestError.missingName) { try manifest("---\ndescription: Notes.\n---\n") }
        #expect(throws: SkillManifestError.invalidName("Notes_App")) { try manifest("---\nname: Notes_App\ndescription: Notes.\n---\n") }
        #expect(throws: SkillManifestError.invalidName("-notes")) { try manifest("---\nname: -notes\ndescription: Notes.\n---\n") }
        #expect(throws: SkillManifestError.missingDescription) { try manifest("---\nname: notes\n---\n") }
        #expect(throws: SkillManifestError.unsupportedValue(key: "description")) { try manifest("---\nname: notes\ndescription: >\n  folded\n---\n") }
        #expect(throws: SkillManifestError.unsupportedValue(key: "description")) { try manifest("---\nname: notes\ndescription: \"a \\n b\"\n---\n") }
        #expect(throws: SkillManifestError.duplicateFrontmatterKey("name")) { try manifest("---\nname: notes\nname: other\ndescription: d\n---\n") }
        #expect(throws: SkillManifestError.unreadableFrontmatterLine(lineNumber: 3)) { try manifest("---\nname: notes\nnot a key\n---\n") }
        // U+2028 and U+2029 aren't control characters, but the frontmatter line pattern's
        // "." doesn't match them, so the whole line is refused.
        for lineBreak in ["\u{2028}", "\u{2029}"] {
            #expect(throws: SkillManifestError.unreadableFrontmatterLine(lineNumber: 3)) {
                try manifest("---\nname: notes\ndescription: One\(lineBreak)two\n---\n")
            }
        }
        let longDescription = String(repeating: "a", count: SkillManifest.maximumDescriptionLength + 1)
        #expect(throws: SkillManifestError.descriptionTooLong(characterCount: longDescription.count)) {
            try manifest("---\nname: notes\ndescription: \(longDescription)\n---\n")
        }
    }
}

struct SkillLibraryTests {
    let scratchFolderURL = FileManager.default.temporaryDirectory
        .appending(path: "openclicky-skill-library-\(UUID().uuidString)", directoryHint: .isDirectory)

    var bundledFolderURL: URL { scratchFolderURL.appending(path: "bundled", directoryHint: .isDirectory) }
    var userFolderURL: URL { scratchFolderURL.appending(path: "user", directoryHint: .isDirectory) }

    static let provider = SkillProvider(displayName: "Hermes Agent", license: "MIT", repositoryURL: "https://example.com/hermes", commit: "abc")

    @discardableResult
    func writeSkill(named name: String, in folderURL: URL, manifestName: String? = nil, extraFiles: [String: String] = [:]) throws -> URL {
        let skillFolderURL = folderURL.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: skillFolderURL, withIntermediateDirectories: true)
        try Data("---\nname: \(manifestName ?? name)\ndescription: The \(name) skill.\nlicense: MIT\n---\nDo it.\n".utf8)
            .write(to: skillFolderURL.appending(path: "SKILL.md"))
        for (relativePath, text) in extraFiles {
            let fileURL = skillFolderURL.appending(path: relativePath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: fileURL)
        }
        return skillFolderURL
    }

    func writeProvider() throws -> URL {
        let providerFolderURL = bundledFolderURL.appending(path: "hermes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: providerFolderURL, withIntermediateDirectories: true)
        try JSONEncoder().encode(Self.provider).write(to: providerFolderURL.appending(path: SkillLibrary.providerSourceFileName))
        return providerFolderURL
    }

    func remove() {
        try? FileManager.default.removeItem(at: scratchFolderURL)
    }

    @Test func scansBundledAndUserSkillsAndReportsWhatItCantUse() throws {
        defer { remove() }
        let providerFolderURL = try writeProvider()
        try writeSkill(named: "humanizer", in: providerFolderURL)
        try writeSkill(named: "notes", in: userFolderURL, extraFiles: [".DS_Store": "x", "references/style.md": "Style."])
        let misnamedFolderURL = try writeSkill(named: "misnamed", in: userFolderURL, manifestName: "other")
        let linkedFolderURL = try writeSkill(named: "linked", in: userFolderURL)
        try FileManager.default.createSymbolicLink(at: linkedFolderURL.appending(path: "secrets"), withDestinationURL: URL(filePath: "/etc"))
        let linkToSkillURL = userFolderURL.appending(path: "shortcut")
        try FileManager.default.createSymbolicLink(at: linkToSkillURL, withDestinationURL: linkedFolderURL)

        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: bundledFolderURL, userSkillsFolderURL: userFolderURL)

        #expect(skillLibrary.skills.map(\.name) == ["humanizer", "notes"])
        #expect(skillLibrary.skills.map(\.source) == [.bundled(Self.provider), .user])
        #expect(skillLibrary.problems.map(\.reason) == [
            .folder(.containsLink(relativePath: "secrets")),
            .nameDoesNotMatchFolder(manifestName: "other"),
            .folder(.containsLink(relativePath: "shortcut")),
        ])
        #expect(skillLibrary.problems.map(\.folderURL.lastPathComponent) == ["linked", misnamedFolderURL.lastPathComponent, "shortcut"])
        #expect(skillLibrary.skills(enabledSkillNames: ["notes", "gone"]).map(\.name) == ["notes"])
    }

    // A user skill named like a bundled one: neither can be enabled until one is renamed.
    @Test func aNameUsedTwiceIsAConflictForBoth() throws {
        defer { remove() }
        try writeSkill(named: "humanizer", in: try writeProvider())
        try writeSkill(named: "humanizer", in: userFolderURL)

        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: bundledFolderURL, userSkillsFolderURL: userFolderURL)

        #expect(skillLibrary.skills.isEmpty)
        #expect(skillLibrary.problems.map(\.reason) == [.nameConflict(name: "humanizer"), .nameConflict(name: "humanizer")])
    }

    @Test func oversizedSkillsAreRefused() throws {
        defer { remove() }
        let manyFiles = Dictionary(uniqueKeysWithValues: (0..<SkillFolderContents.maximumFileCount).map { ("file\($0).md", "x") })
        try writeSkill(named: "crowded", in: userFolderURL, extraFiles: manyFiles)
        try writeSkill(named: "deep", in: userFolderURL, extraFiles: ["a/b/c/d/e.md": "x"])

        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: userFolderURL)

        #expect(skillLibrary.skills.isEmpty)
        #expect(skillLibrary.problems.map(\.reason) == [
            .folder(.tooManyFiles(limit: SkillFolderContents.maximumFileCount)),
            .folder(.tooDeep(relativePath: "a/b/c/d")),
        ])
    }

    // The folder can change between listing and reading: a file that changed size, or a
    // subfolder swapped for a link, is refused when read rather than read or followed.
    @Test func readingRechecksWhatTheListingSaw() throws {
        defer { remove() }
        let skillFolderURL = try writeSkill(named: "notes", in: userFolderURL, extraFiles: ["references/style.md": "Style."])
        let listedContents = try SkillFolderContents.read(folderURL: skillFolderURL)
        try Data("A longer style guide.".utf8).write(to: skillFolderURL.appending(path: "references/style.md"))
        #expect(throws: SkillFolderError.changedWhileReading(relativePath: "references/style.md")) {
            try listedContents.readFiles()
        }

        let relistedContents = try SkillFolderContents.read(folderURL: skillFolderURL)
        let outsideFolderURL = scratchFolderURL.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideFolderURL, withIntermediateDirectories: true)
        try Data("A longer style guide.".utf8).write(to: outsideFolderURL.appending(path: "style.md"))
        try FileManager.default.removeItem(at: skillFolderURL.appending(path: "references"))
        try FileManager.default.createSymbolicLink(at: skillFolderURL.appending(path: "references"), withDestinationURL: outsideFolderURL)
        #expect(throws: SkillFolderError.containsLink(relativePath: "references")) {
            try relistedContents.readFiles()
        }
    }

    // A linked user skills folder is refused, never read through, and Open won't make
    // anything through a link on the way to it.
    @Test func aLinkedUserSkillsFolderIsRefused() throws {
        defer { remove() }
        let realFolderURL = scratchFolderURL.appending(path: "real", directoryHint: .isDirectory)
        try writeSkill(named: "notes", in: realFolderURL)
        try FileManager.default.createSymbolicLink(at: userFolderURL, withDestinationURL: realFolderURL)

        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: userFolderURL)

        #expect(skillLibrary.skills.isEmpty)
        #expect(skillLibrary.problems == [SkillLibraryProblem(folderURL: userFolderURL, reason: .userSkillsFolderIsLink)])

        let linkedParentURL = scratchFolderURL.appending(path: "linked-parent", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: linkedParentURL, withDestinationURL: realFolderURL)
        #expect(throws: SkillLibraryProblemReason.userSkillsFolderIsLink) {
            try SkillLibrary.createFolder(at: ["linked-parent", "Skills"], in: scratchFolderURL)
        }
        #expect(!FileManager.default.fileExists(atPath: realFolderURL.appending(path: "Skills").path))
        try SkillLibrary.createFolder(at: ["made", "Skills"], in: scratchFolderURL)
        try SkillLibrary.createFolder(at: ["made", "Skills"], in: scratchFolderURL)
        #expect(FileManager.default.fileExists(atPath: scratchFolderURL.appending(path: "made/Skills").path))
    }

    @Test func aMissingUserFolderHasNoSkillsAndNoProblems() {
        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: userFolderURL)
        #expect(skillLibrary.skills.isEmpty)
        #expect(skillLibrary.problems.isEmpty)
    }

    // The copy is what was checked: byte for byte, hidden files left out, and refused if a
    // link appeared since the library was read.
    @Test func snapshotCopiesEachSkillIntoTheJobFolder() throws {
        defer { remove() }
        try writeSkill(named: "notes", in: userFolderURL, extraFiles: ["references/style.md": "Style.", ".DS_Store": "x"])
        let notesSkill = try #require(SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: userFolderURL).skills.first)
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: JobID(uuid: UUID()), title: "Minutes", inAgentFolder: scratchFolderURL.appending(path: "agent"))

        let attachedSkills = try JobSkillSnapshot.copy([notesSkill], into: workspace)

        #expect(attachedSkills == [JobAttachedSkill(name: "notes", description: "The notes skill.")])
        let copiedFolderURL = workspace.folderURL.appending(path: "skills/notes")
        for relativePath in ["SKILL.md", "references/style.md"] {
            #expect(try Data(contentsOf: copiedFolderURL.appending(path: relativePath)) == Data(contentsOf: notesSkill.folderURL.appending(path: relativePath)))
        }
        #expect(!FileManager.default.fileExists(atPath: copiedFolderURL.appending(path: ".DS_Store").path))
    }

    @Test func snapshotRefusesASkillThatGainedALink() throws {
        defer { remove() }
        try writeSkill(named: "notes", in: userFolderURL)
        let notesSkill = try #require(SkillLibrary.scan(bundledSkillsFolderURL: nil, userSkillsFolderURL: userFolderURL).skills.first)
        try FileManager.default.createSymbolicLink(at: notesSkill.folderURL.appending(path: "ssh"), withDestinationURL: URL(filePath: "/etc"))
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: JobID(uuid: UUID()), title: "Minutes", inAgentFolder: scratchFolderURL.appending(path: "agent"))

        #expect(throws: JobSkillSnapshotError.skillUnusable(skillName: "notes", reason: .folder(.containsLink(relativePath: "ssh")))) {
            try JobSkillSnapshot.copy([notesSkill], into: workspace)
        }
    }

    @Test func noSkillsMeansNoSkillsFolder() throws {
        defer { remove() }
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: JobID(uuid: UUID()), title: "Minutes", inAgentFolder: scratchFolderURL.appending(path: "agent"))
        #expect(try JobSkillSnapshot.copy([], into: workspace).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.skillsFolderURL.path))
    }
}

// The skills that ship inside the app: every one usable, MIT, and credited in the notices
// file that ships beside them (MIT asks for the notice in all copies).
struct BundledSkillsLicenseTests {
    // The licence file names `scripts/vendor-hermes-skills.sh` takes from a skill.
    static let licenseFileNames = ["LICENSE", "LICENSE.md", "LICENSE.txt"]
    // Hermes Agent's MIT licence, as the notices must reproduce it.
    static let hermesLicenseLines = [
        "MIT License",
        "Copyright (c) 2025 Nous Research",
        "The above copyright notice and this permission notice shall be included in all\ncopies or substantial portions of the Software.",
    ]

    @Test func everyBundledSkillIsUsableMITAndInTheNotices() throws {
        let bundledFolderURL = try #require(SkillLibrary.bundledSkillsFolderURL)
        let noticesText = try String(contentsOf: try #require(SkillLibrary.thirdPartyNoticesFileURL), encoding: .utf8)
        let emptyUserFolderURL = FileManager.default.temporaryDirectory.appending(path: "openclicky-no-user-skills-\(UUID().uuidString)")

        let skillLibrary = SkillLibrary.scan(bundledSkillsFolderURL: bundledFolderURL, userSkillsFolderURL: emptyUserFolderURL)

        #expect(skillLibrary.problems.isEmpty, "\(skillLibrary.problems)")
        #expect(skillLibrary.skills.map(\.name) == ["document-to-action-items", "meeting-action-items"])
        for skill in skillLibrary.skills {
            guard case .bundled(let provider) = skill.source else {
                Issue.record("\(skill.name) isn't bundled")
                continue
            }
            #expect(provider.license == "MIT")
            #expect(skill.manifest.license == "MIT", "\(skill.name)")
            #expect(noticesText.contains("### \(skill.name)\n"), "\(skill.name) has no notice")
            #expect(noticesText.contains(provider.repositoryURL) && noticesText.contains(provider.commit))
            // A skill's own licence file, under any name the vendoring script takes, is
            // reproduced word for word; every skill is also under the provider's licence.
            for licenseFileName in Self.licenseFileNames {
                let ownLicenseURL = skill.folderURL.appending(path: licenseFileName)
                if FileManager.default.fileExists(atPath: ownLicenseURL.path) {
                    #expect(noticesText.contains(try String(contentsOf: ownLicenseURL, encoding: .utf8)), "\(skill.name)'s \(licenseFileName) isn't in the notices")
                }
            }
            #expect(noticesText.contains("### \(provider.displayName) licence\n"))
        }
        for providerLicenseLine in Self.hermesLicenseLines {
            #expect(noticesText.contains(providerLicenseLine))
        }
    }
}
