import Darwin
import Foundation
import os
import UniformTypeIdentifiers

// Why a file wasn't copied into a job. Each description is one line, the tool's error
// text (and later the directive's refusal), naming no path above the user's home folder.
public enum JobAttachmentCopyError: Error, Hashable, Sendable, CustomStringConvertible {
    case notAPlainAbsolutePath
    case outsideHomeFolder
    // A dot-named or Finder-hidden item on the way (~/Library is hidden): other apps' data,
    // which macOS may ask about, and nothing the user keeps as a document.
    case hiddenPathComponent(name: String)
    // A link could lead anywhere, including a folder the job must never reach.
    case link(relativePath: String)
    // Inside a package (a photo library, an app): its parts belong to the app.
    case insidePackage(name: String)
    case openClickyFolder
    // macOS asks before the first read of these folders, and a job must never cause a
    // prompt (plan D5): only folders OpenClicky has already been allowed are read.
    case folderAccessNotGranted(folderName: String)
    case notARegularFile
    case hardLinked
    case tooLarge(byteLimit: Int)
    case notLocal
    case notDownloaded
    case missing
    case changedWhileCopying
    // The tool call stopped waiting; nothing was put in place.
    case abandoned
    case unreadable(detail: String)
    case couldNotWrite(detail: String)

    public var description: String {
        switch self {
        case .notAPlainAbsolutePath:
            return "The path must be absolute, with no empty, \".\" or \"..\" parts"
        case .outsideHomeFolder:
            return "Only files in the user's home folder can be copied"
        case .hiddenPathComponent(let name):
            return "\(name) is hidden; files in hidden folders can't be copied"
        case .link(let relativePath):
            return "\(relativePath) is a link; links can't be copied or followed"
        case .insidePackage(let name):
            return "The file is inside \(name), a package; its parts can't be copied"
        case .openClickyFolder:
            return "The file is in one of OpenClicky's own folders, which jobs can't copy from"
        case .folderAccessNotGranted(let folderName):
            return "OpenClicky hasn't been allowed to read \(folderName). The user can allow it in OpenClicky's Settings › Context"
        case .notARegularFile:
            return "It isn't a regular file"
        case .hardLinked:
            return "The file has more than one name (a hard link), so it can't be copied"
        case .tooLarge(let byteLimit):
            return "The file is larger than \(ByteCountFormatter.string(fromByteCount: Int64(byteLimit), countStyle: .file))"
        case .notLocal:
            return "The file isn't on this Mac's own disks"
        case .notDownloaded:
            return "The file isn't downloaded to this Mac"
        case .missing:
            return "There's no file at that path"
        case .abandoned:
            return "The copy took too long and was stopped; nothing was copied"
        case .changedWhileCopying:
            return "The file changed while it was being copied; try again"
        case .unreadable(let detail):
            return "Couldn't read the file: \(detail)"
        case .couldNotWrite(let detail):
            return "Couldn't write the copy into the job folder: \(detail)"
        }
    }
}

// A file `checkSource` found copyable, and which file it was: `copy` refuses any other.
public struct CheckedAttachmentSource: Hashable, Sendable {
    // Below the home folder, for example ["Documents", "lease.pdf"].
    let relativePathComponents: [String]
    let identity: DocumentFileIdentity

    public var fileName: String { relativePathComponents.last ?? "" }
    public var byteCount: Int64 { identity.byteCount }
}

public struct CopiedJobAttachment: Hashable, Sendable {
    // The copy's name in attachments/, which differs from the source's when that was taken.
    public let fileName: String
    public let byteCount: Int64

    // As the job sees it, relative to its folder.
    public var relativePath: String { "\(JobWorkspace.attachmentsFolderName)/\(fileName)" }
}

