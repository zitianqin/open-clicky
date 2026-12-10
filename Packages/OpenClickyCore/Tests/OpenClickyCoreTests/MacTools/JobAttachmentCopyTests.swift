import Darwin
import Foundation
import Testing
@testable import OpenClickyCore

// The one copier into a job's attachments/: what it refuses, and that a swap between the
// check and the copy is refused rather than followed. Every file is made in a scratch
// folder standing in for the home folder.
struct JobAttachmentCopyTests {
    private let scratchHome: ScratchHomeFolder
    private let jobFolderURL: URL

    init() throws {
        scratchHome = try ScratchHomeFolder()
        jobFolderURL = try scratchHome.makeFolder("OpenClicky Jobs/report-abcd1234")
    }

    private func copier(grantedFolders: [String] = []) -> JobAttachmentCopy {
        JobAttachmentCopy(
            homeFolderURL: scratchHome.homeFolderURL,
            openClickyFolderURLs: [scratchHome.url("Library/Application Support/OpenClicky"), scratchHome.url("OpenClicky Jobs")],
            consentProtectedFolderURLs: [scratchHome.url("Documents"), scratchHome.url("Desktop"), scratchHome.url("Downloads")],
            consentGrantedFolderURLs: grantedFolders.map(scratchHome.url))
    }

    private func copyRefusal(_ path: String, copier: JobAttachmentCopy? = nil) -> JobAttachmentCopyError? {
        do {
            let attachmentCopy = copier ?? self.copier()
            _ = try attachmentCopy.copy(try attachmentCopy.checkSource(atPath: path), intoJobFolder: jobFolderURL)
            return nil
        } catch {
            return error
        }
    }

    private func attachmentData(_ fileName: String) throws -> Data {
        try Data(contentsOf: jobFolderURL.appending(path: "attachments/\(fileName)"))
    }

