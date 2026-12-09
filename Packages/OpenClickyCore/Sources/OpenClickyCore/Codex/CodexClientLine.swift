import Foundation

// The JSON-RPC methods OpenClicky calls on `codex app-server`. None of them needs the
// experimental API opt-in (they are all in the stable schema generated from 0.167.0),
// so `initialize` declines it.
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

// What `thread/start` sets up for every OpenClicky thread.
struct CodexThreadConfiguration: Sendable, Equatable {
    // An empty directory, so the thread picks up no project context.
    let workingDirectoryPath: String
    let baseInstructions: String
    // nil leaves the choice to Codex (its default model).
    let model: String?
    // nil leaves the effort to Codex (the user's config, or the model's default).
    let reasoningEffort: String?
}

// Encodes the lines written to `codex app-server`'s stdin: newline-delimited JSON-RPC
// without the `jsonrpc` field.
enum CodexClientLine {
    // The code sent back when declining a request Codex made of us. -32000 is the
    // start of JSON-RPC's implementation-defined server error range; Codex treats any
    // error answer as a refusal (measured: the declined command was marked failed and
    // never ran).
    static let declinedServerRequestErrorCode = -32000
    static let declinedServerRequestMessage = "OpenClicky doesn't let Codex run commands, use tools or ask for approvals."

    static func initializeRequest(requestID: CodexRequestID, clientIdentity: CodexClientIdentity) -> String {
        encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .initialize,
            params: InitializeParameters(
                clientInfo: ClientInfo(name: CodexClientIdentity.name, title: CodexClientIdentity.title, version: clientIdentity.version),
                capabilities: ClientCapabilities(experimentalApi: false, requestAttestation: false)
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
                config: threadConfiguration.reasoningEffort.map(ThreadConfigOverrides.init(modelReasoningEffort:)),
                model: threadConfiguration.model
            )
        ))
    }

    // Each screenshot is preceded by its label so the model can tell screens apart;
    // the user's words come last. Images travel inline as data URLs, so no temporary
    // files are written.
    static func turnStartRequest(requestID: CodexRequestID, threadID: String, turnInput: AgentTurnInput) -> String {
        var inputItems: [UserInputItem] = []
        for image in turnInput.images {
            inputItems.append(.text(image.label))
            inputItems.append(.image(dataURL: "data:image/jpeg;base64,\(image.base64EncodedJPEG)"))
        }
        inputItems.append(.text(turnInput.userText))
        return encodeAsSingleLine(RequestLine(
            id: requestID,
            method: .turnStart,
            params: TurnStartParameters(threadId: threadID, input: inputItems)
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

    static func declineServerRequest(requestID: CodexRequestID) -> String {
        encodeAsSingleLine(ErrorResponseLine(
            id: requestID,
            error: ErrorObject(code: declinedServerRequestErrorCode, message: declinedServerRequestMessage)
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
        // Each is omitted from the JSON when nil.
        let config: ThreadConfigOverrides?
        let model: String?
    }

    private struct ThreadConfigOverrides: Encodable {
        let modelReasoningEffort: String

        private enum CodingKeys: String, CodingKey {
            case modelReasoningEffort = "model_reasoning_effort"
        }
    }

    private struct TurnStartParameters: Encodable {
        let threadId: String
        let input: [UserInputItem]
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
