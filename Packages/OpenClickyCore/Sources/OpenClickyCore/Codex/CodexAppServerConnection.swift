import Foundation

// Where to start a `codex app-server` process and which lockdown it runs under.
struct CodexAppServerLaunch: Sendable {
    let executableURL: URL
    // Must put `node` on PATH: `codex` is a Node script.
    let environment: [String: String]
    // Must exist: `codex mcp list` and `app-server` both run in it.
    let workingDirectoryURL: URL
    let lockdownProfile: CodexLockdownProfile
}

// One `codex app-server` process and the JSON-RPC bookkeeping on it, shared by the chat
// (`CodexHarness`) and background jobs. Its owner (an actor) keeps it, feeds it the
// responses it reads from the process's events, and decides what each answer means.
//
// Starting takes two steps, so the owner can check between them that it still wants
// the process (the first step is slow):
// 1. `lockdownArguments(for:)` lists the user's MCP servers and builds the profile's
//    lockdown flags (see `CodexLockdownArguments`). Codex never runs without them, so a
//    failure here is the session's failure.
// 2. `start(_:lockdownArguments:generation:clientVersion:onWriteFailure:)` spawns
//    `app-server` with those flags and sends `initialize`. Its answer comes back
//    through `route(_:)`, which sends `initialized` once it succeeded; only then may
//    the owner send requests of its own.
//
// Requests are numbered from 1 on every process; `route(_:)` matches each answer to
// the request it answers by id.
struct CodexAppServerConnection<RequestPurpose: Sendable>: Sendable {
    // What an answer from Codex turned out to answer.
    enum ResponseRouting: Sendable {
        // `initialize` succeeded (`initialized` has been sent), or failed with a
        // failure ready to report.
        case initializeAnswered(Result<CodexInitializeResult, AgentHarnessFailure>)
        case answer(to: RequestPurpose, CodexResponse.Outcome)
        // An id this connection never sent.
        case unknownRequest
    }

    private enum OutstandingRequest: Sendable {
        case initialize
        case owners(RequestPurpose)
    }

    let process: AgentProcess
    private(set) var hasAnsweredInitialize = false
    private var lastIssuedRequestNumber = 0
    private var outstandingRequests: [CodexRequestID: OutstandingRequest] = [:]
    private let onWriteFailure: @Sendable (any Error) -> Void

    private init(process: AgentProcess, onWriteFailure: @escaping @Sendable (any Error) -> Void) {
        self.process = process
        self.onWriteFailure = onWriteFailure
    }

    // MARK: - Starting

    // Lists the user's MCP servers and builds the lockdown flags for `launch`'s profile.
    static func lockdownArguments(for launch: CodexAppServerLaunch) async -> Result<[String], AgentHarnessFailure> {
        do {
            return .success(try await CodexLockdownArguments.query(
                for: launch.lockdownProfile,
                executableURL: launch.executableURL,
                environment: launch.environment,
                workingDirectoryURL: launch.workingDirectoryURL
            ))
        } catch CodexLockdownArgumentsError.mcpServersCannotBeTurnedOff(let mcpServerNames) {
            // The names come from the user's config, so they go in the private detail,
            // which the panel shows right after the summary's colon, followed by what
            // to do about them.
            return .failure(AgentHarnessFailure(
                summary: "Codex wasn't started because OpenClicky can't turn off these MCP servers",
                privateDetail: "\(mcpServerNames.joined(separator: ", ")). Rename them in ~/.codex/config.toml to use only letters, digits, - and _, or remove them"
            ))
        } catch {
            // Without the server list the user's MCP servers can't be turned off, and
            // Codex never runs without the full lockdown flag set.
            // The error can quote Codex's stderr, which can hold the user's paths.
            return .failure(AgentHarnessFailure(
                summary: "Couldn't list Codex's MCP servers to turn them off, so Codex wasn't started",
                privateDetail: String(describing: error)
            ))
        }
    }

