import Foundation
import Testing
@testable import OpenClickyCore

struct JobWorkspaceLayoutTests {
    private let jobID = JobID(uuid: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!)

    private func makeTemporaryAgentFolderURL() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "openclicky-jobs-workspace-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test func createsTheFolderWithOutputTmpAndMemory() throws {
        let agentFolderURL = makeTemporaryAgentFolderURL()
        defer { try? FileManager.default.removeItem(at: agentFolderURL) }

        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Trip plan for Kyoto", inAgentFolder: agentFolderURL)
        #expect(workspace.folderURL.lastPathComponent == "Trip plan for Kyoto-\(jobID.shortID)")
        #expect(workspace.folderURL.deletingLastPathComponent().path == agentFolderURL.standardizedFileURL.path)
        #expect(workspace.isFolderPresent)
        #expect(JobWorkspace(folderURL: workspace.outputFolderURL).isFolderPresent)
        #expect(JobWorkspace(folderURL: workspace.temporaryFolderURL).isFolderPresent)
        #expect(try Data(contentsOf: workspace.memoryFileURL).isEmpty)

        // A second job never shares a folder.
        #expect(throws: JobWorkspaceError.self) {
            try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Trip plan for Kyoto", inAgentFolder: agentFolderURL)
        }
    }

    @Test func aMovedOrDeletedFolderIsDetected() throws {
        let agentFolderURL = makeTemporaryAgentFolderURL()
        defer { try? FileManager.default.removeItem(at: agentFolderURL) }
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Notes", inAgentFolder: agentFolderURL)

        try FileManager.default.moveItem(at: workspace.folderURL, to: agentFolderURL.appending(path: "moved", directoryHint: .isDirectory))
        #expect(!workspace.isFolderPresent)

        // A file at the old path is not the folder either.
        try Data().write(to: workspace.folderURL)
        #expect(!workspace.isFolderPresent)
    }

    @Test(arguments: [
        ("../../etc", "etc"),
        ("..", JobWorkspaceLayout.fallbackSlug),
        ("/", JobWorkspaceLayout.fallbackSlug),
        ("a/../../b", "a-.-.-b"),
        ("..hidden", "hidden"),
        ("--rf", "rf"),
        (".", JobWorkspaceLayout.fallbackSlug),
        ("~/Library", "~-Library"),
        ("dots at end...", "dots at end"),
    ])
    func titlesCannotEscapeTheAgentFolder(title: String, expectedSlug: String) throws {
        #expect(JobWorkspaceLayout.slug(fromTitle: title) == expectedSlug)

        let agentFolderURL = makeTemporaryAgentFolderURL()
        defer { try? FileManager.default.removeItem(at: agentFolderURL) }
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: title, inAgentFolder: agentFolderURL)
        #expect(workspace.folderURL.deletingLastPathComponent().path == agentFolderURL.standardizedFileURL.path)
    }

    @Test func controlAndInvisibleCharactersAreDroppedAndWhitespaceCollapsed() {
        #expect(JobWorkspaceLayout.slug(fromTitle: "a\u{0}b\u{7}c") == "abc")
        // A right-to-left override could make "exe.txt" display as "txt.exe".
        #expect(JobWorkspaceLayout.slug(fromTitle: "report\u{202E}txt.exe") == "reporttxt.exe")
        #expect(JobWorkspaceLayout.slug(fromTitle: "line one\nline\ttwo   three") == "line one line two three")
        #expect(JobWorkspaceLayout.slug(fromTitle: "  \n ") == JobWorkspaceLayout.fallbackSlug)
        #expect(JobWorkspaceLayout.slug(fromTitle: "time: 10:30") == "time- 10-30")
    }

    @Test func titlesAreNormalisedToComposedForm() {
        let decomposedTitle = "Cafe\u{301} notes"
        let slug = JobWorkspaceLayout.slug(fromTitle: decomposedTitle)
        #expect(slug.unicodeScalars.elementsEqual("Caf\u{E9} notes".unicodeScalars))
    }

    @Test func longTitlesAreBoundedOnACharacterBoundary() {
        let longASCIISlug = JobWorkspaceLayout.slug(fromTitle: String(repeating: "a", count: 500))
        #expect(longASCIISlug.utf8.count == JobWorkspaceLayout.maximumSlugUTF8ByteCount)

        // Each family emoji is one character of many bytes; none may be cut in half.
        let familyEmoji = "👨‍👩‍👧‍👦"
        let emojiSlug = JobWorkspaceLayout.slug(fromTitle: String(repeating: familyEmoji, count: 20))
        #expect(emojiSlug.utf8.count <= JobWorkspaceLayout.maximumSlugUTF8ByteCount)
        #expect(!emojiSlug.isEmpty)
        #expect(emojiSlug.allSatisfy { $0 == Character(familyEmoji) })
    }

    // Output paths are written by the model, so only ones inside the job folder are
    // revealed: relative or absolute, but never "..", another folder, or a link out.
    @Test func outputFilesAreOnlyResolvedInsideTheJobFolder() throws {
        let agentFolderURL = makeTemporaryAgentFolderURL()
        defer { try? FileManager.default.removeItem(at: agentFolderURL) }
        let workspace = try JobWorkspaceLayout.createWorkspace(forJobID: jobID, title: "Report", inAgentFolder: agentFolderURL)
        let reportURL = workspace.outputFolderURL.appending(path: "report.md")
        try Data("# Report".utf8).write(to: reportURL)
        let outsideFolderURL = agentFolderURL.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideFolderURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: workspace.outputFolderURL.appending(path: "escape"), withDestinationURL: outsideFolderURL)

        #expect(workspace.outputFileURL(forReportedPath: "output/report.md")?.lastPathComponent == "report.md")
        #expect(workspace.outputFileURL(forReportedPath: reportURL.path)?.lastPathComponent == "report.md")
        #expect(workspace.outputFileURL(forReportedPath: "../elsewhere") == nil)
        #expect(workspace.outputFileURL(forReportedPath: "output/../../elsewhere") == nil)
        #expect(workspace.outputFileURL(forReportedPath: "/Applications/Calculator.app") == nil)
        #expect(workspace.outputFileURL(forReportedPath: "output/escape") == nil)
        #expect(workspace.outputFileURL(forReportedPath: ".") == nil)
        #expect(workspace.outputFileURL(forReportedPath: "  ") == nil)
    }
}
