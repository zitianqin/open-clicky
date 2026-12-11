import Darwin
import Foundation

public enum NoFollowFolderFilesError: Error, Hashable, Sendable, CustomStringConvertible {
    // A folder on the way isn't there.
    case folderMissing
    // A link sits where a folder or the file should be; nothing was read or written through it.
    case linkOnTheWay
    case failed(detail: String)

    public var description: String {
        switch self {
        case .folderMissing: return "The folder isn't there."
        case .linkOnTheWay: return "A link sits where a folder should be, so nothing was written."
        case .failed(let detail): return detail
        }
    }

    static func lastSystemError() -> NoFollowFolderFilesError {
        .failed(detail: String(cString: strerror(errno)))
    }
}

// One folder, opened by walking from a base folder the system gives (Application Support)
// one component at a time with `O_NOFOLLOW`, so a link anywhere on the way stops it,
// optionally making the missing folders on the way (`FolderCreation`); and the few file
// operations OpenClicky does in folders it shares with other apps (a browser's
// `NativeMessagingHosts`) or keeps for the user (the extension's copy): list, read, replace
// atomically and remove, each relative to the open folder and never following a link.
// The folder is closed when the object goes away.
final class NoFollowOpenFolder {
    // Which folders on the way `open` makes when missing (`mkdirat`, so a link is never
    // made through). A folder already there is used as it is.
    enum FolderCreation {
        case none
        case lastFolder
        case everyFolder
    }

    private let folderDescriptor: Int32

    // The largest file `contents(ofFileNamed:)` reads; those files are small JSON and code.
    static let maximumReadByteCount = 4 * 1024 * 1024
    // How deep `removeFolderTree(named:)` goes before refusing.
    static let maximumRemovedFolderDepth = 8

    private init(folderDescriptor: Int32) {
        self.folderDescriptor = folderDescriptor
    }

    // The folder stays open while the object lives.
    deinit { Darwin.close(folderDescriptor) }

