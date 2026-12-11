import Foundation

// A job's own folder, where its agent works (the CLI's cwd) and leaves its results:
//   <slug>-<shortID>/
//     output/     deliverables
//     tmp/        the child's TMPDIR
//     memory.md   the agent's note to itself across turns
//     skills/     copies of the skills enabled when the job was created, one folder each
//                 (`JobSkillSnapshot`); absent when there were none
//     attachments/ files copied in from the user's Mac (`JobAttachmentCopy`); made by the
//                 first copy
public struct JobWorkspace: Hashable, Sendable {
    static let outputFolderName = "output"
    static let temporaryFolderName = "tmp"
    static let memoryFileName = "memory.md"
    static let skillsFolderName = "skills"
    static let attachmentsFolderName = "attachments"

    public let folderURL: URL

    public init(folderURL: URL) {
        self.folderURL = folderURL
    }

    public var outputFolderURL: URL {
        folderURL.appending(path: Self.outputFolderName, directoryHint: .isDirectory)
    }

    public var temporaryFolderURL: URL {
        folderURL.appending(path: Self.temporaryFolderName, directoryHint: .isDirectory)
    }

    var skillsFolderURL: URL {
        folderURL.appending(path: Self.skillsFolderName, directoryHint: .isDirectory)
    }

    public var memoryFileURL: URL {
        folderURL.appending(path: Self.memoryFileName, directoryHint: .notDirectory)
    }

    // An output file the job's agent reported (`JobFinalMessage.outputFiles`), as a URL
    // inside this folder, or nil when the path leads outside it (links resolved; see
    // `JobStore.isItem`). The path was written by a model that read web pages, so the
    // app only ever reveals the result in Finder, never opens it. A relative path is
    // read from the job folder, the agent's working folder.
    public func outputFileURL(forReportedPath reportedPath: String) -> URL? {
        let trimmedReportedPath = reportedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReportedPath.isEmpty else { return nil }
        let reportedFileURL = trimmedReportedPath.hasPrefix("/")
            ? URL(filePath: trimmedReportedPath, directoryHint: .notDirectory)
            : folderURL.appending(path: trimmedReportedPath, directoryHint: .notDirectory)
        let standardizedFileURL = reportedFileURL.standardizedFileURL
        // The folder itself isn't an output file.
        guard JobStore.isItem(at: standardizedFileURL, insideFolder: folderURL),
              !JobStore.isItem(at: folderURL, insideFolder: standardizedFileURL) else {
            return nil
        }
        return standardizedFileURL
    }

    // False once the user has moved or deleted the folder. The agent's session is tied to
    // that folder (Claude keys sessions by working folder), so such a job can't be resumed.
    public var isFolderPresent: Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

public enum JobWorkspaceError: Error, Hashable, Sendable, CustomStringConvertible {
    case couldNotCreate(path: String, detail: String)
    // Defence in depth: the sanitised name still resolved outside the agent folder.
    case folderNameEscapesAgentFolder(folderName: String)

    public var description: String {
        switch self {
        case .couldNotCreate(let path, let detail):
            return "Couldn't create the job folder at \(path): \(detail)"
        case .folderNameEscapesAgentFolder(let folderName):
            return "The job folder name \(folderName) would be outside the agent folder"
        }
    }
}

public enum JobWorkspaceLayout {
    // Outside Desktop, Documents and Downloads, so creating it triggers no privacy prompt.
    static let defaultAgentFolderName = "OpenClicky Jobs"
    // Long enough to recognise a job in Finder, far below APFS's 255-byte name limit
    // (the short id and separator are added after it).
    static let maximumSlugUTF8ByteCount = 64
    // Used when nothing printable is left of the title.
    static let fallbackSlug = "job"
    static let slugAndShortIDSeparator = "-"

    // A path a job's agent reported, for a card's activity line: inside the job folder it
    // reads better relative to it ("output/notes.md"); anywhere else it is kept whole.
    static func displayPath(_ path: String, inJobFolderAt jobFolderPath: String) -> String {
        let jobFolderPrefix = jobFolderPath.hasSuffix("/") ? jobFolderPath : jobFolderPath + "/"
        return path.hasPrefix(jobFolderPrefix) ? String(path.dropFirst(jobFolderPrefix.count)) : path
    }

    public static func defaultAgentFolderURL(homeDirectoryURL: URL) -> URL {
        homeDirectoryURL.appending(path: defaultAgentFolderName, directoryHint: .isDirectory)
    }

