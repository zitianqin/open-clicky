import Darwin
import Foundation
import Testing
@testable import OpenClickyCore

// The helper's stdin reader and the loop that serves MCP on two file descriptors. The
// reader must stop holding a line once it passes the cap (M5 S5 review): a client that
// never ends a line can't grow the helper's memory.
struct MCPStdioTransportTests {
    @Test func splitsLinesAcrossReads() {
        var lineReader = MCPStdioLineReader(maximumLineByteCount: 100)
        #expect(lineReader.lines(appending: Array("{\"a\":1}\n{\"b\"".utf8)) == [.message("{\"a\":1}")])
        #expect(lineReader.lines(appending: Array(":2}\n\n".utf8)) == [.message("{\"b\":2}"), .message("")])
        #expect(lineReader.lineAtEndOfInput() == nil)
        #expect(lineReader.lines(appending: Array("tail".utf8)).isEmpty)
        #expect(lineReader.lineAtEndOfInput() == .message("tail"))
    }

    @Test func dropsALineOnceItPassesTheCapWithoutHoldingIt() {
        let maximumLineByteCount = 16
        var lineReader = MCPStdioLineReader(maximumLineByteCount: maximumLineByteCount)
        // Fed in pieces with no newline: never more than the cap is held.
        for _ in 0..<1000 {
            #expect(lineReader.lines(appending: Array(repeating: UInt8(ascii: "x"), count: 7)).isEmpty)
            #expect(lineReader.heldByteCount <= maximumLineByteCount)
        }
        // Its newline ends it as too long, and the next line reads normally.
        #expect(lineReader.lines(appending: Array("xx\nok\n".utf8)) == [.tooLong, .message("ok")])
        // Exactly the cap is still a line.
        let lineAtTheCap = String(repeating: "y", count: maximumLineByteCount)
        #expect(lineReader.lines(appending: Array((lineAtTheCap + "\n").utf8)) == [.message(lineAtTheCap)])
        // A too-long line with no newline before the input ends is answered too.
        _ = lineReader.lines(appending: Array(repeating: UInt8(ascii: "z"), count: maximumLineByteCount + 1))
        #expect(lineReader.lineAtEndOfInput() == .tooLong)
    }

    @Test func theHelpersReaderUsesTheServersCap() {
        #expect(MCPStdioLineReader().maximumLineByteCount == MCPStdioServer.maximumMessageLineByteCount)
    }

    // Over real pipes: a handshake, a line far over the cap (answered, not held), a ping.
    @Test func servesOverFileDescriptorsUntilInputEnds() async throws {
        let toolbox = try MacToolbox(enabledGroups: [.contacts], backends: MacToolBackends(contacts: FakeContactsAccess()), jobFolderURL: URL(filePath: "/nonexistent-job-folder"), timeZone: TimeZone(identifier: "Europe/Berlin")!)
        let server = MCPStdioServer(serverName: MacAppsConnector.serverInfoName, serverVersion: "1", toolProvider: toolbox) { _ in }
        var inputPipe: [Int32] = [0, 0]
        var outputPipe: [Int32] = [0, 0]
        #expect(pipe(&inputPipe) == 0)
        #expect(pipe(&outputPipe) == 0)
        let inputReadEnd = inputPipe[0], inputWriteEnd = inputPipe[1]
        let outputReadEnd = outputPipe[0], outputWriteEnd = outputPipe[1]

        let serving = Task { await MCPStdioTransport.serve(server, readingFrom: inputReadEnd, writingTo: outputWriteEnd) }
        // Written from its own thread: the pipe holds far less than the oversized line, so
        // the writes block until the server's reader drains them.
        let writing = Task.detached {
            let oversizedLine = String(repeating: "x", count: MCPStdioServer.maximumMessageLineByteCount * 2)
            let inputText = [
                #"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
                oversizedLine,
                #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
            ].joined(separator: "\n") + "\n"
            _ = MCPStdioTransport.writeLine(String(inputText.dropLast()), to: inputWriteEnd)
            close(inputWriteEnd)
        }
        await writing.value
        #expect(await serving.value == .inputEnded)
        close(outputWriteEnd)
        close(inputReadEnd)

        let outputData = FileHandle(fileDescriptor: outputReadEnd, closeOnDealloc: true).readDataToEndOfFile()
        let responses = try String(decoding: outputData, as: UTF8.self).split(separator: "\n").map { line in
            try JSONDecoder().decode(JobJSONValue.self, from: Data(line.utf8))
        }
        #expect(responses.count == 4)
        #expect(responses[0]["id"] == .integer(0))
        #expect(responses[1]["result"]?["tools"]?.arrayValue?.map { $0["name"]?.stringValue } == ["contacts_search"])
        #expect(responses[2]["error"]?["message"] == .string("Message too large"))
        #expect(responses[3]["id"] == .integer(2))
        #expect(responses[3]["result"] == .object([:]))
    }
}
