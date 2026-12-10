import Foundation
@testable import OpenClickyCore

// A shell script standing in for `claude`: it prints scripted stream-json lines and logs
// what the session sends, so a test can drive a whole turn through the real process
// plumbing. Each script reads the turn's user message first. The job's environment is
// minimal, so the logs' absolute paths are baked into the script rather than passed in.
// Every printed line has `sessionIDPlaceholder` replaced by the session id the script
// was given (`--session-id` or `--resume`), since a new session's id is made per spawn,
// and `workingDirectoryPlaceholder` by the folder it runs in (the job's), so one script
// serves several jobs. `requestedToolsPlaceholder` becomes the tools named in `--tools`
// plus StructuredOutput, as the real CLI reports them in `system/init`, so the same
// script serves either autonomy level. Each launch appends its folder to `invocationsLogURL`.
struct FakeClaudeJobCLI {
    let scratchFolderURL: URL
    let executableURL: URL

    var argumentsLogURL: URL { scratchFolderURL.appending(path: "arguments.log") }
    var standardInputLogURL: URL { scratchFolderURL.appending(path: "stdin.log") }
    var environmentLogURL: URL { scratchFolderURL.appending(path: "environment.log") }
    var invocationsLogURL: URL { scratchFolderURL.appending(path: "invocations.log") }

    init(in scratchFolderURL: URL, scriptBody: String) throws {
        self.scratchFolderURL = scratchFolderURL
        executableURL = scratchFolderURL.appending(path: "claude")
        let script = """
            #!/bin/sh
            working_directory=$(pwd -P)
            printf '%s\\n' "$working_directory" >> '\(scratchFolderURL.appending(path: "invocations.log").path)'
            printf '%s\\n' "$@" > '\(scratchFolderURL.appending(path: "arguments.log").path)'
            /usr/bin/env > '\(scratchFolderURL.appending(path: "environment.log").path)'
            log_line() { printf '%s\\n' "$1" >> '\(scratchFolderURL.appending(path: "stdin.log").path)'; }
            session_id=''
            requested_tools=''
            previous_argument=''
            for argument in "$@"; do
                case "$previous_argument" in
                    --session-id|--resume) session_id="$argument" ;;
                    --tools) requested_tools="$argument" ;;
                esac
                previous_argument="$argument"
            done
            reported_tools="\\"$(printf '%s' "$requested_tools" | sed 's/,/","/g')\\",\\"\(ClaudeJobToolName.structuredOutput.rawValue)\\""
            read -r turn_line; log_line "$turn_line"
            \(scriptBody)
            """
        try script.write(to: executableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    func loggedLines(at logURL: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: logURL.path) else { return [] }
        return try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    static let sessionIDPlaceholder = "SESSION_ID_FROM_ARGUMENTS"
    static let workingDirectoryPlaceholder = "WORKING_DIRECTORY_OF_THE_PROCESS"
    static let requestedToolsPlaceholder = "TOOLS_REQUESTED_IN_THE_ARGUMENTS"

    // A shell line printing `jsonLine` on stdout, with the session id and working folder
    // filled in.
    static func emit(_ jsonLine: String) -> String {
        "printf '%s\\n' '\(jsonLine.replacingOccurrences(of: "'", with: "'\\''"))' | sed \"s/\(sessionIDPlaceholder)/$session_id/g; s|\(workingDirectoryPlaceholder)|$working_directory|g; s|\(requestedToolsPlaceholder)|$reported_tools|g\""
    }

    // The value after `flag` in the logged arguments.
    func loggedArgument(after flag: String) throws -> String? {
        let arguments = try loggedLines(at: argumentsLogURL)
        guard let flagIndex = arguments.firstIndex(of: flag), arguments.indices.contains(flagIndex + 1) else { return nil }
        return arguments[flagIndex + 1]
    }

    // Logs every further stdin line until the session closes stdin.
    static let logStandardInputUntilClosed = #"while read -r line; do log_line "$line"; done"#

    // `toolNames` nil reports the tools the session asked for (`requestedToolsPlaceholder`).
    static func initialization(workingDirectoryPath: String, sessionID: String, toolNames: [String]? = nil, permissionMode: String = "acceptEdits") -> String {
        let quotedToolNames = toolNames.map { toolNames in toolNames.map { "\"\($0)\"" }.joined(separator: ",") } ?? requestedToolsPlaceholder
        return #"{"type":"system","subtype":"init","cwd":"\#(workingDirectoryPath)","session_id":"\#(sessionID)","tools":[\#(quotedToolNames)],"permissionMode":"\#(permissionMode)","model":"claude-haiku-5-5",\#(lockedDownInitializationFields)}"#
    }

    // What a locked-down job's init reports besides its tools, as recorded (FINDINGS M2 §13):
    // no MCP servers, skills, slash commands or extra folders, and built-in plugins only.
    static let lockedDownInitializationFields = #""mcp_servers":[],"slash_commands":[],"skills":[],"plugins":[{"name":"cc-plugin-agents-md","path":"builtin","source":"cc-plugin-agents-md@builtin"}],"additional_directories":[]"#

    static let allExpectedToolNames = ClaudeJobToolName.toolsExpectedAtInitialization(for: .askEachTime).map(\.rawValue)

    static let assistantText = #"{"type":"assistant","message":{"content":[{"type":"text","text":"On it."}]}}"#

    // Logs stdin in the background, so the script can go on ignoring everything.
    static let logStandardInputInTheBackground = #"(while read -r line; do log_line "$line"; done) <&0 &"#

    static func successfulResult(spokenSummary: String) -> String {
        #"{"type":"result","subtype":"success","is_error":false,"result":"{}","structured_output":{"spokenSummary":"\#(spokenSummary)","details":"Wrote output/hello.txt.","outputFiles":["output/hello.txt"]},"terminal_reason":"completed","permission_denials":[],"model_usage_since_last_result":{"claude-haiku-5-5":{"inputTokens":10,"outputTokens":20,"cacheReadInputTokens":30,"cacheCreationInputTokens":5,"costUSD":0.0125}}}"#
    }

    static let interruptedResult = #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null,"structured_output":null,"terminal_reason":"aborted_streaming","errors":[],"permission_denials":[],"model_usage_since_last_result":{}}"#

    static func canUseToolRequest(requestID: String, filePath: String) -> String {
        #"{"type":"control_request","request_id":"\#(requestID)","request":{"subtype":"can_use_tool","tool_name":"Write","display_name":"Write","input":{"file_path":"\#(filePath)","content":"hi","mode":100},"description":"output/hello.txt","permission_suggestions":[],"tool_use_id":"toolu_1"}}"#
    }
}
