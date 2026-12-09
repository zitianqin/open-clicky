import Foundation
import Testing
@testable import OpenClickyCore

// Resolves paths without touching the disk: every path leads to itself unless listed,
// as if the listed ones went through a symbolic link.
struct FakeJobFileSystemPathResolver: JobFileSystemPathResolving {
    var resolvedPathsByPath: [String: String] = [:]

    func resolvingSymbolicLinks(inAbsolutePath absolutePath: String) -> String? {
        resolvedPathsByPath[absolutePath] ?? absolutePath
    }
}

extension JobJSONValue {
    subscript(key: String) -> JobJSONValue? {
        guard case .object(let objectValue) = self else { return nil }
        return objectValue[key]
    }

    var stringValue: String? {
        guard case .string(let stringValue) = self else { return nil }
        return stringValue
    }
}

// The approval model is checked against the real request shapes recorded in stage 0.
// The mapping below is a minimal stand-in for the session code of later stages.
struct JobApprovalTests {
    private let noLinksPathResolver = FakeJobFileSystemPathResolver()
    // The folder the stage-0 fixtures ran in.
    private let fixtureWorkspace = JobWorkspace(folderURL: URL(filePath: "/private/tmp/openclicky-fixture/job", directoryHint: .isDirectory))
    private let otherWorkspace = JobWorkspace(folderURL: URL(filePath: "/Users/someone/OpenClicky Jobs/other-abcdefgh", directoryHint: .isDirectory))

