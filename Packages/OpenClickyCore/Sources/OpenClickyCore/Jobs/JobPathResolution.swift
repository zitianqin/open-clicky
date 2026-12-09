import Darwin
import Foundation

// Answers "where does this path really lead?". Injected into the approval-grant checks
// and `JobStore`, so tests can describe symbolic links without touching the disk.
public protocol JobFileSystemPathResolving: Sendable {
    // `absolutePath` with every symbolic link in it resolved. Components that don't exist
    // yet are kept as written (a missing name can't be a link). Nil when the path can't
    // be resolved (a dangling link, a loop, a folder that can't be read, a relative
    // path): callers treat that as unsafe.
    func resolvingSymbolicLinks(inAbsolutePath absolutePath: String) -> String?
}

// Resolves paths on the real disk with `realpath(3)`.
public struct SystemJobFileSystemPathResolver: JobFileSystemPathResolving {
    public init() {}

    public func resolvingSymbolicLinks(inAbsolutePath absolutePath: String) -> String? {
        guard absolutePath.hasPrefix(JobFileSystemPath.separator) else {
            return nil
        }
        let pathComponents = absolutePath.split(separator: JobFileSystemPath.separatorCharacter).map(String.init)
        // realpath needs every component to exist, so it resolves the longest prefix that
        // does, and the missing rest is appended as written.
        var existingComponentCount = pathComponents.count
        while existingComponentCount > 0 {
            let prefixPath = JobFileSystemPath.absolutePath(joining: pathComponents.prefix(existingComponentCount))
            let prefixExistence = Self.existence(ofItemAtPath: prefixPath)
            if prefixExistence == .unknown {
                return nil
            }
            if prefixExistence == .exists {
                break
            }
            existingComponentCount -= 1
        }
        guard let resolvedPrefixCString = realpath(JobFileSystemPath.absolutePath(joining: pathComponents.prefix(existingComponentCount)), nil) else {
            return nil
        }
        defer { free(resolvedPrefixCString) }
        let resolvedPrefixComponents = String(cString: resolvedPrefixCString).split(separator: JobFileSystemPath.separatorCharacter).map(String.init)
        return JobFileSystemPath.absolutePath(joining: resolvedPrefixComponents + pathComponents.dropFirst(existingComponentCount))
    }

    private enum ItemExistence {
        case exists
        case missing
        // Not readable (permissions): a link may hide there, so nothing is assumed.
        case unknown
    }

    // `lstat`, not `stat`: a link whose target is missing still exists here, so realpath
    // reports it as dangling instead of the name being treated as not yet created.
    private static func existence(ofItemAtPath path: String) -> ItemExistence {
        var fileStatus = stat()
        if lstat(path, &fileStatus) == 0 {
            return .exists
        }
        return errno == ENOENT ? .missing : .unknown
    }
}

// Lexical path rules shared by the grant checks and the store.
enum JobFileSystemPath {
    static let separator = "/"
    static let separatorCharacter: Character = "/"

    static func absolutePath(joining pathComponents: some Sequence<String>) -> String {
        separator + pathComponents.joined(separator: separator)
    }

    // Absolute, with no ".", ".." or empty components and no trailing "/". Grants only
    // ever hold paths in this form, so one file can't be named two ways.
    static func isNormalizedAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix(separator) else {
            return false
        }
        guard path != separator else {
            return true
        }
        let componentsAfterLeadingSeparator = path.dropFirst().split(separator: separatorCharacter, omittingEmptySubsequences: false)
        return componentsAfterLeadingSeparator.allSatisfy { pathComponent in
            !pathComponent.isEmpty && pathComponent != "." && pathComponent != ".."
        }
    }

    // `path` with "." and ".." removed without touching the disk, or nil if it isn't
    // absolute.
    static func lexicallyNormalizedAbsolutePath(_ path: String) -> String? {
        guard path.hasPrefix(separator) else {
            return nil
        }
        return URL(filePath: path).standardizedFileURL.path
    }

    // Whether `path` is `folderPath` or inside it. Both must be normalized absolute paths.
    static func isPath(_ path: String, insideOrEqualTo folderPath: String) -> Bool {
        let folderPathWithSeparator = folderPath.hasSuffix(separator) ? folderPath : folderPath + separator
        return path == folderPath || path.hasPrefix(folderPathWithSeparator)
    }
}
