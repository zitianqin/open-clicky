import Foundation

// The JSON-RPC methods OpenClicky calls on `codex app-server`. None of them needs the
// experimental API opt-in (they, and the job fields `approvalsReviewer`,
// `developerInstructions`, `sandboxPolicy` and `outputSchema`, are all in the stable
// schema generated from 0.167.0), so `initialize` declines it.
enum CodexClientMethod: String, Encodable {
    case initialize
    case initialized
    case threadStart = "thread/start"
    case turnStart = "turn/start"
    case turnInterrupt = "turn/interrupt"
    case modelList = "model/list"
}

// What OpenClicky tells Codex about itself in `initialize`. Codex shows the name as
// the thread's originator and in its user agent.
struct CodexClientIdentity: Sendable, Equatable {
    static let name = "openclicky"
    static let title = "OpenClicky"

    // The app's version, from its bundle.
    let version: String
}

// What `thread/start` sets up for every chat thread.
struct CodexThreadConfiguration: Sendable, Equatable {
    // An empty directory, so the thread picks up no project context.
    let workingDirectoryPath: String
    let baseInstructions: String
    // nil leaves the choice to Codex (its default model).
    let model: String?
}

// What `thread/start` sets up for a background job's thread. One ephemeral thread per
// turn (Revision 1 item 3): nothing is written to Codex's session history, and each
// turn's thread is told the job so far by its own input.
struct CodexJobThreadConfiguration: Sendable, Equatable {
    let jobFolderPath: String
    // Added to Codex's own instructions, which keep describing its tools and sandbox
    // (the job lockdown leaves the permissions and environment sections on).
    let developerInstructions: String
    // nil leaves the choice to Codex (its default model).
    let model: String?
}

// One `turn/start` of a background job. The sandbox and approval policy go on every
// turn: a thread only applies a sandbox a turn names (FINDINGS §9).
struct CodexJobTurnConfiguration: Sendable, Equatable {
    let codexThreadID: String
    let jobFolderPath: String
    // The turn's whole input, as one text item.
    let text: String
}

// Encodes the lines written to `codex app-server`'s stdin: newline-delimited JSON-RPC
// without the `jsonrpc` field.
enum CodexClientLine {
    // The code sent back when declining a request Codex made of us. -32000 is the
    // start of JSON-RPC's implementation-defined server error range; Codex treats any
    // error answer as a refusal (measured: the declined command was marked failed and
    // never ran).
    static let declinedServerRequestErrorCode = -32000

