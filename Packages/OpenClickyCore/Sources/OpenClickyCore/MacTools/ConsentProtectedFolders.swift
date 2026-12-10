import Darwin
import Foundation

// The folders macOS asks about before an app's first read (Desktop, Documents, Downloads),
// and asking about them from the user's click.
//
// No API says whether OpenClicky may read one without risking the prompt: `stat` and
// `lstat` succeed either way, and the first `open` or listing blocks until the user
// answers (spike R4). So OpenClicky doesn't guess. The user turns on "Desktop, Documents
// and Downloads" for Mac apps in Settings, that click lists each folder (which shows the
// prompt then, never from a job, plan D5), and the folders whose listing worked are
// saved as granted and passed to the helper (`MacAppsHelperArguments`). A later revoke in
// System Settings is denied at once (no prompt) and the copy fails; OpenClicky can't
// notice it until the user turns the switch on again.
public enum ConsentProtectedFolders {
    // As the system names them for this user: the one list, used here and by
    // `JobAttachmentCopy.forCurrentUser`.
    public static var folderURLs: [URL] {
        let consentProtectedDirectories: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory, .downloadsDirectory]
        return consentProtectedDirectories.flatMap { FileManager.default.urls(for: $0, in: .userDomainMask) }
    }

    public enum ReadOutcome: Hashable, Sendable {
        case granted
        // Denied now or earlier (EPERM or EACCES).
        case notGranted
        // Missing, or another error: not granted either, with why.
        case failed(errorNumber: Int32)
    }

    // Lists each folder once and says which may be read. Blocks for as long as a prompt is
    // up, so call it off the main actor, and only from the user's click.
    public static func readAccessFromUserClick(to folderURLs: [URL]) -> [(folderURL: URL, outcome: ReadOutcome)] {
        folderURLs.map { folderURL in (folderURL, readOutcome(ofListing: folderURL)) }
    }

    static func readOutcome(ofListing folderURL: URL) -> ReadOutcome {
        guard let directoryStream = opendir(folderURL.path) else {
            return outcome(forErrorNumber: errno)
        }
        defer { closedir(directoryStream) }
        // Reads one entry too, as the measured listing did (R4), so the answer is the
        // one a real read gets. Nil with errno 0 is only the end of an empty folder.
        errno = 0
        if readdir(directoryStream) == nil, errno != 0 {
            return outcome(forErrorNumber: errno)
        }
        return .granted
    }

    static func outcome(forErrorNumber errorNumber: Int32) -> ReadOutcome {
        switch errorNumber {
        case EPERM, EACCES: return .notGranted
        default: return .failed(errorNumber: errorNumber)
        }
    }
}