    @Test func copiesARegularFileAndNumbersARepeat() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/lease.pdf", contents: "lease text")
        let attachmentCopy = copier()
        let firstCopy = try attachmentCopy.copy(try attachmentCopy.checkSource(atPath: sourceURL.path), intoJobFolder: jobFolderURL)
        #expect(firstCopy == CopiedJobAttachment(fileName: "lease.pdf", byteCount: 10))
        #expect(firstCopy.relativePath == "attachments/lease.pdf")
        let secondCopy = try attachmentCopy.copy(try attachmentCopy.checkSource(atPath: sourceURL.path), intoJobFolder: jobFolderURL)
        #expect(secondCopy.fileName == "lease 2.pdf")
        #expect(try attachmentData("lease 2.pdf") == Data("lease text".utf8))
    }

    @Test func refusesPathsThatArentPlainAbsolutePathsInTheHomeFolder() throws {
        defer { scratchHome.remove() }
        try scratchHome.writeFile("Projects/a.txt")
        let homePath = scratchHome.homeFolderURL.path
        #expect(copyRefusal("Projects/a.txt") == .notAPlainAbsolutePath)
        #expect(copyRefusal("\(homePath)/Projects/../Projects/a.txt") == .notAPlainAbsolutePath)
        #expect(copyRefusal("\(homePath)//Projects/a.txt") == .notAPlainAbsolutePath)
        #expect(copyRefusal("\(homePath)/./Projects/a.txt") == .notAPlainAbsolutePath)
        #expect(copyRefusal("/etc/hosts") == .outsideHomeFolder)
        #expect(copyRefusal(homePath) == .outsideHomeFolder)
        #expect(copyRefusal("\(homePath)/Projects/missing.txt") == .missing)
    }

    @Test func refusesLinksAtAnyComponent() throws {
        defer { scratchHome.remove() }
        let realFileURL = try scratchHome.writeFile("Real/a.txt")
        try FileManager.default.createSymbolicLink(at: scratchHome.url("Projects-link"), withDestinationURL: scratchHome.url("Real"))
        try FileManager.default.createSymbolicLink(at: scratchHome.url("Real/file-link.txt"), withDestinationURL: realFileURL)
        let homePath = scratchHome.homeFolderURL.path
        #expect(copyRefusal("\(homePath)/Projects-link/a.txt") == .link(relativePath: "Projects-link"))
        #expect(copyRefusal("\(homePath)/Real/file-link.txt") == .link(relativePath: "Real/file-link.txt"))
    }

    @Test func refusesHiddenItemsAndPackages() throws {
        defer { scratchHome.remove() }
        try scratchHome.writeFile(".secrets/a.txt")
        try scratchHome.writeFile("Library/Mail/a.txt")
        // ~/Library is hidden by its flag, not its name.
        #expect(chflags(scratchHome.url("Library").path, UInt32(UF_HIDDEN)) == 0)
        try scratchHome.writeFile("Tools/Thing.app/Contents/a.txt")
        let homePath = scratchHome.homeFolderURL.path
        #expect(copyRefusal("\(homePath)/.secrets/a.txt") == .hiddenPathComponent(name: ".secrets"))
        #expect(copyRefusal("\(homePath)/Library/Mail/a.txt") == .hiddenPathComponent(name: "Library"))
        #expect(copyRefusal("\(homePath)/Tools/Thing.app/Contents/a.txt") == .insidePackage(name: "Thing.app"))
    }

    @Test func refusesOpenClickysFoldersWhateverTheCase() throws {
        defer { scratchHome.remove() }
        try scratchHome.writeFile("OpenClicky Jobs/other-job/output/a.txt")
        try scratchHome.writeFile("Library/Application Support/OpenClicky/Jobs/job.json")
        let homePath = scratchHome.homeFolderURL.path
        #expect(copyRefusal("\(homePath)/OpenClicky Jobs/other-job/output/a.txt") == .openClickyFolder)
        #expect(copyRefusal("\(homePath)/openclicky jobs/other-job/output/a.txt") == .openClickyFolder)
        // Refused by name before the hidden Library is even looked at.
        #expect(copyRefusal("\(homePath)/Library/Application Support/OpenClicky/Jobs/job.json") == .openClickyFolder)
    }

    // A folder macOS would ask about is read only once OpenClicky has been allowed it.
    @Test func readsConsentProtectedFoldersOnlyWhenGranted() throws {
        defer { scratchHome.remove() }
        let documentURL = try scratchHome.writeFile("Documents/notes.txt")
        #expect(copyRefusal(documentURL.path) == .folderAccessNotGranted(folderName: "Documents"))
        #expect(copyRefusal(documentURL.path, copier: copier(grantedFolders: ["Downloads"])) == .folderAccessNotGranted(folderName: "Documents"))
        #expect(copyRefusal(documentURL.path, copier: copier(grantedFolders: ["Documents"])) == nil)
    }

    @Test func refusesSpecialAndOversizedFiles() throws {
        defer { scratchHome.remove() }
        _ = try scratchHome.makeFolder("Projects")
        #expect(mkfifo(scratchHome.url("Projects/pipe").path, 0o600) == 0)
        // Sparse, so it costs no disk.
        let oversizedURL = try scratchHome.writeFile("Projects/big.bin", contents: "")
        #expect(truncate(oversizedURL.path, off_t(JobAttachmentCopy.maximumAttachmentByteCount + 1)) == 0)
        let homePath = scratchHome.homeFolderURL.path
        #expect(copyRefusal("\(homePath)/Projects/pipe") == .notARegularFile)
        #expect(copyRefusal("\(homePath)/Projects") == .notARegularFile)
        #expect(copyRefusal(oversizedURL.path) == .tooLarge(byteLimit: JobAttachmentCopy.maximumAttachmentByteCount))
    }

    // The job can write in its folder, so it could plant a link where attachments/ goes.
    @Test func refusesALinkInPlaceOfTheAttachmentsFolder() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/a.txt")
        let elsewhereURL = try scratchHome.makeFolder("Elsewhere")
        try FileManager.default.createSymbolicLink(at: jobFolderURL.appending(path: "attachments"), withDestinationURL: elsewhereURL)
        guard case .couldNotWrite = copyRefusal(sourceURL.path) else {
            Issue.record("a linked attachments folder was written through")
            return
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhereURL.path).isEmpty)
    }

    // MARK: Swaps between the check and the copy

    @Test func refusesAFolderSwappedForALinkAfterTheCheck() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/a.txt", contents: "same")
        try scratchHome.writeFile("Elsewhere/a.txt", contents: "same")
        let attachmentCopy = copier()
        let checkedSource = try attachmentCopy.checkSource(atPath: sourceURL.path)
        try FileManager.default.removeItem(at: scratchHome.url("Projects"))
        try FileManager.default.createSymbolicLink(at: scratchHome.url("Projects"), withDestinationURL: scratchHome.url("Elsewhere"))
        #expect(throws: JobAttachmentCopyError.link(relativePath: "Projects")) {
            try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL)
        }
        #expect(!FileManager.default.fileExists(atPath: jobFolderURL.appending(path: "attachments/a.txt").path))
    }

    @Test func refusesAFileSwappedForALinkAfterTheCheck() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/a.txt")
        let otherURL = try scratchHome.writeFile("Elsewhere/b.txt")
        let attachmentCopy = copier()
        let checkedSource = try attachmentCopy.checkSource(atPath: sourceURL.path)
        try FileManager.default.removeItem(at: sourceURL)
        try FileManager.default.createSymbolicLink(at: sourceURL, withDestinationURL: otherURL)
        #expect(throws: JobAttachmentCopyError.link(relativePath: "Projects/a.txt")) {
            try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL)
        }
    }

    // Another file of the same name and size is still another file.
    @Test func refusesAFileReplacedAfterTheCheck() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/a.txt", contents: "first")
        let attachmentCopy = copier()
        let checkedSource = try attachmentCopy.checkSource(atPath: sourceURL.path)
        try FileManager.default.removeItem(at: sourceURL)
        try scratchHome.writeFile("Projects/a.txt", contents: "other")
        #expect(throws: JobAttachmentCopyError.changedWhileCopying) {
            try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL)
        }
        #expect(!FileManager.default.fileExists(atPath: jobFolderURL.appending(path: "attachments/a.txt").path))
    }

    @Test func refusesAHardLinkedFile() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/a.txt")
        #expect(link(sourceURL.path, scratchHome.url("Projects/b.txt").path) == 0)
        #expect(copyRefusal(sourceURL.path) == .hardLinked)
        #expect(!copier().isOfferable(path: sourceURL.path))
    }

    // Granting the home folder (or anything not a protected folder) can't switch the
    // consent rule off.
    @Test func ignoresAGrantWiderThanAProtectedFolder() throws {
        defer { scratchHome.remove() }
        let documentURL = try scratchHome.writeFile("Documents/notes.txt")
        let homeGrantedCopier = JobAttachmentCopy(
            homeFolderURL: scratchHome.homeFolderURL,
            openClickyFolderURLs: [],
            consentProtectedFolderURLs: [scratchHome.url("Documents")],
            consentGrantedFolderURLs: [scratchHome.homeFolderURL])
        #expect(copyRefusal(documentURL.path, copier: homeGrantedCopier) == .folderAccessNotGranted(folderName: "Documents"))
        let subfolderGrantedCopier = JobAttachmentCopy(
            homeFolderURL: scratchHome.homeFolderURL,
            openClickyFolderURLs: [],
            consentProtectedFolderURLs: [scratchHome.url("Documents")],
            consentGrantedFolderURLs: [scratchHome.url("Documents")])
        #expect(copyRefusal(documentURL.path, copier: subfolderGrantedCopier) == nil)
        #expect(subfolderGrantedCopier.isOfferable(path: documentURL.path))
        #expect(!homeGrantedCopier.isOfferable(path: documentURL.path))
    }

    // A copy whose tool call stopped waiting leaves nothing in attachments/: no copy and
    // no temporary file, so a retry starts clean.
    @Test func anAbandonedCopyLeavesNothingBehind() throws {
        defer { scratchHome.remove() }
        let sourceURL = try scratchHome.writeFile("Projects/large.bin", contents: String(repeating: "x", count: 3 * JobAttachmentCopy.copyChunkByteCount))
        let attachmentCopy = copier()
        let checkedSource = try attachmentCopy.checkSource(atPath: sourceURL.path)
        let copyAbandonment = JobAttachmentCopyAbandonment()
        copyAbandonment.abandon()
        #expect(throws: JobAttachmentCopyError.abandoned) {
            try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL, unless: copyAbandonment)
        }
        let attachmentsFolderPath = jobFolderURL.appending(path: JobWorkspace.attachmentsFolderName).path
        #expect(try FileManager.default.contentsOfDirectory(atPath: attachmentsFolderPath).isEmpty)
        // Not abandoned: the copy lands under its own name and the temporary file is gone.
        let copiedAttachment = try attachmentCopy.copy(checkedSource, intoJobFolder: jobFolderURL)
        #expect(try FileManager.default.contentsOfDirectory(atPath: attachmentsFolderPath) == [copiedAttachment.fileName])
    }
}