// The one way a file from the user's Mac gets into a job's folder: `copy_file_into_job`
// and (S7) a document the chat attaches to a new job. Only a regular file in the user's
// home folder, reached through no link, hidden item or package, outside OpenClicky's own
// folders and outside folders macOS would ask about unless already allowed, local, fully
// downloaded and at most `maximumAttachmentByteCount`.
//
// `checkSource` opens nothing: it reads names and metadata (`lstat`, and the link
// resolution `JobStore.isItem` does), which never wait on a consent prompt (spike R4),
// and the same rule decides which Spotlight results the job is shown (`isOfferable`).
// `copy` then opens each folder from the home folder down with `openat`
// and `O_NOFOLLOW` and the file with `O_NOFOLLOW | O_NONBLOCK`, so a folder or file swapped
// for a link since the check is refused rather than followed, and the opened file must
// still be the one checked (device, inode, size, modification time). The destination is
// opened the same way: the job can write in its own folder, so it could put a link where
// attachments/ goes.
public struct JobAttachmentCopy: Sendable {
    // The plan's limit (D11): far above a document a job reads, and it bounds the job
    // folder and the time a copy holds the tool call.
    public static let maximumAttachmentByteCount = 25 * 1024 * 1024
    // Read and written in pieces of this size, so a large file never sits in memory whole.
    static let copyChunkByteCount = 1024 * 1024
    // "report 2.pdf" … "report 99.pdf": a job copying one name that often is looping.
    static let maximumCopyNameSuffix = 99
    // The copy in progress: dot-named so it never reads as an attachment, removed on failure.
    static let temporaryCopyNamePrefix = ".openclicky-copy-"

    let homeFolderURL: URL
    // OpenClicky's own folders, never copied from.
    let openClickyFolderURLs: [URL]
    // Folders macOS asks about before the first read, and which of them OpenClicky has
    // been allowed (and so reads without a prompt).
    let consentProtectedFolderURLs: [URL]
    let consentGrantedFolderURLs: [URL]

    public init(homeFolderURL: URL, openClickyFolderURLs: [URL], consentProtectedFolderURLs: [URL], consentGrantedFolderURLs: [URL]) {
        // Used as given: standardizing would turn /private/var/… into /var/…, a link, and
        // the source paths compared against it are real paths.
        self.homeFolderURL = homeFolderURL
        self.openClickyFolderURLs = openClickyFolderURLs
        self.consentProtectedFolderURLs = consentProtectedFolderURLs
        // Only a protected folder, or a folder inside one, can be granted: anything wider
        // (the home folder itself) would switch the consent rule off.
        self.consentGrantedFolderURLs = consentGrantedFolderURLs.filter { grantedFolderURL in
            consentProtectedFolderURLs.contains { JobStore.isItem(at: grantedFolderURL, insideFolder: $0) }
        }
    }