    // A job asks for Codex's experimental API: without it app-server never sends
    // `thread/settings/updated`, the report the job's sandbox is checked by, so every job
    // would fail closed at its first command (measured on 0.167.0, FINDINGS §41). Every
    // job fixture was recorded with it on. The chat needs no report and leaves it off.
    static func initializeRequest(requestID: CodexRequestID, clientIdentity: CodexClientIdentity, lockdownProfile: CodexLockdownProfile) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .initialize,
            params: InitializeParameters(
                clientInfo: ClientInfo(name: CodexClientIdentity.name, title: CodexClientIdentity.title, version: clientIdentity.version),
                capabilities: ClientCapabilities(experimentalApi: lockdownProfile == .job, requestAttestation: false)
            )
        ))
    }

    // Sent once `initialize` is answered; Codex ignores other requests until then.
    static func initializedNotification() -> String {
        encodeAsSingleLine(NotificationLine(method: .initialized))
    }

    static func threadStartRequest(requestID: CodexRequestID, threadConfiguration: CodexThreadConfiguration) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .threadStart,
            params: ThreadStartParameters(
                cwd: threadConfiguration.workingDirectoryPath,
                // The agent can't write anything, and…
                sandbox: "read-only",
                // …is never asked to approve anything: any request it makes anyway is
                // declined and stops the turn (see `CodexTurnTracker`).
                approvalPolicy: "never",
                // Nothing about the conversation (or its screenshots) is written to disk.
                ephemeral: true,
                baseInstructions: threadConfiguration.baseInstructions,
                model: threadConfiguration.model
            )
        ))
    }

    // Each screenshot is preceded by its label so the model can tell screens apart;
    // then the turn's context block, if any, as a text item of its own; the user's words
    // come last. Images travel inline as data URLs, so no temporary files are written.
    // `reasoningEffort` (nil: Codex's choice) is sent with every turn because only the
    // thread's start answer says which model runs, and so which efforts it accepts.
    static func turnStartRequest(requestID: CodexRequestID, threadID: String, turnInput: AgentTurnInput, reasoningEffort: String?) -> String {
        var inputItems: [UserInputItem] = []
        for image in turnInput.images {
            inputItems.append(.text(image.label))
            inputItems.append(.image(dataURL: "data:image/jpeg;base64,\(image.base64EncodedJPEG)"))
        }
        if let turnContext = turnInput.nonEmptyTurnContext {
            inputItems.append(.text(turnContext))
        }
        inputItems.append(.text(turnInput.userText))
        return encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .turnStart,
            params: TurnStartParameters(threadId: threadID, input: inputItems, effort: reasoningEffort)
        ))
    }

    static func jobThreadStartRequest(requestID: CodexRequestID, jobThreadConfiguration: CodexJobThreadConfiguration) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .threadStart,
            params: JobThreadStartParameters(
                cwd: jobThreadConfiguration.jobFolderPath,
                sandbox: CodexJobThreadSettings.sandboxMode,
                approvalPolicy: CodexJobThreadSettings.approvalPolicy,
                approvalsReviewer: CodexJobThreadSettings.approvalsReviewer,
                ephemeral: true,
                developerInstructions: jobThreadConfiguration.developerInstructions,
                model: jobThreadConfiguration.model
            )
        ))
    }

    // The final answer must follow `JobFinalMessageSchema`: the final `agentMessage`'s
    // text is then that JSON (FINDINGS §8, §35). No reasoning effort: a job keeps
    // Codex's own setting (plan O6); low effort is the chat's latency choice.
    static func jobTurnStartRequest(requestID: CodexRequestID, jobTurnConfiguration: CodexJobTurnConfiguration) -> String {
        let jobThreadSettings = CodexJobThreadSettings(jobFolderPath: jobTurnConfiguration.jobFolderPath)
        return encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .turnStart,
            params: JobTurnStartParameters(
                threadId: jobTurnConfiguration.codexThreadID,
                input: [.text(jobTurnConfiguration.text)],
                sandboxPolicy: jobThreadSettings.sandboxPolicy,
                approvalPolicy: CodexJobThreadSettings.approvalPolicy,
                outputSchema: JobFinalMessageSchema.jsonValue
            )
        ))
    }

    static func turnInterruptRequest(requestID: CodexRequestID, threadID: String, codexTurnID: String) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .turnInterrupt,
            params: TurnInterruptParameters(threadId: threadID, turnId: codexTurnID)
        ))
    }

    // Hidden models are included: OpenClicky offers them under "More models".
    static func modelListRequest(requestID: CodexRequestID, cursor: String?) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .modelList,
            params: ModelListParameters(includeHidden: true, cursor: cursor)
        ))
    }

    // `message` says why, for the session's kind (`CodexActivityPolicy.declinedServerRequestMessage`).
    static func declineServerRequest(requestID: CodexRequestID, message: String) -> String {
        encodeAsSingleLine(ErrorResponseLine(
            id: requestID,
            error: ErrorObject(code: declinedServerRequestErrorCode, message: message)
        ))
    }

    private static func encodeAsSingleLine(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        // Base64 is full of "/", which JSONEncoder would otherwise escape as "\/",
        // growing every screenshot for nothing. The encoder never pretty-prints, so the
        // output is a single line (newlines inside strings are escaped).
        encoder.outputFormatting = [.withoutEscapingSlashes]
        do {
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        } catch {
            // JSONEncoder only fails on non-finite floating-point numbers; these lines
            // contain none.
            preconditionFailure("Encoding a Codex app-server line failed: \(error)")
        }
    }

    private struct RequestLine<Parameters: Encodable>: Encodable {
        let id: CodexRequestID
        let method: CodexClientMethod
        let params: Parameters
    }

    private struct NotificationLine: Encodable {
        let method: CodexClientMethod
    }

    private struct ErrorResponseLine: Encodable {
        let id: CodexRequestID
        let error: ErrorObject
    }

    private struct ErrorObject: Encodable {
        let code: Int
        let message: String
    }

    private struct InitializeParameters: Encodable {
        let clientInfo: ClientInfo
        let capabilities: ClientCapabilities
    }

    private struct ClientInfo: Encodable {
        let name: String
        let title: String
        let version: String
    }

    private struct ClientCapabilities: Encodable {
        let experimentalApi: Bool
        let requestAttestation: Bool
    }

    private struct ThreadStartParameters: Encodable {
        let cwd: String
        let sandbox: String
        let approvalPolicy: String
        let ephemeral: Bool
        let baseInstructions: String
        // Omitted from the JSON when nil.
        let model: String?
    }

    private struct JobThreadStartParameters: Encodable {
        let cwd: String
        let sandbox: String
        let approvalPolicy: String
        let approvalsReviewer: String
        let ephemeral: Bool
        let developerInstructions: String
        // Omitted from the JSON when nil.
        let model: String?
    }

    private struct JobTurnStartParameters: Encodable {
        let threadId: String
        let input: [UserInputItem]
        let sandboxPolicy: CodexSandboxPolicy
        let approvalPolicy: String
        let outputSchema: JobJSONValue
    }

    private struct TurnStartParameters: Encodable {
        let threadId: String
        let input: [UserInputItem]
        // Omitted from the JSON when nil.
        let effort: String?
    }

    private enum UserInputItem: Encodable {
        case text(String)
        case image(dataURL: String)

        private enum CodingKeys: String, CodingKey {
            case type
            case text
            case textElements = "text_elements"
            case url
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
                // Rich-text spans for Codex's own UI; plain text has none.
                try container.encode([String](), forKey: .textElements)
            case .image(let dataURL):
                try container.encode("image", forKey: .type)
                try container.encode(dataURL, forKey: .url)
            }
        }
    }

    private struct TurnInterruptParameters: Encodable {
        let threadId: String
        let turnId: String
    }

    private struct ModelListParameters: Encodable {
        let includeHidden: Bool
        // Omitted from the JSON when nil (the first page).
        let cursor: String?
    }
}
