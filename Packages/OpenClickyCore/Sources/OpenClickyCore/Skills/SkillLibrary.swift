import Darwin
import Foundation
import os

// Where a bundled skill came from, read from its provider folder's `source.json`, which
// `scripts/vendor-hermes-skills.sh` writes. Shown as the skill's source in Settings; the
// licence notices themselves are in `SkillLibrary.thirdPartyNoticesFileName`.
public struct SkillProvider: Codable, Hashable, Sendable {
    public let displayName: String
    public let license: String
    public let repositoryURL: String
    public let commit: String
}

public enum SkillSource: Hashable, Sendable {
    // Shipped inside the app, read-only.
    case bundled(SkillProvider)
    // The user's own, in their skills folder.
    case user
}

// A skill that can be enabled.
public struct LibrarySkill: Hashable, Sendable {
    public let manifest: SkillManifest
    public let source: SkillSource
    public let folderURL: URL

    public var name: String { manifest.name }
}

public enum SkillLibraryProblemReason: Error, Hashable, Sendable, CustomStringConvertible {
    case folder(SkillFolderError)
    case manifest(SkillManifestError)
    // The folder's name is the skill's path in a job folder, so it must be the name.
    case nameDoesNotMatchFolder(manifestName: String)
    // Two skills with one name: a job could only be told about one, so neither is used
    // until one is renamed or removed.
    case nameConflict(name: String)
    case unreadableProvider(detail: String)
    case unreadableLibraryFolder(detail: String)
    // The user's skills folder (or a folder OpenClicky would create on the way to it) is
    // a link: reading through it would take skills from wherever it points, so it is
    // refused rather than followed.
    case userSkillsFolderIsLink

    public var description: String {
        switch self {
        case .folder(let folderError):
            return folderError.description
        case .manifest(let manifestError):
            return manifestError.description
        case .nameDoesNotMatchFolder(let manifestName):
            return "The folder must be named \(manifestName), its SKILL.md name"
        case .nameConflict(let name):
            return "Another skill is also named \(name)"
        case .unreadableProvider(let detail):
            return "Couldn't read the bundled skills' \(SkillLibrary.providerSourceFileName): \(detail)"
        case .unreadableLibraryFolder(let detail):
            return "Couldn't read the skills folder: \(detail)"
        case .userSkillsFolderIsLink:
            return "The skills folder is a link; OpenClicky only uses a real folder"
        }
    }
}

// A folder in the library that can't be used, with why. Shown, never silently dropped.
public struct SkillLibraryProblem: Hashable, Sendable {
    public let folderURL: URL
    public let reason: SkillLibraryProblemReason
}

// Every skill OpenClicky knows about: the bundled ones (read-only, inside the app) and the
// user's own. Background jobs only: a skill never reaches the chat agent, and a job gets a
// copy of each enabled skill in its own folder (`JobSkillSnapshot`), never the library
// itself. Skills are off until the user enables them.
//
//   <bundled>/<provider>/source.json
//   <bundled>/<provider>/<skill name>/SKILL.md (and whatever else the skill has)
//   <bundled>/THIRD_PARTY_NOTICES.md
//   <user>/<skill name>/SKILL.md
//
// Both folders must stay outside every folder a job's CLI may write, or a job could
// rewrite skills later jobs follow: `JobStore` refuses a job folder that holds either.
public struct SkillLibrary: Hashable, Sendable {
    static let bundledSkillsResourceName = "BundledSkills"
    static let providerSourceFileName = "source.json"
    public static let thirdPartyNoticesFileName = "THIRD_PARTY_NOTICES.md"

    // Usable skills, sorted by name.
    public let skills: [LibrarySkill]
    // Folders that couldn't be used, sorted by path.
    public let problems: [SkillLibraryProblem]

    // The skills shipped inside OpenClickyCore's resource bundle (and so inside the app).
    // Nil (logged) when the bundle can't be found: the app then runs with no bundled
    // skills rather than stopping. Not `Bundle.module`, whose accessor calls `fatalError`
    // when the bundle is missing, which would stop OpenClicky at launch.
    public static let bundledSkillsFolderURL: URL? = locateBundledSkillsFolder()

    // The user's own skills, beside the job records in Application Support and, like them,
    // outside every folder a job may write. The one place this path is spelled: the app
    // and the Settings tab read it here. Not created until something needs it.
    public static let userSkillsFolderURL = userSkillsFolderRelativePathComponents.reduce(userSkillsFolderBaseURL) { partialURL, pathComponent in
        partialURL.appending(path: pathComponent, directoryHint: .isDirectory)
    }
    // The system's folder the user's skills folder is made in, which OpenClicky doesn't
    // own, and the folders OpenClicky makes inside it, which `createUserSkillsFolder`
    // creates without following links.
    static let userSkillsFolderBaseURL = URL.applicationSupportDirectory
    static let userSkillsFolderRelativePathComponents = ["OpenClicky", "Skills"]

