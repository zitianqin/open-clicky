import Foundation
import Testing
@testable import OpenClickyCore

// The server against what Claude Code 2.1.341 actually sent a tools-only stdio server
// (Fixtures/MacTools/claude-mcp-tools-only-server.jsonl, FINDINGS §M5-R2), and the
// JSON-RPC and MCP rules around it.
struct MCPStdioServerTests {
    private final class DiscardedMessages: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String] = []
        func append(_ message: String) { lock.withLock { messages.append(message) } }
        var all: [String] { lock.withLock { messages } }
    }

    private func makeServer(enabledGroups: Set<MacToolGroup> = [.contacts], discardedMessages: DiscardedMessages = DiscardedMessages()) throws -> MCPStdioServer {
        let toolbox = try MacToolbox(
            enabledGroups: enabledGroups,
            backends: MacToolBackends(contacts: FakeContactsAccess()),
            jobFolderURL: URL(filePath: "/nonexistent-job-folder"),
            timeZone: TimeZone(identifier: "Europe/Berlin")!)
        return MCPStdioServer(serverName: "openclicky-mac-apps", serverVersion: "1", toolProvider: toolbox) { message in
            discardedMessages.append(message)
        }
    }

    private func recordedLines() throws -> [String] {
        let fixtureText = try String(contentsOf: FixtureTranscript.fixtureURL("MacTools/claude-mcp-tools-only-server.jsonl"), encoding: .utf8)
        return fixtureText.split(separator: "\n").map(String.init)
    }

    @Test func answersTheRecordedHandshake() async throws {
        let server = try makeServer()
        let recordedLines = try recordedLines()

        // server/discover: "method not found" is what made the CLI fall back to initialize.
        let discoverResponse = try decodedJSON(await server.handle(line: recordedLines[0]))
        #expect(discoverResponse["id"] == .string("server-discover-probe-1"))
        #expect(discoverResponse["error"]?["code"] == .integer(-32601))

        let initializeResponse = try decodedJSON(await server.handle(line: recordedLines[1]))
        #expect(initializeResponse["jsonrpc"] == .string("2.0"))
        #expect(initializeResponse["id"] == .integer(0))
        #expect(initializeResponse["result"]?["protocolVersion"] == .string("2025-11-25"))
        // Tools only, so the CLI asks for no resources (it sent no resources/list).
        #expect(initializeResponse["result"]?["capabilities"] == .object(["tools": .object([:])]))
        #expect(initializeResponse["result"]?["serverInfo"]?["name"] == .string("openclicky-mac-apps"))

        #expect(await server.handle(line: recordedLines[2]) == nil)

        let toolsListResponse = try decodedJSON(await server.handle(line: recordedLines[3]))
        #expect(toolsListResponse["id"] == .integer(1))
        let listedTools = toolsListResponse["result"]?["tools"]?.arrayValue ?? []
        #expect(listedTools.map { $0["name"]?.stringValue } == ["contacts_search"])
        #expect(listedTools.first?["inputSchema"]?["additionalProperties"] == .bool(false))
        #expect(listedTools.first?["annotations"]?["readOnlyHint"] == .bool(true))

        // The recorded calls name the probe's tools, which this server doesn't have: an
        // unknown tool is a protocol error, as the spec says.
        let unknownToolResponse = try decodedJSON(await server.handle(line: recordedLines[4]))
        #expect(unknownToolResponse["id"] == .integer(2))
        #expect(unknownToolResponse["error"]?["code"] == .integer(-32602))
        #expect(unknownToolResponse["error"]?["message"] == .string("Unknown tool: always_fails"))
    }

    // The recorded call shape (with the CLI's `_meta`), naming a real tool.
    @Test func answersARecordedCallShapeForARealTool() async throws {
        let server = try makeServer()
        let recordedLines = try recordedLines()
        _ = await server.handle(line: recordedLines[1])
        let callLine = recordedLines[4].replacingOccurrences(of: #""name":"always_fails","arguments":{}"#, with: #""name":"contacts_search","arguments":{"name":"Ada"}"#)
        let callResponse = try decodedJSON(await server.handle(line: callLine))
        #expect(callResponse["id"] == .integer(2))
        #expect(callResponse["result"]?["isError"] == .bool(false))
        let resultText = callResponse["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        let resultValue = try decodedJSON(resultText)
        #expect(resultValue["contacts"]?.arrayValue?.first?["name"] == .string("Ada Example"))
    }

    // Bad input is a tool execution error (`isError`), which the model sees and can fix.
    @Test func invalidArgumentsAreAToolErrorResult() async throws {
        let server = try makeServer()
        _ = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        let callResponse = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":"call-1","method":"tools/call","params":{"name":"contacts_search","arguments":{"name":"Ada","extra":1}}}"#))
        #expect(callResponse["id"] == .string("call-1"))
        #expect(callResponse["result"]?["isError"] == .bool(true))
        #expect(callResponse["result"]?["content"]?.arrayValue?.first?["text"] == .string("unknown argument: extra"))
    }

    @Test(arguments: [
        ("2025-11-25", "2025-11-25"),
        ("2025-06-18", "2025-06-18"),
        ("2025-03-26", "2025-03-26"),
        // A version this server doesn't know is answered with its newest.
        ("2099-01-01", "2025-11-25"),
        ("2024-11-05", "2025-11-25"),
    ])
    func negotiatesTheProtocolVersion(requestedVersion: String, answeredVersion: String) async throws {
        let server = try makeServer()
        let response = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(requestedVersion)"}}"#))
        #expect(response["result"]?["protocolVersion"] == .string(answeredVersion))
    }

    @Test func refusesInitializeWithoutAVersionAndASecondInitialize() async throws {
        let server = try makeServer()
        let missingVersionResponse = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#))
        #expect(missingVersionResponse["error"]?["code"] == .integer(-32602))
        _ = await server.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        let secondResponse = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#))
        #expect(secondResponse["error"]?["code"] == .integer(-32600))
    }

    // Ping works at any time; tools wait for initialize.
    @Test func pingAnswersBeforeInitializeButToolsDont() async throws {
        let server = try makeServer()
        let pingResponse = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":"p","method":"ping"}"#))
        #expect(pingResponse["result"] == .object([:]))
        for method in ["tools/list", "tools/call"] {
            let response = try decodedJSON(await server.handle(line: #"{"jsonrpc":"2.0","id":7,"method":"\#(method)","params":{"name":"contacts_search"}}"#))
            #expect(response["error"]?["code"] == .integer(-32600))
            #expect(response["error"]?["message"] == .string("Server not initialized"))
        }
    }

    @Test(arguments: [
        ("not json", -32700),
        ("[]", -32600),
        (#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#, -32600),
        (#"{"id":1,"method":"ping"}"#, -32600),
        (#"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#, -32600),
        (#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#, -32600),
        (#"{"jsonrpc":"2.0","id":1,"method":"ping","params":[1]}"#, -32602),
        (#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#, -32601),
    ])
    func answersMalformedMessagesWithTheirJSONRPCError(line: String, errorCode: Int64) async throws {
        let server = try makeServer()
        let response = try decodedJSON(await server.handle(line: line))
        #expect(response["error"]?["code"] == .integer(errorCode))
    }

    @Test func refusesMalformedToolCalls() async throws {
        let server = try makeServer()
        _ = await server.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}"#)
        for line in [
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"contacts_search","arguments":"Ada"}}"#,
            // Disabled group: not listed, so not callable either.
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"reminders_list","arguments":{}}}"#,
        ] {
            let response = try decodedJSON(await server.handle(line: line))
            #expect(response["error"]?["code"] == .integer(-32602))
        }
    }

    // A reply from the client to a request the server never made is dropped and reported;
    // notifications and blank lines get nothing.
    @Test func answersNothingToRepliesNotificationsAndBlankLines() async throws {
        let discardedMessages = DiscardedMessages()
        let server = try makeServer(discardedMessages: discardedMessages)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","id":9,"result":{}}"#) == nil)
        #expect(await server.handle(line: #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#) == nil)
        #expect(await server.handle(line: "   ") == nil)
        #expect(discardedMessages.all.count == 1)
    }

    @Test func refusesAnOversizedLine() async throws {
        let server = try makeServer()
        let oversizedLine = #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":""# + String(repeating: "a", count: MCPStdioServer.maximumMessageLineByteCount) + #""}}"#
        let response = try decodedJSON(await server.handle(line: oversizedLine))
        #expect(response["error"]?["code"] == .integer(-32600))
    }

    // Every answer is one line, even when a result's text holds line breaks.
    @Test func runWritesOneLinePerAnswer() async throws {
        let server = try makeServer()
        let (lines, linesContinuation) = AsyncStream<String>.makeStream()
        for line in try recordedLines().prefix(4) { linesContinuation.yield(line) }
        linesContinuation.yield(#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"contacts_search","arguments":{"name":"line\nbreak"}}}"#)
        linesContinuation.finish()
        let writtenLines = DiscardedMessages()
        try await server.run(lines: lines) { writtenLines.append($0) }
        #expect(writtenLines.all.count == 4)
        #expect(writtenLines.all.allSatisfy { !$0.contains("\n") })
    }
}