    // Spawns `app-server` with the lockdown flags and sends `initialize`.
    // `onWriteFailure` is called (on a background queue) when a line can't be written,
    // which means the process's stdin is gone.
    static func start(
        _ launch: CodexAppServerLaunch,
        lockdownArguments: [String],
        generation: Int,
        clientVersion: String,
        onWriteFailure: @escaping @Sendable (any Error) -> Void
    ) -> Result<Self, AgentHarnessFailure> {
        let process: AgentProcess
        do {
            process = try AgentProcess.launch(
                executableURL: launch.executableURL,
                arguments: ["app-server"] + lockdownArguments,
                environment: launch.environment,
                workingDirectoryURL: launch.workingDirectoryURL,
                generation: generation,
                // A job's commands run in process groups of their own, which a signal to
                // app-server's group misses (FINDINGS §37, §42).
                endsDescendantProcessGroupsWhenSignalled: launch.lockdownProfile == .job
            )
        } catch {
            // The error names the executable's path, which contains the user's account
            // name, so it goes in the private detail.
            return .failure(AgentHarnessFailure(summary: "Couldn't start Codex", privateDetail: String(describing: error)))
        }
        var connection = Self(process: process, onWriteFailure: onWriteFailure)
        connection.issueRequest(.initialize) { requestID in
            CodexClientLine.initializeRequest(requestID: requestID, clientIdentity: CodexClientIdentity(version: clientVersion), lockdownProfile: launch.lockdownProfile)
        }
        return .success(connection)
    }

    // What to report when the process exits before its session started. Before
    // `initialize` is answered that may be a lockdown flag this version rejects, an
    // error in the user's own Codex config, or a crash; its stderr says which. Starting
    // Codex without the flags would let it act before the activity check can stop it,
    // so sessions fail closed on this and retry only with the flags.
    static func exitedWhileStartingFailure(_ exitReport: AgentProcessExitReport, hadAnsweredInitialize: Bool) -> AgentHarnessFailure {
        let summary = hadAnsweredInitialize
            ? "Codex \(exitReport.exitStatus) while starting"
            : "Codex \(exitReport.exitStatus) while starting (it may have rejected OpenClicky's safety settings, or your Codex config has an error)"
        return AgentHarnessFailure(summary: summary, privateDetail: exitReport.recentStandardError)
    }

    // MARK: - Writing

    // Numbers the next request, remembers what it is for, and writes the line
    // `makeLine` builds for it.
    mutating func sendRequest(_ requestPurpose: RequestPurpose, makeLine: (CodexRequestID) -> String) {
        issueRequest(.owners(requestPurpose), makeLine: makeLine)
    }

    // Writes a line that isn't a request of ours: a notification or an answer to one of
    // Codex's requests.
    func send(_ line: String) {
        process.enqueueLineWrite(line, onWriteFailure: onWriteFailure)
    }

    private mutating func issueRequest(_ outstandingRequest: OutstandingRequest, makeLine: (CodexRequestID) -> String) {
        lastIssuedRequestNumber += 1
        let requestID = CodexRequestID.number(lastIssuedRequestNumber)
        outstandingRequests[requestID] = outstandingRequest
        send(makeLine(requestID))
    }

    // MARK: - Reading

    // Matches an answer to the request it answers. Answering `initialize` sends
    // `initialized` (Codex ignores other requests until then).
    mutating func route(_ response: CodexResponse) -> ResponseRouting {
        switch outstandingRequests.removeValue(forKey: response.id) {
        case nil:
            return .unknownRequest
        case .owners(let requestPurpose):
            return .answer(to: requestPurpose, response.outcome)
        case .initialize:
            switch response.outcome {
            case .success(let resultLine):
                hasAnsweredInitialize = true
                send(CodexClientLine.initializedNotification())
                // Every field is optional, so only a result that isn't an object fails;
                // it then reads as one without them (a job refuses what it can't check).
                let initializeResult = (try? CodexResponse.decodeResult(CodexInitializeResult.self, fromResultLine: resultLine)) ?? CodexInitializeResult(codexHome: nil)
                return .initializeAnswered(.success(initializeResult))
            case .failure(let error):
                return .initializeAnswered(.failure(AgentHarnessFailure(
                    summary: "Codex rejected initialize",
                    privateDetail: "\(error.message)\n\(process.recentStandardError)"
                )))
            }
        }
    }
}
