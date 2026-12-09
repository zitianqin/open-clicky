import Foundation
import Testing
@testable import OpenClickyCore

// The approval model is checked against the real request shapes recorded in stage 0.
// The mapping below is a minimal stand-in for the session code of later stages.
struct JobApprovalTests {
    private func receivedJSONObjects(in fixtureFileName: String, where isWanted: ([String: Any]) -> Bool) throws -> [[String: Any]] {
        try FixtureTranscript.load("Jobs/\(fixtureFileName)").compactMap { entry in
            guard case .received(let line) = entry,
                  let jsonObject = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  isWanted(jsonObject) else {
                return nil
            }
            return jsonObject
        }
    }

    private func claudeApprovalRequests(in fixtureFileName: String) throws -> [JobApprovalRequest] {
        try receivedJSONObjects(in: fixtureFileName) { jsonObject in
            (jsonObject["request"] as? [String: Any])?["subtype"] as? String == "can_use_tool"
        }.map { controlRequest in
            let request = try #require(controlRequest["request"] as? [String: Any])
            let toolInput = try #require(request["input"] as? [String: Any])
            return JobApprovalRequest(
                requestID: try #require(controlRequest["request_id"] as? String),
                toolName: try #require(request["tool_name"] as? String),
                displayName: try #require(request["display_name"] as? String),
                inputSummary: try #require(request["description"] as? String),
                target: .files(paths: [try #require(toolInput["file_path"] as? String)])
            )
        }
    }

    @Test func allowingAClaudeWriteForThisJobCoversThatFileOnly() throws {
        let writeRequests = try claudeApprovalRequests(in: "claude-can-use-tool-allow-and-deny.transcript")
        // Three writes to three different files (a.txt, b.txt, c.txt).
        #expect(writeRequests.count == 3)
        let firstWriteRequest = writeRequests[0]
        let secondWriteRequest = writeRequests[1]
        #expect(Set(writeRequests.map(\.target)).count == writeRequests.count)

        let writeGrant = JobApprovalGrant(coveringExactly: firstWriteRequest)
        let repeatedFirstWriteRequest = JobApprovalRequest(
            requestID: "a-later-request",
            toolName: firstWriteRequest.toolName,
            displayName: firstWriteRequest.displayName,
            inputSummary: firstWriteRequest.inputSummary,
            target: firstWriteRequest.target
        )
        #expect(writeGrant.covers(repeatedFirstWriteRequest))
        // Unlike Claude's own "allow for session" (setMode acceptEdits), another file asks again.
        #expect(!writeGrant.covers(secondWriteRequest))
    }

    @Test func allowingACodexCommandForThisJobCoversTheSameCommandInTheSameFolderOnly() throws {
        let commandApprovalRequests = try receivedJSONObjects(in: "codex-jobs-approvals-accept-for-session.transcript") { jsonObject in
            jsonObject["method"] as? String == "item/commandExecution/requestApproval"
        }.map { serverRequest in
            let requestParameters = try #require(serverRequest["params"] as? [String: Any])
            return JobApprovalRequest(
                requestID: String(describing: try #require(serverRequest["id"])),
                toolName: "commandExecution",
                displayName: "Run command",
                inputSummary: try #require(requestParameters["reason"] as? String),
                target: .command(
                    commandLine: try #require(requestParameters["command"] as? String),
                    workingDirectoryPath: requestParameters["cwd"] as? String
                )
            )
        }
        let commandApprovalRequest = try #require(commandApprovalRequests.first)
        let commandGrant = JobApprovalGrant(coveringExactly: commandApprovalRequest)
        #expect(commandGrant.covers(commandApprovalRequest))

        guard case .command(let commandLine, _) = commandApprovalRequest.target else {
            Issue.record("Expected a command target")
            return
        }
        let sameCommandElsewhere = JobApprovalRequest(
            requestID: "elsewhere",
            toolName: commandApprovalRequest.toolName,
            displayName: commandApprovalRequest.displayName,
            inputSummary: commandApprovalRequest.inputSummary,
            target: .command(commandLine: commandLine, workingDirectoryPath: "/")
        )
        #expect(!commandGrant.covers(sameCommandElsewhere))
    }

    // A Codex file change can touch several files; a grant covers a later change only
    // when every file in it was already approved. Paths are compared as written.
    @Test func fileGrantsCoverSubsetsOfApprovedFilesAndNeverPathTricks() {
        func fileChangeRequest(_ paths: [String]) -> JobApprovalRequest {
            JobApprovalRequest(requestID: "r", toolName: "fileChange", displayName: "Change files", inputSummary: "", target: .files(paths: paths))
        }
        let fileGrant = JobApprovalGrant(coveringExactly: fileChangeRequest(["/job/a.txt", "/job/b.txt"]))
        #expect(fileGrant.covers(fileChangeRequest(["/job/b.txt"])))
        #expect(!fileGrant.covers(fileChangeRequest(["/job/b.txt", "/job/c.txt"])))
        #expect(!fileGrant.covers(fileChangeRequest(["/job/x/../a.txt"])))
        #expect(!fileGrant.covers(fileChangeRequest([])))
        let otherToolRequest = JobApprovalRequest(requestID: "r", toolName: "Write", displayName: "Write", inputSummary: "", target: .files(paths: ["/job/a.txt"]))
        #expect(!fileGrant.covers(otherToolRequest))
    }

    @Test func decisionsRoundTripThroughJSON() throws {
        let decisions: [JobApprovalDecision] = [
            .allowOnce,
            .allowForThisJob(JobApprovalGrant(coveringExactly: JobApprovalRequest(
                requestID: "r", toolName: "WebSearch", displayName: "Web search", inputSummary: "weather", target: .unspecified
            ))),
            .deny(message: "Not outside the job folder"),
        ]
        let decodedDecisions = try JSONDecoder().decode([JobApprovalDecision].self, from: JSONEncoder().encode(decisions))
        #expect(decodedDecisions == decisions)
    }
}