    // The copier for this user: OpenClicky's folders are the skills folders jobs must not
    // hold, the job records' store and the folder every job's folder is in (each job
    // reaches only its own); the consent-protected folders are the user's Desktop,
    // Documents and Downloads as the system names them. Which of those OpenClicky has been
    // allowed is the app's to say (`consentGrantedFolderURLs`), since no API reports it
    // without asking.
    public static func forCurrentUser(jobsStoreFolderURL: URL, jobsAgentFolderURL: URL, consentGrantedFolderURLs: [URL]) -> JobAttachmentCopy {
        let fileManager = FileManager.default
        let consentProtectedDirectories: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory, .downloadsDirectory]
        return JobAttachmentCopy(
            homeFolderURL: fileManager.homeDirectoryForCurrentUser,
            openClickyFolderURLs: SkillLibrary.foldersJobsMustNotHold + [jobsStoreFolderURL, jobsAgentFolderURL],
            consentProtectedFolderURLs: consentProtectedDirectories.flatMap { fileManager.urls(for: $0, in: .userDomainMask) },
            consentGrantedFolderURLs: consentGrantedFolderURLs)
    }

    // MARK: Checking

    // The rule every path the job is shown or may copy must pass: `MacToolbox` drops a
    // `spotlight_search` result that fails it (so a name or path from a folder the job
    // can't copy from never reaches it, and a content query can't confirm what such a
    // file holds), and the copy checks it again. It is `checkSource` itself, which opens
    // nothing: names, then metadata reads (`lstat`, `statfs`, and the link resolution
    // `JobStore.isItem` does), which never wait on a consent prompt (spike R4).
    public func isOfferable(path: String) -> Bool {
        (try? checkSource(atPath: path)) != nil
    }

    public func checkSource(atPath path: String) throws(JobAttachmentCopyError) -> CheckedAttachmentSource {
        let relativePathComponents = try relativePathComponentsPassingNameRules(path)
        let fileStatus = try lastItemStatus(walking: relativePathComponents)
        var fileSystemStatus = statfs()
        guard statfs(itemPath(of: relativePathComponents), &fileSystemStatus) == 0 else { throw Self.statError(errno) }
        guard fileSystemStatus.f_flags & UInt32(MNT_LOCAL) != 0 else { throw .notLocal }
        return CheckedAttachmentSource(relativePathComponents: relativePathComponents, identity: DocumentFileIdentity(fileStatus: fileStatus))
    }

    // The path below the home folder, if its names pass: a plain absolute path in the home
    // folder, no dot-named item, no package folder on the way, not in OpenClicky's folders,
    // not in a consent-protected folder OpenClicky hasn't been allowed.
    private func relativePathComponentsPassingNameRules(_ path: String) throws(JobAttachmentCopyError) -> [String] {
        guard path.hasPrefix("/") else { throw .notAPlainAbsolutePath }
        let pathComponents = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !pathComponents.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw .notAPlainAbsolutePath
        }
        let homePathComponents = Array(homeFolderURL.pathComponents.dropFirst())
        guard pathComponents.count > homePathComponents.count,
              zip(pathComponents, homePathComponents).allSatisfy({ Self.foldedForComparison($0) == Self.foldedForComparison($1) }) else {
            throw .outsideHomeFolder
        }
        let relativePathComponents = Array(pathComponents.dropFirst(homePathComponents.count))
        if let hiddenName = relativePathComponents.first(where: { $0.hasPrefix(".") }) {
            throw .hiddenPathComponent(name: hiddenName)
        }
        // The same package test `FocusedDocumentReference` uses: a folder whose extension
        // names a declared package type.
        for folderName in relativePathComponents.dropLast() {
            let folderExtension = (folderName as NSString).pathExtension
            if !folderExtension.isEmpty, let packageType = UTType(filenameExtension: folderExtension, conformingTo: .package), packageType.isDeclared {
                throw .insidePackage(name: folderName)
            }
        }
        let sourceURL = relativePathComponents.reduce(homeFolderURL) { partialURL, pathComponent in
            partialURL.appending(path: pathComponent, directoryHint: .notDirectory)
        }
        guard !openClickyFolderURLs.contains(where: { JobStore.isItem(at: sourceURL, insideFolder: $0) }) else {
            throw .openClickyFolder
        }
        if let consentProtectedFolderURL = consentProtectedFolderURLs.first(where: { JobStore.isItem(at: sourceURL, insideFolder: $0) }),
           !consentGrantedFolderURLs.contains(where: { JobStore.isItem(at: sourceURL, insideFolder: $0) }) {
            throw .folderAccessNotGranted(folderName: consentProtectedFolderURL.lastPathComponent)
        }
        return relativePathComponents
    }

    // `lstat` of each item below the home folder: no link and no hidden item anywhere, and
    // folders on the way and a copyable file at the end. Returns the file's status.
    private func lastItemStatus(walking relativePathComponents: [String]) throws(JobAttachmentCopyError) -> stat {
        var fileStatus = stat()
        for componentIndex in relativePathComponents.indices {
            let relativePath = relativePathComponents[...componentIndex].joined(separator: "/")
            guard lstat(itemPath(of: Array(relativePathComponents[...componentIndex])), &fileStatus) == 0 else {
                throw Self.statError(errno)
            }
            let isLastComponent = componentIndex == relativePathComponents.count - 1
            try Self.checkItem(named: relativePathComponents[componentIndex], relativePath: relativePath, fileStatus: fileStatus, isFile: isLastComponent)
        }
        return fileStatus
    }

    private func itemPath(of relativePathComponents: [String]) -> String {
        ([homeFolderURL.path.hasSuffix("/") ? String(homeFolderURL.path.dropLast()) : homeFolderURL.path] + relativePathComponents).joined(separator: "/")
    }

    // The checks made on each item on the way, from `lstat` while checking and from the
    // opened descriptor's `fstat` while copying.
    private static func checkItem(named itemName: String, relativePath: String, fileStatus: stat, isFile: Bool) throws(JobAttachmentCopyError) {
        let itemKind = fileStatus.st_mode & S_IFMT
        if itemKind == S_IFLNK { throw .link(relativePath: relativePath) }
        if fileStatus.st_flags & UInt32(UF_HIDDEN) != 0 { throw .hiddenPathComponent(name: itemName) }
        if !isFile {
            guard itemKind == S_IFDIR else { throw .missing }
        } else {
            guard itemKind == S_IFREG else { throw .notARegularFile }
            // A hard link is the same file under another name, possibly in a folder the
            // job may not copy from; nothing on disk says which name is the original.
            guard fileStatus.st_nlink <= 1 else { throw .hardLinked }
            guard fileStatus.st_flags & UInt32(SF_DATALESS) == 0 else { throw .notDownloaded }
            guard fileStatus.st_size <= maximumAttachmentByteCount else { throw .tooLarge(byteLimit: maximumAttachmentByteCount) }
        }
    }

    // MARK: Copying

    // Copies the checked file into `<jobFolderURL>/attachments/`, made if missing, under its
    // own name or, when that is taken, "name 2.ext" and so on. A failure part-way removes
    // the partial copy.
    //
    // The bytes go into a dot-named temporary file, renamed into place only once complete
    // and only if `copyAbandonment` wasn't abandoned (the tool call stopped waiting), so
    // the job never finds a half-written copy and a retry after a timeout never finds a
    // copy it wasn't told about.
    public func copy(_ source: CheckedAttachmentSource, intoJobFolder jobFolderURL: URL, unless copyAbandonment: JobAttachmentCopyAbandonment = JobAttachmentCopyAbandonment()) throws(JobAttachmentCopyError) -> CopiedJobAttachment {
        // A file evicted to iCloud since the check is refused rather than downloaded.
        try DatalessFileReads.withoutDownloading(failure: { JobAttachmentCopyError.unreadable(detail: String(cString: strerror($0))) }) { () throws(JobAttachmentCopyError) in
            try copyWithoutDownloading(source, intoJobFolder: jobFolderURL, unless: copyAbandonment)
        }
    }

    private func copyWithoutDownloading(_ source: CheckedAttachmentSource, intoJobFolder jobFolderURL: URL, unless copyAbandonment: JobAttachmentCopyAbandonment) throws(JobAttachmentCopyError) -> CopiedJobAttachment {
        let sourceDescriptor = try openCheckedSource(source)
        defer { close(sourceDescriptor) }
        let attachmentsFolderDescriptor = try openAttachmentsFolder(inJobFolder: jobFolderURL)
        defer { close(attachmentsFolderDescriptor) }
        let temporaryFileName = "\(Self.temporaryCopyNamePrefix)\(UUID().uuidString)"
        // `O_EXCL | O_NOFOLLOW`: never writes into an existing file or through a link.
        let temporaryDescriptor = openat(attachmentsFolderDescriptor, temporaryFileName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard temporaryDescriptor >= 0 else { throw .couldNotWrite(detail: String(cString: strerror(errno))) }
        do throws(JobAttachmentCopyError) {
            defer { close(temporaryDescriptor) }
            try copyBytes(from: sourceDescriptor, to: temporaryDescriptor, expectedByteCount: source.identity.byteCount, unless: copyAbandonment)
            let destinationFileName = try copyAbandonment.unlessAbandoned { () throws(JobAttachmentCopyError) in
                try moveIntoPlace(temporaryFileName, named: source.fileName, in: attachmentsFolderDescriptor)
            }
            return CopiedJobAttachment(fileName: destinationFileName, byteCount: source.identity.byteCount)
        } catch {
            unlinkat(attachmentsFolderDescriptor, temporaryFileName, 0)
            throw error
        }
    }

    // The home folder is opened by its path (the system's setting, used as it is), then
    // every item below it one at a time without following links, each checked again.
    private func openCheckedSource(_ source: CheckedAttachmentSource) throws(JobAttachmentCopyError) -> Int32 {
        let folderOpenFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folderDescriptor = open(homeFolderURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folderDescriptor >= 0 else { throw Self.statError(errno) }
        defer { close(folderDescriptor) }
        var itemStatus = stat()
        for (componentIndex, pathComponent) in source.relativePathComponents.enumerated() {
            let relativePath = source.relativePathComponents[...componentIndex].joined(separator: "/")
            let isFile = componentIndex == source.relativePathComponents.count - 1
            // O_NONBLOCK so a FIFO swapped in for the file can't hold the open; `fstat` then refuses it.
            let itemDescriptor = openat(folderDescriptor, pathComponent, isFile ? O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC : folderOpenFlags)
            guard itemDescriptor >= 0 else {
                throw Self.openError(errno, of: pathComponent, in: folderDescriptor, relativePath: relativePath)
            }
            guard fstat(itemDescriptor, &itemStatus) == 0 else {
                let fstatError = errno
                close(itemDescriptor)
                throw .unreadable(detail: String(cString: strerror(fstatError)))
            }
            do throws(JobAttachmentCopyError) {
                try Self.checkItem(named: pathComponent, relativePath: relativePath, fileStatus: itemStatus, isFile: isFile)
            } catch {
                close(itemDescriptor)
                throw error
            }
            if isFile {
                guard DocumentFileIdentity(fileStatus: itemStatus) == source.identity else {
                    close(itemDescriptor)
                    throw .changedWhileCopying
                }
                return itemDescriptor
            }
            close(folderDescriptor)
            folderDescriptor = itemDescriptor
        }
        // `checkSource` never makes a source with no components.
        throw .notAPlainAbsolutePath
    }

    // The job folder's own path comes from OpenClicky (the job's record), so only its last
    // item is opened without following a link; attachments/ inside it is the job's to
    // write, so it is made or opened without following one.
    private func openAttachmentsFolder(inJobFolder jobFolderURL: URL) throws(JobAttachmentCopyError) -> Int32 {
        let folderOpenFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let jobFolderDescriptor = open(jobFolderURL.path, folderOpenFlags)
        guard jobFolderDescriptor >= 0 else {
            throw .couldNotWrite(detail: "the job folder can't be opened: \(String(cString: strerror(errno)))")
        }
        defer { close(jobFolderDescriptor) }
        if mkdirat(jobFolderDescriptor, JobWorkspace.attachmentsFolderName, 0o755) != 0, errno != EEXIST {
            throw .couldNotWrite(detail: String(cString: strerror(errno)))
        }
        let attachmentsFolderDescriptor = openat(jobFolderDescriptor, JobWorkspace.attachmentsFolderName, folderOpenFlags)
        guard attachmentsFolderDescriptor >= 0 else {
            // ELOOP or ENOTDIR: something other than a folder took the name.
            throw .couldNotWrite(detail: "\(JobWorkspace.attachmentsFolderName) isn't a folder (\(String(cString: strerror(errno))))")
        }
        return attachmentsFolderDescriptor
    }

    // Renames the finished copy to the source's own name or, when that is taken, "name
    // 2.ext" and so on. `RENAME_EXCL` never replaces an existing item (or a link the job
    // put there); renaming within one folder moves no bytes.
    private func moveIntoPlace(_ temporaryFileName: String, named sourceFileName: String, in attachmentsFolderDescriptor: Int32) throws(JobAttachmentCopyError) -> String {
        let fileNameExtension = (sourceFileName as NSString).pathExtension
        let fileNameStem = (sourceFileName as NSString).deletingPathExtension
        for suffixNumber in 1...Self.maximumCopyNameSuffix {
            let candidateFileName: String
            if suffixNumber == 1 {
                candidateFileName = sourceFileName
            } else if fileNameExtension.isEmpty {
                candidateFileName = "\(fileNameStem) \(suffixNumber)"
            } else {
                candidateFileName = "\(fileNameStem) \(suffixNumber).\(fileNameExtension)"
            }
            if renameatx_np(attachmentsFolderDescriptor, temporaryFileName, attachmentsFolderDescriptor, candidateFileName, UInt32(RENAME_EXCL)) == 0 {
                return candidateFileName
            }
            guard errno == EEXIST else { throw .couldNotWrite(detail: String(cString: strerror(errno))) }
        }
        throw .couldNotWrite(detail: "\(JobWorkspace.attachmentsFolderName) already has \(Self.maximumCopyNameSuffix) copies named like \(sourceFileName)")
    }

    // Exactly the checked size: more or fewer bytes mean the file changed after `fstat`.
    private func copyBytes(from sourceDescriptor: Int32, to destinationDescriptor: Int32, expectedByteCount: Int64, unless copyAbandonment: JobAttachmentCopyAbandonment) throws(JobAttachmentCopyError) {
        var buffer = [UInt8](repeating: 0, count: Self.copyChunkByteCount)
        var copiedByteCount: Int64 = 0
        while true {
            guard !copyAbandonment.isAbandoned else { throw .abandoned }
            let bytesRead = buffer.withUnsafeMutableBytes { bufferPointer in
                read(sourceDescriptor, bufferPointer.baseAddress, bufferPointer.count)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw .unreadable(detail: String(cString: strerror(errno)))
            }
            if bytesRead == 0 { break }
            copiedByteCount += Int64(bytesRead)
            guard copiedByteCount <= expectedByteCount else { throw .changedWhileCopying }
            var writtenByteCount = 0
            while writtenByteCount < bytesRead {
                let bytesWritten = buffer.withUnsafeBytes { bufferPointer in
                    write(destinationDescriptor, bufferPointer.baseAddress! + writtenByteCount, bytesRead - writtenByteCount)
                }
                if bytesWritten < 0 {
                    if errno == EINTR { continue }
                    throw .couldNotWrite(detail: String(cString: strerror(errno)))
                }
                writtenByteCount += bytesWritten
            }
        }
        guard copiedByteCount == expectedByteCount else { throw .changedWhileCopying }
    }

    // MARK: Errors

    private static func statError(_ statErrorNumber: Int32) -> JobAttachmentCopyError {
        switch statErrorNumber {
        case ENOENT, ENOTDIR:
            return .missing
        default:
            return .unreadable(detail: String(cString: strerror(statErrorNumber)))
        }
    }

    // A link where a file was gives ELOOP (O_NOFOLLOW), but where a folder was, ENOTDIR
    // (O_DIRECTORY is checked first, measured for `SkillFolderContents`), as a file there
    // does; so the item is looked at, without following it.
    private static func openError(_ openErrorNumber: Int32, of itemName: String, in folderDescriptor: Int32, relativePath: String) -> JobAttachmentCopyError {
        var itemStatus = stat()
        if fstatat(folderDescriptor, itemName, &itemStatus, AT_SYMLINK_NOFOLLOW) == 0, itemStatus.st_mode & S_IFMT == S_IFLNK {
            return .link(relativePath: relativePath)
        }
        switch openErrorNumber {
        case ELOOP:
            return .link(relativePath: relativePath)
        case ENOENT, ENOTDIR:
            return .changedWhileCopying
        default:
            return .unreadable(detail: String(cString: strerror(openErrorNumber)))
        }
    }

    // APFS folders ignore case by default, as `JobStore.isItem` does.
    private static func foldedForComparison(_ pathComponent: String) -> String {
        pathComponent.folding(options: [.caseInsensitive], locale: nil)
    }
}

// Shared by a copy and the tool call waiting for it: once the call stops waiting it
// abandons the copy, which then stops after its current piece and never renames the
// result into place. The rename happens under the same lock, so abandoning either comes
// first and nothing lands, or comes after the copy is in place.
public final class JobAttachmentCopyAbandonment: Sendable {
    private let abandonedState = OSAllocatedUnfairLock(initialState: false)

    public init() {}

    public func abandon() {
        abandonedState.withLock { $0 = true }
    }

    var isAbandoned: Bool {
        abandonedState.withLock { $0 }
    }

    func unlessAbandoned<Value: Sendable>(_ body: @Sendable () throws(JobAttachmentCopyError) -> Value) throws(JobAttachmentCopyError) -> Value {
        let bodyResult = abandonedState.withLock { isAbandoned -> Result<Value, JobAttachmentCopyError> in
            guard !isAbandoned else { return .failure(.abandoned) }
            return Result { () throws(JobAttachmentCopyError) in try body() }
        }
        return try bodyResult.get()
    }
}
