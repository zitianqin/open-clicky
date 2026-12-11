import Darwin
import Foundation

public enum NoFollowFolderCreationError: Error, Hashable, Sendable {
    // A link sits where one of the folders should be; nothing was made through it.
    case linkOnTheWay
    case failed(detail: String)
}

// Makes a chain of folders under a base folder the system gives (Application Support),
// one at a time: each made with `mkdirat` and opened with `O_NOFOLLOW`, so a link anywhere
// on the way stops it with nothing made through the link. A folder already there is used
// as it is, except that the last one gets `lastFolderPermissions` when given (the
// browser's socket folder must be 0700 however it was made). Used for the user's skills
// folder and the browser socket folder.
enum NoFollowFolderCreation {
    // The permissions `mkdir` gives a user's folder (before the umask).
    static let ordinaryFolderPermissions: mode_t = 0o755

    static func createFolder(at relativePathComponents: [String], in baseFolderURL: URL, lastFolderPermissions: mode_t? = nil) throws(NoFollowFolderCreationError) {
        var currentFolderDescriptor = open(baseFolderURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFolderDescriptor >= 0 else {
            throw .failed(detail: String(cString: strerror(errno)))
        }
        defer { close(currentFolderDescriptor) }
        for (componentIndex, pathComponent) in relativePathComponents.enumerated() {
            let isLastFolder = componentIndex == relativePathComponents.count - 1
            let newFolderPermissions = isLastFolder ? (lastFolderPermissions ?? ordinaryFolderPermissions) : ordinaryFolderPermissions
            if mkdirat(currentFolderDescriptor, pathComponent, newFolderPermissions) != 0 && errno != EEXIST {
                throw .failed(detail: String(cString: strerror(errno)))
            }
            let childFolderDescriptor = openat(currentFolderDescriptor, pathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFolderDescriptor >= 0 else {
                // With O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR on macOS
                // (measured), not ELOOP, so the item is looked at to say which it was.
                let openFailureDetail = String(cString: strerror(errno))
                var childStatus = stat()
                if fstatat(currentFolderDescriptor, pathComponent, &childStatus, AT_SYMLINK_NOFOLLOW) == 0, childStatus.st_mode & S_IFMT == S_IFLNK {
                    throw .linkOnTheWay
                }
                throw .failed(detail: openFailureDetail)
            }
            close(currentFolderDescriptor)
            currentFolderDescriptor = childFolderDescriptor
            if isLastFolder, let lastFolderPermissions, fchmod(currentFolderDescriptor, lastFolderPermissions) != 0 {
                throw .failed(detail: String(cString: strerror(errno)))
            }
        }
    }
}