    private func receivedJSONValues(in fixtureFileName: String, where isWanted: (JobJSONValue) -> Bool) throws -> [JobJSONValue] {
        try FixtureTranscript.load("Jobs/\(fixtureFileName)").compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            let jsonValue = try JSONDecoder().decode(JobJSONValue.self, from: Data(line.utf8))
            return isWanted(jsonValue) ? jsonValue : nil
        }
    }

    private func claudeApprovalRequests(in fixtureFileName: String) throws -> [JobApprovalRequest] {
        try receivedJSONValues(in: fixtureFileName) { jsonValue in
            jsonValue["request"]?["subtype"]?.stringValue == "can_use_tool"
        }.map { controlRequest in
            let request = try #require(controlRequest["request"])
            let toolInput = try #require(request["input"])
            return JobApprovalRequest(
                requestID: try #require(controlRequest["request_id"]?.stringValue),
                toolName: try #require(request["tool_name"]?.stringValue),
                displayName: try #require(request["display_name"]?.stringValue),
                inputSummary: try #require(request["description"]?.stringValue),
                toolInput: toolInput,
                target: .files(paths: [try #require(toolInput["file_path"]?.stringValue)])
            )
        }
    }

    private func codexCommandApprovalRequest() throws -> JobApprovalRequest {
        let serverRequest = try #require(try receivedJSONValues(in: "codex-jobs-approvals-accept-for-session.transcript") { jsonValue in
            jsonValue["method"]?.stringValue == "item/commandExecution/requestApproval"
        }.first)
        let requestParameters = try #require(serverRequest["params"])
        guard case .integer(let jsonRPCID) = try #require(serverRequest["id"]) else {
            throw FixtureShapeError()
        }
        return JobApprovalRequest(
            requestID: String(jsonRPCID),
            toolName: "commandExecution",
            displayName: "Run command",
            inputSummary: try #require(requestParameters["reason"]?.stringValue),
            toolInput: requestParameters,
            target: .command(
                commandLine: try #require(requestParameters["command"]?.stringValue),
                workingDirectoryPath: requestParameters["cwd"]?.stringValue
            )
        )
    }

    private struct FixtureShapeError: Error {}

    private func request(toolName: String, toolInput: JobJSONValue = .object([:]), target: JobApprovalTarget) -> JobApprovalRequest {
        JobApprovalRequest(requestID: "r", toolName: toolName, displayName: toolName, inputSummary: "", toolInput: toolInput, target: target)
    }

    @Test func allowingAClaudeWriteForThisJobCoversThatFileOnly() throws {
        let writeRequests = try claudeApprovalRequests(in: "claude-can-use-tool-allow-and-deny.transcript")
        // Three writes to three different files (a.txt, b.txt, c.txt).
        #expect(writeRequests.count == 3)
        let firstWriteRequest = writeRequests[0]
        let secondWriteRequest = writeRequests[1]
        #expect(Set(writeRequests.map(\.target)).count == writeRequests.count)

        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Write", brief: "b", agentKind: .claudeCode, modelIdentifier: "sonnet", createdAt: Date())
        try jobRecord.addApprovalGrant(coveringExactly: firstWriteRequest, in: fixtureWorkspace, pathResolver: noLinksPathResolver)
        let repeatedFirstWriteRequest = JobApprovalRequest(
            requestID: "a-later-request",
            toolName: firstWriteRequest.toolName,
            displayName: firstWriteRequest.displayName,
            inputSummary: firstWriteRequest.inputSummary,
            toolInput: .object(["file_path": .string("/private/tmp/openclicky-fixture/job/output/a.txt"), "content": .string("different")]),
            target: firstWriteRequest.target
        )
        #expect(jobRecord.approvalGrant(covering: repeatedFirstWriteRequest, in: fixtureWorkspace, pathResolver: noLinksPathResolver) != nil)
        // Unlike Claude's own "allow for session" (setMode acceptEdits), another file asks again.
        #expect(jobRecord.approvalGrant(covering: secondWriteRequest, in: fixtureWorkspace, pathResolver: noLinksPathResolver) == nil)
    }

    // The stage-0 request runs `sh escape.sh` in the job folder: a grant would let the
    // agent rewrite escape.sh and run anything outside the sandbox.
    @Test func aCodexCommandRunInTheJobFolderIsNeverGrantedForTheJob() throws {
        let commandApprovalRequest = try codexCommandApprovalRequest()
        #expect(!commandApprovalRequest.isEligibleForJobWideGrant(in: fixtureWorkspace, pathResolver: noLinksPathResolver))
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Escape", brief: "b", agentKind: .codex, modelIdentifier: "gpt", createdAt: Date())
        #expect(throws: JobApprovalGrantError.notEligibleForJobWideGrant(requestID: commandApprovalRequest.requestID)) {
            try jobRecord.addApprovalGrant(coveringExactly: commandApprovalRequest, in: fixtureWorkspace, pathResolver: noLinksPathResolver)
        }
    }

    // The same request, as if another job's folder were its workspace: then the command
    // doesn't depend on anything the agent can write, and the grant covers it in the
    // same folder only.
    @Test func aCommandGrantCoversTheSameCommandInTheSameFolderOnly() throws {
        let commandApprovalRequest = try codexCommandApprovalRequest()
        let commandGrant = try #require(JobApprovalGrant(coveringExactly: commandApprovalRequest, in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(commandGrant.covers(commandApprovalRequest, in: otherWorkspace, pathResolver: noLinksPathResolver))

        guard case .command(let commandLine, _) = commandApprovalRequest.target else {
            Issue.record("Expected a command target")
            return
        }
        let sameCommandElsewhere = request(toolName: commandApprovalRequest.toolName, target: .command(commandLine: commandLine, workingDirectoryPath: "/"))
        #expect(!commandGrant.covers(sameCommandElsewhere, in: otherWorkspace, pathResolver: noLinksPathResolver))
    }

    @Test func commandsWhoseProgramLivesInTheJobFolderAreNotEligible() {
        let workspace = JobWorkspace(folderURL: URL(filePath: "/jobs/notes-abcdefgh", directoryHint: .isDirectory))
        let pathResolver = FakeJobFileSystemPathResolver(resolvedPathsByPath: ["/opt/link/tool": "/jobs/notes-abcdefgh/tool"])
        func isEligible(_ commandLine: String, workingDirectoryPath: String?) -> Bool {
            request(toolName: "Bash", target: .command(commandLine: commandLine, workingDirectoryPath: workingDirectoryPath))
                .isEligibleForJobWideGrant(in: workspace, pathResolver: pathResolver)
        }
        // Outside the folder, with a program on PATH or at a fixed outside path: eligible.
        #expect(isEligible("make build", workingDirectoryPath: "/srv/project"))
        #expect(isEligible("/usr/bin/make build", workingDirectoryPath: "/srv/project"))
        // A CLI that reports no folder runs commands in the job folder.
        #expect(!isEligible("make build", workingDirectoryPath: nil))
        #expect(!isEligible("ls", workingDirectoryPath: "/jobs/notes-abcdefgh/output"))
        // The program itself is in the job folder, directly, through "..", or through a link.
        #expect(!isEligible("/jobs/notes-abcdefgh/tool --flag", workingDirectoryPath: "/srv/project"))
        #expect(!isEligible("../../jobs/notes-abcdefgh/tool", workingDirectoryPath: "/srv/project"))
        #expect(!isEligible("/opt/link/tool", workingDirectoryPath: "/srv/project"))
        // A program word the shell would expand or unquote can't be judged.
        #expect(!isEligible("'/usr/bin/make' build", workingDirectoryPath: "/srv/project"))
        #expect(!isEligible("$HOME/tool", workingDirectoryPath: "/srv/project"))
        #expect(!isEligible("", workingDirectoryPath: "/srv/project"))
    }

    // A tool with no command or path (WebFetch, MCP tools) is never granted, so one URL
    // can't cover another, even through a grant edited into the record.
    @Test func toolsWithoutATargetAreNeverGrantedForTheJob() throws {
        let fetchFirstPage = request(toolName: "WebFetch", toolInput: .object(["url": .string("https://example.com/a")]), target: .unspecified)
        let fetchOtherPage = request(toolName: "WebFetch", toolInput: .object(["url": .string("https://attacker.example/b")]), target: .unspecified)
        #expect(!fetchFirstPage.isEligibleForJobWideGrant(in: otherWorkspace, pathResolver: noLinksPathResolver))
        var jobRecord = JobRecord(id: JobID(uuid: UUID()), title: "Fetch", brief: "b", agentKind: .claudeCode, modelIdentifier: "sonnet", createdAt: Date())
        #expect(throws: JobApprovalGrantError.self) {
            try jobRecord.addApprovalGrant(coveringExactly: fetchFirstPage, in: otherWorkspace, pathResolver: noLinksPathResolver)
        }

        let editedInGrant = try JSONDecoder().decode(JobApprovalGrant.self, from: Data(#"{"toolName":"WebFetch","target":{"unspecified":{}}}"#.utf8))
        #expect(!editedInGrant.covers(fetchOtherPage, in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(!editedInGrant.covers(fetchFirstPage, in: otherWorkspace, pathResolver: noLinksPathResolver))
    }

    // A Codex file change can touch several files; a grant covers a later change only
    // when every file in it was already approved. Paths are compared as written.
    @Test func fileGrantsCoverSubsetsOfApprovedFilesAndNeverPathTricks() throws {
        func fileChangeRequest(_ paths: [String]) -> JobApprovalRequest {
            request(toolName: "fileChange", target: .files(paths: paths))
        }
        let fileGrant = try #require(JobApprovalGrant(coveringExactly: fileChangeRequest(["/job/a.txt", "/job/b.txt"]), in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(fileGrant.covers(fileChangeRequest(["/job/b.txt"]), in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(!fileGrant.covers(fileChangeRequest(["/job/b.txt", "/job/c.txt"]), in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(!fileGrant.covers(fileChangeRequest(["/job/x/../a.txt"]), in: otherWorkspace, pathResolver: noLinksPathResolver))
        #expect(!fileGrant.covers(fileChangeRequest([]), in: otherWorkspace, pathResolver: noLinksPathResolver))
        let otherToolRequest = request(toolName: "Write", target: .files(paths: ["/job/a.txt"]))
        #expect(!fileGrant.covers(otherToolRequest, in: otherWorkspace, pathResolver: noLinksPathResolver))
        // Relative paths depend on a working folder, so they never get a grant.
        #expect(JobApprovalGrant(coveringExactly: fileChangeRequest(["output/a.txt"]), in: otherWorkspace, pathResolver: noLinksPathResolver) == nil)

        // A link appears in a granted path afterwards: the grant no longer covers it.
        let linkedPathResolver = FakeJobFileSystemPathResolver(resolvedPathsByPath: ["/job/a.txt": "/Users/someone/.zshrc"])
        #expect(!fileGrant.covers(fileChangeRequest(["/job/a.txt"]), in: otherWorkspace, pathResolver: linkedPathResolver))
    }

    // The real resolver, on a real folder: a grant never follows a link the agent made.
    @Test func fileGrantsNeverFollowARealSymbolicLink() throws {
        let fileManager = FileManager.default
        let temporaryFolderPath = try #require(SystemJobFileSystemPathResolver().resolvingSymbolicLinks(
            inAbsolutePath: fileManager.temporaryDirectory.appending(path: "openclicky-job-links-\(UUID().uuidString)").path
        ))
        let temporaryFolderURL = URL(filePath: temporaryFolderPath, directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: temporaryFolderURL) }
        let workspaceFolderURL = temporaryFolderURL.appending(path: "job", directoryHint: .isDirectory)
        let outsideFolderURL = temporaryFolderURL.appending(path: "outside", directoryHint: .isDirectory)
        let outputFolderURL = workspaceFolderURL.appending(path: "output", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: outputFolderURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: outsideFolderURL, withIntermediateDirectories: true)
        let workspace = JobWorkspace(folderURL: workspaceFolderURL)
        let pathResolver = SystemJobFileSystemPathResolver()
        func writeRequest(_ fileURL: URL) -> JobApprovalRequest {
            request(toolName: "Write", target: .files(paths: [fileURL.path]))
        }

        // A file not written yet, in a real folder, can be granted.
        let grantedFileURL = outputFolderURL.appending(path: "report.md")
        let fileGrant = try #require(JobApprovalGrant(coveringExactly: writeRequest(grantedFileURL), in: workspace, pathResolver: pathResolver))
        #expect(fileGrant.covers(writeRequest(grantedFileURL), in: workspace, pathResolver: pathResolver))

        // A link to a folder outside makes the path ineligible.
        let linkFolderURL = workspaceFolderURL.appending(path: "link", directoryHint: .isDirectory)
        try fileManager.createSymbolicLink(at: linkFolderURL, withDestinationURL: outsideFolderURL)
        #expect(!writeRequest(linkFolderURL.appending(path: "x.txt")).isEligibleForJobWideGrant(in: workspace, pathResolver: pathResolver))

        // A dangling link as the file itself (writing it would create the target).
        let danglingLinkURL = outputFolderURL.appending(path: "dangling.txt")
        try fileManager.createSymbolicLink(at: danglingLinkURL, withDestinationURL: outsideFolderURL.appending(path: "created.txt"))
        #expect(!writeRequest(danglingLinkURL).isEligibleForJobWideGrant(in: workspace, pathResolver: pathResolver))

        // The granted file's folder is swapped for a link: the grant stops covering it.
        try fileManager.removeItem(at: outputFolderURL)
        try fileManager.createSymbolicLink(at: outputFolderURL, withDestinationURL: outsideFolderURL)
        #expect(!fileGrant.covers(writeRequest(grantedFileURL), in: workspace, pathResolver: pathResolver))
    }

    @Test func decisionsAndToolInputRoundTripThroughJSON() throws {
        let decisions: [JobApprovalDecision] = [.allowOnce, .allowForThisJob, .deny(message: "Not outside the job folder"), .cancel]
        let decodedDecisions = try JSONDecoder().decode([JobApprovalDecision].self, from: JSONEncoder().encode(decisions))
        #expect(decodedDecisions == decisions)

        // Integers stay integers, so Claude's `updatedInput` echo is the input it sent.
        let toolInputJSON = #"{"file_path":"/job/a.txt","limit":100,"ratio":0.5,"flag":true,"none":null,"list":["a",2]}"#
        let toolInput = try JSONDecoder().decode(JobJSONValue.self, from: Data(toolInputJSON.utf8))
        #expect(toolInput == .object([
            "file_path": .string("/job/a.txt"), "limit": .integer(100), "ratio": .floatingPoint(0.5),
            "flag": .bool(true), "none": .null, "list": .array([.string("a"), .integer(2)]),
        ]))
        let reencodingEncoder = JSONEncoder()
        reencodingEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(decoding: try reencodingEncoder.encode(toolInput), as: UTF8.self)
            == #"{"file_path":"/job/a.txt","flag":true,"limit":100,"list":["a",2],"none":null,"ratio":0.5}"#)
    }
}
