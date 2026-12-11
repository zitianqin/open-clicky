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

// One existing folder, opened by walking from a base folder the system gives (Application
// Support) one component at a time with `O_NOFOLLOW`, so a link anywhere on the way stops
// it; and the few file operations OpenClicky does in folders it shares with other apps (a
// browser's `NativeMessagingHosts`) or keeps for the user (the extension's copy): read,
// replace atomically and remove one named file, each relative to the open folder and never
// following a link. Close it with `close()`.
final class NoFollowOpenFolder {
    private let folderDescriptor: Int32
    private var isClosed = false

    // The largest file `contents(ofFileNamed:)` reads; those files are small JSON and code.
    static let maximumReadByteCount = 4 * 1024 * 1024

    private init(folderDescriptor: Int32) {
        self.folderDescriptor = folderDescriptor
    }

    deinit { close() }

    // `relativePathComponents` may be empty (the base folder itself). With `creatingLast`,
    // the last folder is made (`mkdirat`) when missing; every folder before it must exist.
    static func open(_ relativePathComponents: [String], in baseFolderURL: URL, creatingLast: Bool = false) throws(NoFollowFolderFilesError) -> NoFollowOpenFolder {
        var currentFolderDescriptor = Darwin.open(baseFolderURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFolderDescriptor >= 0 else {
            throw errno == ENOENT ? .folderMissing : .lastSystemError()
        }
        for (componentIndex, pathComponent) in relativePathComponents.enumerated() {
            if creatingLast, componentIndex == relativePathComponents.count - 1,
               mkdirat(currentFolderDescriptor, pathComponent, NoFollowFolderCreation.ordinaryFolderPermissions) != 0, errno != EEXIST {
                let creationError = NoFollowFolderFilesError.lastSystemError()
                Darwin.close(currentFolderDescriptor)
                throw creationError
            }
            let childFolderDescriptor = openat(currentFolderDescriptor, pathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFolderDescriptor >= 0 else {
                let openErrorNumber = errno
                // With O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR (FINDINGS via
                // `NoFollowFolderCreation`), so the item is looked at to say which it was.
                var childStatus = stat()
                let isLink = fstatat(currentFolderDescriptor, pathComponent, &childStatus, AT_SYMLINK_NOFOLLOW) == 0 && childStatus.st_mode & S_IFMT == S_IFLNK
                Darwin.close(currentFolderDescriptor)
                if isLink { throw .linkOnTheWay }
                if openErrorNumber == ENOENT { throw .folderMissing }
                throw .failed(detail: String(cString: strerror(openErrorNumber)))
            }
            Darwin.close(currentFolderDescriptor)
            currentFolderDescriptor = childFolderDescriptor
        }
        return NoFollowOpenFolder(folderDescriptor: currentFolderDescriptor)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        Darwin.close(folderDescriptor)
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

    // The names of the regular files and links directly in the folder (not `.` or `..`).
    func fileNames() throws(NoFollowFolderFilesError) -> [String] {
        let listingDescriptor = openat(folderDescriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listingDescriptor >= 0, let folderStream = fdopendir(listingDescriptor) else {
            throw .lastSystemError()
        }
        defer { closedir(folderStream) }
        var fileNames: [String] = []
        while let folderEntry = readdir(folderStream) {
            let entryName = withUnsafeBytes(of: folderEntry.pointee.d_name) { nameBytes in
                String(decoding: nameBytes.prefix(Int(folderEntry.pointee.d_namlen)), as: UTF8.self)
            }
            let entryType = Int32(folderEntry.pointee.d_type)
            if entryType == DT_REG || entryType == DT_LNK {
                fileNames.append(entryName)
            }
        }
        return fileNames
    }
}
