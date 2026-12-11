import Darwin
import Foundation
import UniformTypeIdentifiers

// The document open in the focused window, from its `AXDocument` (a URL string) or
// `AXURL` value, checked before anything reads it. Only a local, fully downloaded,
// regular file that isn't a link and isn't too large can be read
// (`DocumentTextExtraction`); anything else that is still a file keeps its name and type,
// which the chat gets on their own, with the reason nothing more was read. A value that
// isn't a `file://` URL (a browser's `https://` page, measured) isn't a document at all:
// the screenshot and the selection cover web pages.
//
// `resolve` only calls `lstat` and `statfs`; opening the file, which is what waits on a
// folder-consent dialog, is left to the reader. Whether `lstat` can wait too is spike R4's
// question, so call it off the main actor like the reader.
public struct FocusedDocumentReference: Hashable, Sendable {
    // The largest file read at all. Reading stops at the excerpt anyway, but a Word or
    // RTF document is parsed whole (spike R7: a 5 MB .docx took about 0.6 s), so this
    // bounds that work and the memory it takes.
    public static let maximumReadableDocumentByteCount = 25 * 1024 * 1024

    public let fileURL: URL
    // The file's name as the user sees it in the window title, never its folder.
    public let displayName: String
    // From the file name's extension; nil when the system knows no type for it.
    public let contentType: UTType?
    // The file's size when it is a regular file, whether or not it can be read (too large,
    // not local, not downloaded); nil for anything else.
    public let byteCount: Int64?
    public let readability: Readability

    public enum Readability: Hashable, Sendable {
        case readable(DocumentFileIdentity)
        case notRead(NotReadReason)
    }

    // Why the document's text wasn't read. Each says it in a few words for the chat.
    public enum NotReadReason: String, Hashable, Sendable {
        // A link could lead anywhere, including a file the user never opened.
        case link = "it is a link"
        // A package (.pages, .key, .numbers, .rtfd): a folder of parts, not one file.
        case package = "it is a package of several files"
        case notARegularFile = "it isn't a regular file"
        case tooLarge = "it is too large"
        // On a network volume or other non-local file system; reading could wait on it.
        case notLocal = "it isn't on this Mac's own disks"
        // A cloud placeholder: reading it would download it, and OpenClicky's only
        // network request of its own is its update check.
        case notDownloaded = "it isn't downloaded"
        case missing = "it couldn't be found"
        case notPermitted = "OpenClicky isn't allowed to read its folder"
    }

    // Nil when the value isn't a `file://` URL with a path.
    public static func resolve(accessibilityDocumentValue: String) -> FocusedDocumentReference? {
        guard let documentURL = URL(string: accessibilityDocumentValue) else { return nil }
        return resolve(accessibilityURLValue: documentURL)
    }

    // Nil when the URL isn't a `file://` URL with a path.
    public static func resolve(accessibilityURLValue documentURL: URL) -> FocusedDocumentReference? {
        guard documentURL.isFileURL, documentURL.scheme?.lowercased() == "file", !documentURL.path.isEmpty else { return nil }
        let fileURL = documentURL.standardizedFileURL
        let displayName = fileURL.lastPathComponent
        let contentType = UTType(filenameExtension: fileURL.pathExtension)
        func reference(_ readability: Readability, byteCount: Int64? = nil) -> FocusedDocumentReference {
            FocusedDocumentReference(fileURL: fileURL, displayName: displayName, contentType: contentType, byteCount: byteCount, readability: readability)
        }

        var fileStatus = stat()
        guard lstat(fileURL.path, &fileStatus) == 0 else {
            let lstatError = errno
            return reference(.notRead(lstatError == EPERM || lstatError == EACCES ? .notPermitted : .missing))
        }
        switch fileStatus.st_mode & S_IFMT {
        case S_IFLNK:
            return reference(.notRead(.link))
        case S_IFDIR:
            // An extension can name both a package and a flat file (`.rtfd`), and the plain
            // lookup gives the file type, so a folder is looked up as a package.
            guard let packageType = UTType(filenameExtension: fileURL.pathExtension, conformingTo: .package), packageType.isDeclared else {
                return reference(.notRead(.notARegularFile))
            }
            return FocusedDocumentReference(fileURL: fileURL, displayName: displayName, contentType: packageType, byteCount: nil, readability: .notRead(.package))
        case S_IFREG:
            break
        default:
            return reference(.notRead(.notARegularFile))
        }
        let regularFileByteCount = Int64(fileStatus.st_size)
        // A dataless file is a cloud placeholder whose contents aren't on this Mac.
        guard fileStatus.st_flags & UInt32(SF_DATALESS) == 0 else {
            return reference(.notRead(.notDownloaded), byteCount: regularFileByteCount)
        }
        guard fileStatus.st_size <= maximumReadableDocumentByteCount else {
            return reference(.notRead(.tooLarge), byteCount: regularFileByteCount)
        }
        var fileSystemStatus = statfs()
        guard statfs(fileURL.path, &fileSystemStatus) == 0 else {
            let statfsError = errno
            return reference(.notRead(statfsError == EPERM || statfsError == EACCES ? .notPermitted : .missing), byteCount: regularFileByteCount)
        }
        guard fileSystemStatus.f_flags & UInt32(MNT_LOCAL) != 0 else {
            return reference(.notRead(.notLocal), byteCount: regularFileByteCount)
        }
        return reference(.readable(DocumentFileIdentity(fileStatus: fileStatus)), byteCount: regularFileByteCount)
    }
}

// Which file, in which state: the reader checks it again on the opened file, so a file
// swapped or changed after `resolve` is refused, and the extraction cache uses it as its key.
public struct DocumentFileIdentity: Hashable, Sendable {
    public let deviceID: Int64
    public let inode: UInt64
    public let byteCount: Int64
    public let modificationSeconds: Int
    public let modificationNanoseconds: Int

    init(fileStatus: stat) {
        deviceID = Int64(fileStatus.st_dev)
        inode = UInt64(fileStatus.st_ino)
        byteCount = Int64(fileStatus.st_size)
        modificationSeconds = fileStatus.st_mtimespec.tv_sec
        modificationNanoseconds = fileStatus.st_mtimespec.tv_nsec
    }
}
