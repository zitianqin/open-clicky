import Darwin
import Foundation

enum NoFollowFolderCreationError: Error, Hashable, Sendable {
    // A link sits where one of the folders should be; nothing was made through it.
    case linkOnTheWay
    case failed(detail: String)
}

// Makes a chain of folders under a base folder the system gives (Application Support),
// one at a time: each made with `mkdirat` and opened with `O_NOFOLLOW`, so a link anywhere
// on the way stops it with nothing made through the link. A folder already there is used
// as it is, except that the last one gets `lastFolderPermissions` when given (the
// browser's socket folder must be 0700 however it was made). Used for the user's skills
// folder and the browser socket folder; the walk is `NoFollowOpenFolder.open`'s.
enum NoFollowFolderCreation {
    // The permissions `mkdir` gives a user's folder (before the umask).
    static let ordinaryFolderPermissions: mode_t = 0o755

    static func createFolder(at relativePathComponents: [String], in baseFolderURL: URL, lastFolderPermissions: mode_t? = nil) throws(NoFollowFolderCreationError) {
        do throws(NoFollowFolderFilesError) {
            _ = try NoFollowOpenFolder.open(relativePathComponents, in: baseFolderURL, creating: .everyFolder, lastFolderPermissions: lastFolderPermissions)
        } catch {
            switch error {
            case .linkOnTheWay: throw .linkOnTheWay
            case .folderMissing, .failed: throw .failed(detail: error.description)
            }
        }
    }
}
