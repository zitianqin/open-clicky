import Darwin
import Foundation

// Why a skill's folder can't be used or copied. Each description is one line for the
// skill's row in Settings or the job's failure.
public enum SkillFolderError: Error, Hashable, Sendable, CustomStringConvertible {
    case notAFolder(path: String)
    case missingSkillFile
    // A link could lead anywhere, so a job would get a copy of whatever it points at.
    case containsLink(relativePath: String)
    case containsSpecialFile(relativePath: String)
    case tooDeep(relativePath: String)
    case tooManyFiles(limit: Int)
    case tooLarge(byteLimit: Int)
    case skillFileTooLarge(byteLimit: Int)
    case unreadable(relativePath: String, detail: String)

    public var description: String {
        switch self {
        case .notAFolder(let path):
            return "\(path) isn't a folder"
        case .missingSkillFile:
            return "The folder has no \(SkillFolderContents.skillFileName)"
        case .containsLink(let relativePath):
            return "\(relativePath) is a link; skills can't contain links"
        case .containsSpecialFile(let relativePath):
            return "\(relativePath) isn't a regular file or folder"
        case .tooDeep(let relativePath):
            return "\(relativePath) is nested more than \(SkillFolderContents.maximumFolderDepth) folders deep"
        case .tooManyFiles(let limit):
            return "The skill has more than \(limit) files"
        case .tooLarge(let byteLimit):
            return "The skill is larger than \(ByteCountFormatter.string(fromByteCount: Int64(byteLimit), countStyle: .file))"
        case .skillFileTooLarge(let byteLimit):
            return "\(SkillFolderContents.skillFileName) is larger than \(ByteCountFormatter.string(fromByteCount: Int64(byteLimit), countStyle: .file))"
        case .unreadable(let relativePath, let detail):
            return "Couldn't read \(relativePath): \(detail)"
        }
    }
}

// The files of one skill's folder, checked: regular files and folders only (no links, at
// any depth), bounded in count, size and depth. Hidden files (.DS_Store and the like) are
// skipped, here and in the copy. Reading the folder again before a copy is what makes the
// copy safe: the folder is the user's and can change between a scan and a job's start.
struct SkillFolderContents: Hashable, Sendable {
    static let skillFileName = "SKILL.md"
    // A skill is instructions plus a few references or templates. The limits keep one
    // folder from filling every job folder it is copied into; the largest bundled skill
    // is 35 KB in 2 files.
    static let maximumFileCount = 64
    static let maximumTotalByteCount = 2 * 1024 * 1024
    // The part the job reads first; Claude Code reads long files in pieces anyway.
    static let maximumSkillFileByteCount = 256 * 1024
    static let maximumFolderDepth = 4

    struct File: Hashable, Sendable {
        // Path components below the skill's folder, for example ["references", "a.md"].
        let relativePathComponents: [String]
        let byteCount: Int

        var relativePath: String { relativePathComponents.joined(separator: "/") }
    }

    let folderURL: URL
    // Sorted by path, folders' contents after their parents, SKILL.md included.
    let files: [File]
    // SKILL.md, which every skill has (`read` refuses a folder without it).
    let skillFile: File

    static func read(folderURL: URL) throws(SkillFolderError) -> SkillFolderContents {
        guard case .directory = itemKind(at: folderURL.path) else {
            throw .notAFolder(path: folderURL.path)
        }
        var files: [File] = []
        var totalByteCount = 0
        try collectFiles(in: folderURL, relativePathComponents: [], into: &files, totalByteCount: &totalByteCount)
        guard let skillFile = files.first(where: { $0.relativePathComponents == [skillFileName] }) else {
            throw .missingSkillFile
        }
        guard skillFile.byteCount <= maximumSkillFileByteCount else {
            throw .skillFileTooLarge(byteLimit: maximumSkillFileByteCount)
        }
        return SkillFolderContents(folderURL: folderURL, files: files, skillFile: skillFile)
    }

    // The file's bytes, read without following a link in its place (a check made when the
    // folder was read can't be relied on now) and refused past the folder's size limit.
    func data(of file: File) throws(SkillFolderError) -> Data {
        let fileURL = file.relativePathComponents.reduce(folderURL) { partialURL, pathComponent in
            partialURL.appending(path: pathComponent, directoryHint: .notDirectory)
        }
        let fileDescriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            let openErrorNumber = errno
            if openErrorNumber == ELOOP {
                throw .containsLink(relativePath: file.relativePath)
            }
            throw .unreadable(relativePath: file.relativePath, detail: String(cString: strerror(openErrorNumber)))
        }
        let fileHandle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: true)
        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0 else {
            throw .unreadable(relativePath: file.relativePath, detail: String(cString: strerror(errno)))
        }
        guard fileStatus.st_mode & S_IFMT == S_IFREG else {
            throw .containsSpecialFile(relativePath: file.relativePath)
        }
        guard fileStatus.st_size <= Self.maximumTotalByteCount else {
            throw .tooLarge(byteLimit: Self.maximumTotalByteCount)
        }
        do {
            return try fileHandle.readToEnd() ?? Data()
        } catch {
            throw .unreadable(relativePath: file.relativePath, detail: error.localizedDescription)
        }
    }

    private static func collectFiles(
        in directoryURL: URL,
        relativePathComponents: [String],
        into files: inout [File],
        totalByteCount: inout Int
    ) throws(SkillFolderError) {
        let itemNames: [String]
        do {
            itemNames = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
        } catch {
            throw .unreadable(relativePath: relativePathComponents.isEmpty ? "the folder" : relativePathComponents.joined(separator: "/"), detail: error.localizedDescription)
        }
        for itemName in itemNames.sorted() where !itemName.hasPrefix(".") {
            let itemRelativePathComponents = relativePathComponents + [itemName]
            let itemRelativePath = itemRelativePathComponents.joined(separator: "/")
            let itemURL = directoryURL.appending(path: itemName)
            switch itemKind(at: itemURL.path) {
            case .directory:
                guard itemRelativePathComponents.count < maximumFolderDepth else {
                    throw .tooDeep(relativePath: itemRelativePath)
                }
                try collectFiles(in: itemURL, relativePathComponents: itemRelativePathComponents, into: &files, totalByteCount: &totalByteCount)
            case .regularFile(let byteCount):
                files.append(File(relativePathComponents: itemRelativePathComponents, byteCount: byteCount))
                guard files.count <= maximumFileCount else {
                    throw .tooManyFiles(limit: maximumFileCount)
                }
                totalByteCount += byteCount
                guard totalByteCount <= maximumTotalByteCount else {
                    throw .tooLarge(byteLimit: maximumTotalByteCount)
                }
            case .symbolicLink:
                throw .containsLink(relativePath: itemRelativePath)
            case .other:
                throw .containsSpecialFile(relativePath: itemRelativePath)
            case .unreadable(let detail):
                throw .unreadable(relativePath: itemRelativePath, detail: detail)
            }
        }
    }

    private enum ItemKind {
        case directory
        case regularFile(byteCount: Int)
        case symbolicLink
        case other
        case unreadable(detail: String)
    }

    // `lstat`, not `stat`: a link is reported as the link, never as what it points at.
    private static func itemKind(at path: String) -> ItemKind {
        var fileStatus = stat()
        guard lstat(path, &fileStatus) == 0 else {
            return .unreadable(detail: String(cString: strerror(errno)))
        }
        switch fileStatus.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFREG:
            return .regularFile(byteCount: Int(fileStatus.st_size))
        case S_IFLNK:
            return .symbolicLink
        default:
            return .other
        }
    }
}
