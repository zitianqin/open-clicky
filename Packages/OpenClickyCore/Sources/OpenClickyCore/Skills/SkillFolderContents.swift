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
    // A listed file or folder changed between listing the folder and reading it.
    case changedWhileReading(relativePath: String)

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
        case .changedWhileReading(let relativePath):
            return "\(relativePath) changed while it was being read; try again"
        }
    }
}

// The files of one skill's folder, checked: regular files and folders only (no links, at
// any depth), bounded in count, size and depth. Hidden files (.DS_Store and the like) are
// skipped, here and in the copy. The folder is the user's and can change at any time, so
// `readFiles` checks again as it reads, and a copy reads the folder afresh.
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

    // A file's bytes, as read from the folder.
    struct ReadFile: Hashable, Sendable {
        let file: File
        let data: Data
    }

    // Every file's bytes, in `files` order. The folder can change after `read` listed it,
    // so the listing's checks are made again on what is opened and read: each path is
    // opened one component at a time from the skill's folder without following links, so
    // a folder swapped for a link since the listing is refused rather than followed; each
    // file must still be a regular file of the listed size; and the SKILL.md limit and
    // the folder's running total are applied to the bytes actually read. What this
    // returns is exactly what the caller may show or copy.
    func readFiles() throws(SkillFolderError) -> [ReadFile] {
        var readFiles: [ReadFile] = []
        var totalByteCount = 0
        for file in files {
            let fileData = try data(of: file)
            if file == skillFile, fileData.count > Self.maximumSkillFileByteCount {
                throw .skillFileTooLarge(byteLimit: Self.maximumSkillFileByteCount)
            }
            totalByteCount += fileData.count
            guard totalByteCount <= Self.maximumTotalByteCount else {
                throw .tooLarge(byteLimit: Self.maximumTotalByteCount)
            }
            readFiles.append(ReadFile(file: file, data: fileData))
        }
        return readFiles
    }

    private func data(of file: File) throws(SkillFolderError) -> Data {
        let fileDescriptor = try openWithoutFollowingLinks(file)
        let fileHandle = FileHandle(fileDescriptor: fileDescriptor, closeOnDealloc: true)
        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0 else {
            throw .unreadable(relativePath: file.relativePath, detail: String(cString: strerror(errno)))
        }
        guard fileStatus.st_mode & S_IFMT == S_IFREG else {
            throw .containsSpecialFile(relativePath: file.relativePath)
        }
        guard Int(fileStatus.st_size) == file.byteCount else {
            throw .changedWhileReading(relativePath: file.relativePath)
        }
        let fileData: Data
        do {
            fileData = try fileHandle.readToEnd() ?? Data()
        } catch {
            throw .unreadable(relativePath: file.relativePath, detail: error.localizedDescription)
        }
        // Grown or cut between `fstat` and the read.
        guard fileData.count == file.byteCount else {
            throw .changedWhileReading(relativePath: file.relativePath)
        }
        return fileData
    }

    // Opens the skill's folder, each folder on the way with `O_DIRECTORY | O_NOFOLLOW`
    // through `openat`, then the file with `O_NOFOLLOW` (and `O_NONBLOCK`, so a FIFO put in
    // its place can't block the read; `fstat` then refuses it). The folder's own path
    // above the skill is the user's setting and is used as it is.
    private func openWithoutFollowingLinks(_ file: File) throws(SkillFolderError) -> Int32 {
        let directoryOpenFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var directoryDescriptor = open(folderURL.path, directoryOpenFlags)
        guard directoryDescriptor >= 0 else {
            throw Self.openError(errno, relativePath: "the skill's folder")
        }
        defer { close(directoryDescriptor) }
        var openedPathComponents: [String] = []
        for folderName in file.relativePathComponents.dropLast() {
            openedPathComponents.append(folderName)
            let subfolderDescriptor = openat(directoryDescriptor, folderName, directoryOpenFlags)
            guard subfolderDescriptor >= 0 else {
                throw Self.openError(errno, of: folderName, in: directoryDescriptor, relativePath: openedPathComponents.joined(separator: "/"))
            }
            close(directoryDescriptor)
            directoryDescriptor = subfolderDescriptor
        }
        guard let fileName = file.relativePathComponents.last else {
            throw .unreadable(relativePath: file.relativePath, detail: "empty path")
        }
        let fileDescriptor = openat(directoryDescriptor, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            throw Self.openError(errno, of: fileName, in: directoryDescriptor, relativePath: file.relativePath)
        }
        return fileDescriptor
    }

    // Why `openat` refused `itemName`. A link where a file was listed gives ELOOP
    // (O_NOFOLLOW), but where a folder was, ENOTDIR (O_DIRECTORY is checked first, measured
    // on macOS 27.2), as a file there does; so the item is looked at, without following it.
    private static func openError(_ openErrorNumber: Int32, of itemName: String, in directoryDescriptor: Int32, relativePath: String) -> SkillFolderError {
        var itemStatus = stat()
        if fstatat(directoryDescriptor, itemName, &itemStatus, AT_SYMLINK_NOFOLLOW) == 0, itemStatus.st_mode & S_IFMT == S_IFLNK {
            return .containsLink(relativePath: relativePath)
        }
        return openError(openErrorNumber, relativePath: relativePath)
    }

    private static func openError(_ openErrorNumber: Int32, relativePath: String) -> SkillFolderError {
        switch openErrorNumber {
        case ELOOP:
            return .containsLink(relativePath: relativePath)
        case ENOTDIR, ENOENT:
            return .changedWhileReading(relativePath: relativePath)
        default:
            return .unreadable(relativePath: relativePath, detail: String(cString: strerror(openErrorNumber)))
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
