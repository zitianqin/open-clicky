import Foundation

// A tool the server lists in `tools/list`.
public struct MCPToolDefinition: Hashable, Sendable {
    public let name: String
    // The short name Claude Code shows on the approval card as `display_name` (FINDINGS M2 §16).
    public let title: String
    public let description: String
    // A JSON Schema object for the tool's arguments.
    public let inputSchema: JobJSONValue
    public let isReadOnly: Bool

    var listedValue: JobJSONValue {
        .object([
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": .object(["title": .string(title), "readOnlyHint": .bool(isReadOnly)]),
        ])
    }
}

// What a tool call produced. A failure the model can act on (bad input, no permission,
// nothing found) is a result with `isError`, as the MCP spec asks for tool execution
// errors, so the model sees it and can correct itself (measured: the CLI hands it to the
// model as an `is_error` tool result with the text, FINDINGS §M5-R2).
public struct MCPToolCallResult: Hashable, Sendable {
    public let text: String
    public let isError: Bool

    public static func success(_ text: String) -> MCPToolCallResult {
        MCPToolCallResult(text: text, isError: false)
    }

    public static func failure(_ text: String) -> MCPToolCallResult {
        MCPToolCallResult(text: text, isError: true)
    }

    var resultValue: JobJSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(isError),
        ])
    }
}

// The tools behind an `MCPStdioServer`. `callTool` returns nil for a name it doesn't
// have, which the server answers as a protocol error (the spec's "unknown tool").
public protocol MCPToolProvider: Sendable {
    var toolDefinitions: [MCPToolDefinition] { get }
    func callTool(named toolName: String, arguments: [String: JobJSONValue]) async -> MCPToolCallResult?
}