    // Creates the job's folder and its contents inside `agentFolderURL` (created too if
    // it doesn't exist yet). Fails if the folder already exists rather than sharing it
    // with another job. A failure part-way leaves what was created; the name holds the
    // job's unique short id, so no other job will collide with it.
    public static func createWorkspace(forJobID jobID: JobID, title: String, inAgentFolder agentFolderURL: URL) throws(JobWorkspaceError) -> JobWorkspace {
        let workspace = JobWorkspace(folderURL: try workspaceFolderURL(named: folderName(forJobID: jobID, title: title), inAgentFolder: agentFolderURL))
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: workspace.folderURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // No intermediate directories: this fails if the job folder already exists.
            try fileManager.createDirectory(at: workspace.folderURL, withIntermediateDirectories: false)
            try fileManager.createDirectory(at: workspace.outputFolderURL, withIntermediateDirectories: false)
            try fileManager.createDirectory(at: workspace.temporaryFolderURL, withIntermediateDirectories: false)
            try Data().write(to: workspace.memoryFileURL, options: .withoutOverwriting)
        } catch {
            throw .couldNotCreate(path: workspace.folderURL.path, detail: error.localizedDescription)
        }
        return workspace
    }

    // The one place a job folder's path is built: `folderName` directly inside the
    // (lexically normalised) agent folder. Defence in depth, since the sanitised name
    // should never be "..", contain a "/", or otherwise lead elsewhere. Links on disk
    // aren't looked at here; `JobStore` checks the folder itself before using it.
    static func workspaceFolderURL(named folderName: String, inAgentFolder agentFolderURL: URL) throws(JobWorkspaceError) -> URL {
        let standardizedAgentFolderURL = agentFolderURL.standardizedFileURL
        let workspaceFolderURL = standardizedAgentFolderURL.appending(path: folderName, directoryHint: .isDirectory).standardizedFileURL
        guard workspaceFolderURL.deletingLastPathComponent().standardizedFileURL.path == standardizedAgentFolderURL.path,
              workspaceFolderURL.lastPathComponent == folderName else {
            throw .folderNameEscapesAgentFolder(folderName: folderName)
        }
        return workspaceFolderURL
    }

    static func folderName(forJobID jobID: JobID, title: String) -> String {
        slug(fromTitle: title) + slugAndShortIDSeparator + jobID.shortID.rawValue
    }

    // Turns a title the chat agent wrote (untrusted) into one safe folder name part:
    // - NFC-normalised, so the name compares and displays the same everywhere
    // - path separators ("/", and ":" which Finder shows as "/") and "\" become "-"
    // - control characters and bidirectional controls (an override can make
    //   "exe.txt" display as "txt.exe") are dropped; other formatting characters stay,
    //   because emoji sequences and some scripts need the zero-width joiner; line
    //   breaks and other whitespace runs become one space
    // - ".." collapses to "."; leading dots (hidden or relative names) and leading
    //   dashes (which read as command-line options) are removed, as are trailing dots
    //   and spaces
    // - bounded to `maximumSlugUTF8ByteCount` bytes on a character boundary
    static func slug(fromTitle title: String) -> String {
        let pathSeparatorCharacters: Set<Unicode.Scalar> = ["/", ":", "\\"]
        let droppedGeneralCategories: Set<Unicode.GeneralCategory> = [.control, .surrogate, .privateUse, .unassigned]
        let replacementForPathSeparator: Unicode.Scalar = "-"
        let replacementForWhitespace: Unicode.Scalar = " "

        var sanitizedScalars = String.UnicodeScalarView()
        for scalar in title.precomposedStringWithCanonicalMapping.unicodeScalars {
            if pathSeparatorCharacters.contains(scalar) {
                sanitizedScalars.append(replacementForPathSeparator)
            } else if scalar.properties.isWhitespace {
                sanitizedScalars.append(replacementForWhitespace)
            } else if scalar.properties.isBidiControl || droppedGeneralCategories.contains(scalar.properties.generalCategory) {
                continue
            } else {
                sanitizedScalars.append(scalar)
            }
        }

        var slug = String(sanitizedScalars)
            .replacing(/\ {2,}/, with: " ")
            .replacing(/\.{2,}/, with: ".")
        slug = String(slug.drop { $0 == "." || $0 == "-" || $0 == " " })
        slug = boundedToMaximumByteCount(slug)
        while let lastCharacter = slug.last, lastCharacter == "." || lastCharacter == " " {
            slug.removeLast()
        }
        return slug.isEmpty ? fallbackSlug : slug
    }

    private static func boundedToMaximumByteCount(_ slug: String) -> String {
        var boundedSlug = ""
        for character in slug {
            guard boundedSlug.utf8.count + character.utf8.count <= maximumSlugUTF8ByteCount else { break }
            boundedSlug.append(character)
        }
        return boundedSlug
    }
}