    // `relativePathComponents` may be empty (the base folder itself). With a
    // `lastFolderPermissions`, the last folder gets them (`fchmod`) whether it was made now
    // or was there already.
    static func open(_ relativePathComponents: [String], in baseFolderURL: URL, creating folderCreation: FolderCreation = .none, lastFolderPermissions: mode_t? = nil) throws(NoFollowFolderFilesError) -> NoFollowOpenFolder {
        let baseFolderDescriptor = Darwin.open(baseFolderURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard baseFolderDescriptor >= 0 else {
            throw errno == ENOENT ? .folderMissing : .lastSystemError()
        }
        let openFolder = NoFollowOpenFolder(folderDescriptor: baseFolderDescriptor)
        var currentFolder = openFolder
        for (componentIndex, pathComponent) in relativePathComponents.enumerated() {
            let isLastFolder = componentIndex == relativePathComponents.count - 1
            let isMadeWhenMissing = folderCreation == .everyFolder || (folderCreation == .lastFolder && isLastFolder)
            let newFolderPermissions = isLastFolder ? (lastFolderPermissions ?? NoFollowFolderCreation.ordinaryFolderPermissions) : NoFollowFolderCreation.ordinaryFolderPermissions
            if isMadeWhenMissing, mkdirat(currentFolder.folderDescriptor, pathComponent, newFolderPermissions) != 0, errno != EEXIST {
                throw .lastSystemError()
            }
            currentFolder = try currentFolder.openedSubfolder(named: pathComponent)
            if isLastFolder, let lastFolderPermissions, fchmod(currentFolder.folderDescriptor, lastFolderPermissions) != 0 {
                throw .lastSystemError()
            }
        }
        return currentFolder
    }

    // The folder by that name directly in this one, never through a link. With
    // O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR on macOS (measured), not ELOOP,
    // so the item is looked at to say which it was.
    private func openedSubfolder(named folderName: String) throws(NoFollowFolderFilesError) -> NoFollowOpenFolder {
        let childFolderDescriptor = openat(folderDescriptor, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard childFolderDescriptor >= 0 else {
            let openErrorNumber = errno
            var childStatus = stat()
            if fstatat(folderDescriptor, folderName, &childStatus, AT_SYMLINK_NOFOLLOW) == 0 && childStatus.st_mode & S_IFMT == S_IFLNK {
                throw .linkOnTheWay
            }
            if openErrorNumber == ENOENT { throw .folderMissing }
            throw .failed(detail: String(cString: strerror(openErrorNumber)))
        }
        return NoFollowOpenFolder(folderDescriptor: childFolderDescriptor)
    }

    // The file's bytes, or nil when there is none by that name. A link, or anything but a
    // regular file, is refused.
    func contents(ofFileNamed fileName: String) throws(NoFollowFolderFilesError) -> Data? {
        let fileDescriptor = openat(folderDescriptor, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            switch errno {
            case ENOENT: return nil
            case ELOOP: throw .linkOnTheWay
            default: throw .lastSystemError()
            }
        }
        defer { Darwin.close(fileDescriptor) }
        var fileStatus = stat()
        guard fstat(fileDescriptor, &fileStatus) == 0 else { throw .lastSystemError() }
        guard fileStatus.st_mode & S_IFMT == S_IFREG else { throw .failed(detail: "\(fileName) isn't a file") }
        guard fileStatus.st_size <= Self.maximumReadByteCount else { throw .failed(detail: "\(fileName) is too large") }
        var fileContents = Data(count: Int(fileStatus.st_size))
        let readByteCount = fileContents.withUnsafeMutableBytes { pread(fileDescriptor, $0.baseAddress, $0.count, 0) }
        guard readByteCount == fileStatus.st_size else { throw .failed(detail: "\(fileName) changed while it was read") }
        return fileContents
    }

    // Writes the bytes to a new hidden file beside it (`O_EXCL | O_NOFOLLOW`) and renames
    // that over the name, so a reader sees the old file or the new one, never part of one,
    // and a link in the file's place is replaced rather than written through.
    func replaceFile(named fileName: String, with fileContents: Data, permissions: mode_t = 0o644) throws(NoFollowFolderFilesError) {
        let temporaryFileName = ".\(fileName).\(UUID().uuidString)"
        let fileDescriptor = openat(folderDescriptor, temporaryFileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        guard fileDescriptor >= 0 else { throw .lastSystemError() }
        let writeErrorNumber = FileDescriptorWriting.writeFully(fileContents, to: fileDescriptor)
        Darwin.close(fileDescriptor)
        if let writeErrorNumber {
            unlinkat(folderDescriptor, temporaryFileName, 0)
            throw .failed(detail: String(cString: strerror(writeErrorNumber)))
        }
        guard renameat(folderDescriptor, temporaryFileName, folderDescriptor, fileName) == 0 else {
            let renameError = NoFollowFolderFilesError.lastSystemError()
            unlinkat(folderDescriptor, temporaryFileName, 0)
            throw renameError
        }
    }

    // Removes the name (a link is removed itself, never its target); nothing there is fine.
    func removeFile(named fileName: String) throws(NoFollowFolderFilesError) {
        guard unlinkat(folderDescriptor, fileName, 0) == 0 || errno == ENOENT else { throw .lastSystemError() }
    }

    // Removes a folder and everything in it, opening each subfolder without following a
    // link and removing links themselves, never what they point to. Refuses past
    // `maximumRemovedFolderDepth`.
    func removeFolderTree(named folderName: String) throws(NoFollowFolderFilesError) {
        try removeFolderTree(named: folderName, depth: 1)
    }

    private func removeFolderTree(named folderName: String, depth: Int) throws(NoFollowFolderFilesError) {
        guard depth <= Self.maximumRemovedFolderDepth else { throw .failed(detail: "\(folderName) is too deep to remove") }
        let subfolder = try openedSubfolder(named: folderName)
        for folderEntry in try subfolder.entries() {
            if folderEntry.kind == .folder {
                try subfolder.removeFolderTree(named: folderEntry.name, depth: depth + 1)
            } else {
                try subfolder.removeFile(named: folderEntry.name)
            }
        }
        guard unlinkat(folderDescriptor, folderName, AT_REMOVEDIR) == 0 || errno == ENOENT else { throw .lastSystemError() }
    }

    // Everything directly in the folder (not `.` or `..`), links as links.
    func entries() throws(NoFollowFolderFilesError) -> [FolderEntry] {
        do throws(FolderEntryListingError) {
            return try FolderEntryListing.entries(inFolder: folderDescriptor)
        } catch {
            throw .failed(detail: String(cString: strerror(error.errorNumber)))
        }
    }
}