// The server side of MCP over stdio: one JSON-RPC 2.0 message per line in, one per line
// out. It reads and writes nothing itself: `handle(line:)` takes a line and returns the
// line to write, if any, and `run` wires that to any line sequence and writer, so the
// helper passes stdin and stdout and the tests pass recorded lines.
//
// What Claude Code sends (measured, FINDINGS §M5-R2): `server/discover` (a newer draft,
// answered "method not found", after which the CLI falls back), `initialize` with protocol
// 2025-11-25, `notifications/initialized`, then `tools/list`; no `resources/list` to a
// server that declares only tools. Requests are handled one at a time, in order.
public actor MCPStdioServer {
    // The protocol versions whose messages this server's subset is written for: the
    // initialize, tools/list and tools/call shapes, text content and `isError` are the same
    // in all three. Newest first; the newest is answered to a version not listed, as the
    // spec's version negotiation asks.
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26"]

    // Claude Code's messages are a few kilobytes; a line far past that isn't one of them,
    // and decoding it would hold all of it in memory.
    static let maximumMessageLineByteCount = 1024 * 1024

    // JSON-RPC 2.0 error codes.
    enum ErrorCode {
        static let parseError: Int64 = -32700
        static let invalidRequest: Int64 = -32600
        static let methodNotFound: Int64 = -32601
        static let invalidParams: Int64 = -32602
    }

    private let serverName: String
    private let serverVersion: String
    private let toolProvider: any MCPToolProvider
    // Told about messages the server drops: replies to requests it never sent and lines it
    // can't answer at all. The helper writes them to stderr.
    private let reportDiscardedMessage: @Sendable (String) -> Void
    private(set) var negotiatedProtocolVersion: String?

    public init(serverName: String, serverVersion: String, toolProvider: any MCPToolProvider, reportDiscardedMessage: @escaping @Sendable (String) -> Void) {
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.toolProvider = toolProvider
        self.reportDiscardedMessage = reportDiscardedMessage
    }

    // Answers every line until the input ends.
    public nonisolated func run<Lines: AsyncSequence>(lines: Lines, writeLine: @Sendable (String) -> Void) async throws where Lines.Element == String {
        for try await line in lines {
            if let responseLine = await handle(line: line) {
                writeLine(responseLine)
            }
        }
    }

    // The line to write back, or nil when the message needs no answer (a notification, an
    // empty line, a reply from the client).
    public func handle(line: String) async -> String? {
        let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLine.isEmpty else { return nil }
        guard trimmedLine.utf8.count <= Self.maximumMessageLineByteCount else {
            return Self.oversizedLineResponse
        }
        let message: JobJSONValue
        do {
            message = try JSONDecoder().decode(JobJSONValue.self, from: Data(trimmedLine.utf8))
        } catch {
            reportDiscardedMessage("Unparseable line: \(error)")
            return Self.errorLine(id: .null, code: ErrorCode.parseError, message: "Parse error")
        }
        // Batches were removed from MCP in 2025-06-18, so an array is never valid.
        guard case .object(let messageFields) = message, messageFields["jsonrpc"] == .string("2.0") else {
            return Self.errorLine(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request")
        }
        let requestID = messageFields["id"]
        guard case .string(let method) = messageFields["method"] else {
            // A reply from the client: this server sends no requests, so it answers nothing.
            reportDiscardedMessage("Reply to a request this server never sent (id \(requestID.map(Self.encodedLine) ?? "none"))")
            return nil
        }
        // A notification. None needs anything done: requests are handled in order, so
        // there is never one in flight to cancel by the time `notifications/cancelled` is
        // read, and `notifications/initialized` changes nothing for a tools-only server.
        guard let requestID else { return nil }
        // MCP request ids are strings or integers, never null.
        switch requestID {
        case .string, .integer:
            break
        default:
            return Self.errorLine(id: .null, code: ErrorCode.invalidRequest, message: "Invalid Request: id must be a string or an integer")
        }
        let parameters: [String: JobJSONValue]
        switch messageFields["params"] {
        case nil:
            parameters = [:]
        case .object(let parameterFields):
            parameters = parameterFields
        default:
            return Self.errorLine(id: requestID, code: ErrorCode.invalidParams, message: "Invalid params: params must be an object")
        }
        return await respond(toRequestID: requestID, method: method, parameters: parameters)
    }

    private func respond(toRequestID requestID: JobJSONValue, method: String, parameters: [String: JobJSONValue]) async -> String {
        switch method {
        case "initialize":
            return initialize(requestID: requestID, parameters: parameters)
        case "ping":
            return Self.resultLine(id: requestID, result: .object([:]))
        case "tools/list":
            guard negotiatedProtocolVersion != nil else { return Self.notInitializedLine(id: requestID) }
            return Self.resultLine(id: requestID, result: .object(["tools": .array(toolProvider.toolDefinitions.map(\.listedValue))]))
        case "tools/call":
            guard negotiatedProtocolVersion != nil else { return Self.notInitializedLine(id: requestID) }
            return await callTool(requestID: requestID, parameters: parameters)
        default:
            // `server/discover` included: answering "not found" is what makes Claude Code
            // fall back to `initialize` (measured).
            return Self.errorLine(id: requestID, code: ErrorCode.methodNotFound, message: "Method not found: \(method)")
        }
    }

    private func initialize(requestID: JobJSONValue, parameters: [String: JobJSONValue]) -> String {
        guard negotiatedProtocolVersion == nil else {
            return Self.errorLine(id: requestID, code: ErrorCode.invalidRequest, message: "Already initialized")
        }
        guard case .string(let requestedProtocolVersion) = parameters["protocolVersion"] else {
            return Self.errorLine(id: requestID, code: ErrorCode.invalidParams, message: "Invalid params: protocolVersion is required")
        }
        let protocolVersion = Self.supportedProtocolVersions.contains(requestedProtocolVersion) ? requestedProtocolVersion : Self.supportedProtocolVersions[0]
        negotiatedProtocolVersion = protocolVersion
        // Tools only, and a fixed list for the process's life (the turn's switches decide
        // it when the helper starts), so no `listChanged`.
        return Self.resultLine(id: requestID, result: .object([
            "protocolVersion": .string(protocolVersion),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": .object(["name": .string(serverName), "version": .string(serverVersion)]),
        ]))
    }

    private func callTool(requestID: JobJSONValue, parameters: [String: JobJSONValue]) async -> String {
        guard case .string(let toolName) = parameters["name"] else {
            return Self.errorLine(id: requestID, code: ErrorCode.invalidParams, message: "Invalid params: name is required")
        }
        let arguments: [String: JobJSONValue]
        switch parameters["arguments"] {
        case nil, .null:
            arguments = [:]
        case .object(let argumentFields):
            arguments = argumentFields
        default:
            return Self.errorLine(id: requestID, code: ErrorCode.invalidParams, message: "Invalid params: arguments must be an object")
        }
        guard let toolCallResult = await toolProvider.callTool(named: toolName, arguments: arguments) else {
            return Self.errorLine(id: requestID, code: ErrorCode.invalidParams, message: "Unknown tool: \(toolName)")
        }
        return Self.resultLine(id: requestID, result: toolCallResult.resultValue)
    }

    // The answer to a line longer than `maximumMessageLineByteCount`: the request can't be
    // read, so it has no id. `MCPStdioLineReader` answers with it for a line it stopped
    // reading, as `handle(line:)` does for one it is given whole.
    public static let oversizedLineResponse = errorLine(id: .null, code: ErrorCode.invalidRequest, message: "Message too large")

    // No standard code exists for it; the spec only says requests other than ping
    // shouldn't come before initialize.
    private static func notInitializedLine(id: JobJSONValue) -> String {
        errorLine(id: id, code: ErrorCode.invalidRequest, message: "Server not initialized")
    }

    private static func resultLine(id: JobJSONValue, result: JobJSONValue) -> String {
        encodedLine(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
    }

    private static func errorLine(id: JobJSONValue, code: Int64, message: String) -> String {
        encodedLine(.object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "error": .object(["code": .integer(code), "message": .string(message)]),
        ]))
    }

    // One line: the encoder escapes line breaks inside strings, and the compact format
    // writes none between values.
    static func encodedLine(_ value: JobJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            // Every case of `JobJSONValue` encodes, but a non-finite number would not; the
            // answer then says so rather than writing nothing.
            return #"{"error":{"code":-32603,"message":"Internal error: unencodable response"},"id":null,"jsonrpc":"2.0"}"#
        }
    }
}