    // The folders no job folder may hold (`JobCenter`'s `skillsFolderURLs`), or a job
    // could rewrite the skills later jobs copy.
    public static var foldersJobsMustNotHold: [URL] {
        [userSkillsFolderURL] + [bundledSkillsFolderURL].compactMap { $0 }
    }

    // The name SwiftPM and Xcode give OpenClickyCore's resource bundle.
    static let resourceBundleName = "OpenClickyCore_OpenClickyCore.bundle"

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "SkillLibrary")

    // A class in this module, to find where the module was loaded from.
    private final class ModuleLocator {}

    // Where the resource bundle can be: in the app's Resources (Xcode embeds it there), or
    // beside the binary the module is linked into (`swift test`'s build folder).
    private static func locateBundledSkillsFolder() -> URL? {
        let candidateFolderURLs = [
            Bundle.main.resourceURL,
            Bundle.main.bundleURL,
            Bundle(for: ModuleLocator.self).bundleURL.deletingLastPathComponent(),
        ].compactMap { $0 }
        for candidateFolderURL in candidateFolderURLs {
            let resourceBundleURL = candidateFolderURL.appending(path: resourceBundleName, directoryHint: .isDirectory)
            if let resourceBundle = Bundle(url: resourceBundleURL),
               let bundledSkillsFolderURL = resourceBundle.url(forResource: bundledSkillsResourceName, withExtension: nil) {
                return bundledSkillsFolderURL
            }
        }
        logger.error("No bundled skills: \(resourceBundleName, privacy: .public) wasn't found")
        return nil
    }

    // The licence notices for the bundled skills, which ship beside them.
    public static var thirdPartyNoticesFileURL: URL? {
        bundledSkillsFolderURL?.appending(path: thirdPartyNoticesFileName, directoryHint: .notDirectory)
    }

    // Reads both folders. Synchronous file reads: call it off the main actor. A user
    // folder that doesn't exist yet has no skills and no problem.
    public static func scan(bundledSkillsFolderURL: URL?, userSkillsFolderURL: URL) -> SkillLibrary {
        var candidateSkills: [LibrarySkill] = []
        var problems: [SkillLibraryProblem] = []

        if let bundledSkillsFolderURL {
            for providerFolderURL in subfolders(of: bundledSkillsFolderURL, problems: &problems) {
                let provider: SkillProvider
                do {
                    let sourceData = try Data(contentsOf: providerFolderURL.appending(path: providerSourceFileName, directoryHint: .notDirectory))
                    provider = try JSONDecoder().decode(SkillProvider.self, from: sourceData)
                } catch {
                    problems.append(SkillLibraryProblem(folderURL: providerFolderURL, reason: .unreadableProvider(detail: String(describing: error))))
                    continue
                }
                for skillFolderURL in subfolders(of: providerFolderURL, problems: &problems) {
                    readSkill(in: skillFolderURL, source: .bundled(provider), into: &candidateSkills, problems: &problems)
                }
            }
        }
        var userSkillsFolderStatus = stat()
        if lstat(userSkillsFolderURL.path, &userSkillsFolderStatus) == 0 {
            if userSkillsFolderStatus.st_mode & S_IFMT == S_IFLNK {
                problems.append(SkillLibraryProblem(folderURL: userSkillsFolderURL, reason: .userSkillsFolderIsLink))
            } else {
                for skillFolderURL in subfolders(of: userSkillsFolderURL, problems: &problems) {
                    readSkill(in: skillFolderURL, source: .user, into: &candidateSkills, problems: &problems)
                }
            }
        } else if errno != ENOENT {
            problems.append(SkillLibraryProblem(folderURL: userSkillsFolderURL, reason: .unreadableLibraryFolder(detail: String(cString: strerror(errno)))))
        }

        let skillCountsByName = Dictionary(candidateSkills.map { ($0.name, 1) }, uniquingKeysWith: +)
        var skills: [LibrarySkill] = []
        for candidateSkill in candidateSkills {
            if skillCountsByName[candidateSkill.name, default: 0] > 1 {
                problems.append(SkillLibraryProblem(folderURL: candidateSkill.folderURL, reason: .nameConflict(name: candidateSkill.name)))
            } else {
                skills.append(candidateSkill)
            }
        }
        return SkillLibrary(
            skills: skills.sorted { $0.name < $1.name },
            problems: problems.sorted { $0.folderURL.path < $1.folderURL.path }
        )
    }

    // Settings › Skills › Open: makes the user's skills folder if it isn't there, one
    // folder at a time from `baseFolderURL` (followed normally: it's the system's), each
    // made with `mkdirat` and opened with `O_NOFOLLOW`, so a link anywhere on the way
    // (`userSkillsFolderIsLink`) stops it with nothing made through the link. A folder
    // already there is used as it is.
    public static func createUserSkillsFolder() throws(SkillLibraryProblemReason) {
        try createFolder(at: userSkillsFolderRelativePathComponents, in: userSkillsFolderBaseURL)
    }

    static func createFolder(at relativePathComponents: [String], in baseFolderURL: URL) throws(SkillLibraryProblemReason) {
        // The permissions `mkdir` gives a user's folder (before the umask).
        let newFolderPermissions: mode_t = 0o755
        var currentFolderDescriptor = open(baseFolderURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFolderDescriptor >= 0 else {
            throw .unreadableLibraryFolder(detail: String(cString: strerror(errno)))
        }
        defer { close(currentFolderDescriptor) }
        for pathComponent in relativePathComponents {
            if mkdirat(currentFolderDescriptor, pathComponent, newFolderPermissions) != 0 && errno != EEXIST {
                throw .unreadableLibraryFolder(detail: String(cString: strerror(errno)))
            }
            let childFolderDescriptor = openat(currentFolderDescriptor, pathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFolderDescriptor >= 0 else {
                // With O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR on macOS
                // (measured), not ELOOP, so the item is looked at to say which it was.
                let openFailureDetail = String(cString: strerror(errno))
                var childStatus = stat()
                if fstatat(currentFolderDescriptor, pathComponent, &childStatus, AT_SYMLINK_NOFOLLOW) == 0, childStatus.st_mode & S_IFMT == S_IFLNK {
                    throw .userSkillsFolderIsLink
                }
                throw .unreadableLibraryFolder(detail: openFailureDetail)
            }
            close(currentFolderDescriptor)
            currentFolderDescriptor = childFolderDescriptor
        }
    }

    // The usable skills whose names are in `enabledSkillNames`, sorted by name. A name
    // with no usable skill (removed, renamed, now in conflict) is left out.
    public func skills(enabledSkillNames: Set<String>) -> [LibrarySkill] {
        skills.filter { enabledSkillNames.contains($0.name) }
    }

    private static func readSkill(in skillFolderURL: URL, source: SkillSource, into candidateSkills: inout [LibrarySkill], problems: inout [SkillLibraryProblem]) {
        do throws(SkillLibraryProblemReason) {
            let manifest = try readManifest(in: skillFolderURL)
            guard manifest.name == skillFolderURL.lastPathComponent else {
                throw .nameDoesNotMatchFolder(manifestName: manifest.name)
            }
            candidateSkills.append(LibrarySkill(manifest: manifest, source: source, folderURL: skillFolderURL))
        } catch {
            problems.append(SkillLibraryProblem(folderURL: skillFolderURL, reason: error))
        }
    }

    // A skill's folder read once: every file's bytes, checked as they were read
    // (`SkillFolderContents.readFiles`), and the manifest parsed from SKILL.md's bytes
    // among them, so what is shown or copied is exactly what was checked.
    struct ReadSkillFolder {
        let readFiles: [SkillFolderContents.ReadFile]
        let manifest: SkillManifest
    }

    static func readManifest(in skillFolderURL: URL) throws(SkillLibraryProblemReason) -> SkillManifest {
        try readSkillFolder(at: skillFolderURL).manifest
    }

    static func readSkillFolder(at skillFolderURL: URL) throws(SkillLibraryProblemReason) -> ReadSkillFolder {
        let readFiles: [SkillFolderContents.ReadFile]
        let skillFileData: Data
        do throws(SkillFolderError) {
            let contents = try SkillFolderContents.read(folderURL: skillFolderURL)
            readFiles = try contents.readFiles()
            guard let readSkillFile = readFiles.first(where: { $0.file == contents.skillFile }) else {
                throw SkillFolderError.missingSkillFile
            }
            skillFileData = readSkillFile.data
        } catch {
            throw .folder(error)
        }
        let manifest: SkillManifest
        do throws(SkillManifestError) {
            manifest = try SkillManifest(parsing: skillFileData)
        } catch {
            throw .manifest(error)
        }
        return ReadSkillFolder(readFiles: readFiles, manifest: manifest)
    }

    // The visible subfolders of `folderURL`, sorted. Anything else there (a file, a link)
    // is skipped: links are refused when a skill is read, and loose files aren't skills.
    private static func subfolders(of folderURL: URL, problems: inout [SkillLibraryProblem]) -> [URL] {
        let itemURLs: [URL]
        do {
            itemURLs = try FileManager.default.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            problems.append(SkillLibraryProblem(folderURL: folderURL, reason: .unreadableLibraryFolder(detail: error.localizedDescription)))
            return []
        }
        var subfolderURLs: [URL] = []
        for itemURL in itemURLs {
            let resourceValues: URLResourceValues
            do {
                resourceValues = try itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            } catch {
                problems.append(SkillLibraryProblem(folderURL: itemURL, reason: .folder(.unreadable(relativePath: itemURL.lastPathComponent, detail: error.localizedDescription))))
                continue
            }
            if resourceValues.isSymbolicLink == true {
                problems.append(SkillLibraryProblem(folderURL: itemURL, reason: .folder(.containsLink(relativePath: itemURL.lastPathComponent))))
            } else if resourceValues.isDirectory == true {
                subfolderURLs.append(itemURL)
            }
        }
        return subfolderURLs.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
