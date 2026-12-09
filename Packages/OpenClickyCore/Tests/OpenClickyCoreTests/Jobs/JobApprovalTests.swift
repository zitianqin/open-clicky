import Foundation
import Testing
@testable import OpenClickyCore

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
// The mappings below are minimal stand-ins for the session code of later stages.
struct JobApprovalTests {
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

    // The file-change request carries no path (measured in stage 0), so the paths come
    // from the `fileChange` item it names.
    private func codexFileChangeApprovalRequest() throws -> JobApprovalRequest {
        let fixtureFileName = "codex-jobs-approvals-accept-for-session.transcript"
        let serverRequest = try #require(try receivedJSONValues(in: fixtureFileName) { jsonValue in
            jsonValue["method"]?.stringValue == "item/fileChange/requestApproval"
        }.first)
        let requestParameters = try #require(serverRequest["params"])
        let itemID = try #require(requestParameters["itemId"]?.stringValue)
        let fileChangeItem = try #require(try receivedJSONValues(in: fixtureFileName) { jsonValue in
            jsonValue["method"]?.stringValue == "item/started" && jsonValue["params"]?["item"]?["id"]?.stringValue == itemID
        }.first?["params"]?["item"])
        guard case .integer(let jsonRPCID) = try #require(serverRequest["id"]),
              case .array(let changes) = try #require(fileChangeItem["changes"]) else {
            throw FixtureShapeError()
        }
        return JobApprovalRequest(
            requestID: String(jsonRPCID),
            toolName: "fileChange",
            displayName: "Change files",
            // Codex sent `"reason": null` for this request.
            inputSummary: requestParameters["reason"]?.stringValue ?? "",
            toolInput: requestParameters,
            target: .files(paths: try changes.map { change in try #require(change["path"]?.stringValue) })
        )
    }

    private struct FixtureShapeError: Error {}

    // Every write asks: the three writes become three requests, each naming its own file,
    // with the tool's input kept exactly for Claude's `updatedInput` echo.
    @Test func claudeWriteRequestsMapWithTheirFilesAndExactInput() throws {
        let writeRequests = try claudeApprovalRequests(in: "claude-can-use-tool-allow-and-deny.transcript")
        #expect(writeRequests.map(\.target) == ["a.txt", "b.txt", "c.txt"].map { fileName in
            JobApprovalTarget.files(paths: ["/private/tmp/openclicky-fixture/job/output/\(fileName)"])
        })
        let firstWriteRequest = try #require(writeRequests.first)
        #expect(firstWriteRequest.requestID == "00000000-0000-4000-8000-000000000005")
        #expect(firstWriteRequest.toolName == "Write")
        #expect(firstWriteRequest.inputSummary == "output/a.txt")
        #expect(firstWriteRequest.toolInput == .object([
            "file_path": .string("/private/tmp/openclicky-fixture/job/output/a.txt"), "content": .string("a"),
        ]))
    }

    @Test func codexCommandRequestsMapWithTheirCommandAndFolder() throws {
        let commandApprovalRequest = try codexCommandApprovalRequest()
        #expect(commandApprovalRequest.requestID == "0")
        #expect(commandApprovalRequest.target == .command(
            commandLine: "/bin/zsh -lc 'sh escape.sh'",
            workingDirectoryPath: "/private/tmp/openclicky-fixture/job"
        ))
        #expect(commandApprovalRequest.inputSummary.contains("escape.sh"))
    }

    @Test func codexFileChangeRequestsTakeTheirPathsFromTheItem() throws {
        let fileChangeApprovalRequest = try codexFileChangeApprovalRequest()
        #expect(fileChangeApprovalRequest.requestID == "1")
        #expect(fileChangeApprovalRequest.target == .files(paths: ["/private/tmp/openclicky-fixture/outside/patched.txt"]))
    }

    @Test func decisionsAndToolInputRoundTripThroughJSON() throws {
        let decisions: [JobApprovalDecision] = [.allowOnce, .deny(message: "Not outside the job folder"), .cancel]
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
