import Foundation

// One line of `claude -p --output-format stream-json --verbose --include-partial-messages`
// output, reduced to what OpenClicky acts on. Everything else (assistant snapshots,
// message_start/stop, rate-limit notices, status updates) decodes as `unknown` and is
// ignored, so new event types in later CLI versions don't break parsing.
//
// Recorded examples live in Tests/OpenClickyCoreTests/Fixtures.
enum ClaudeStreamEvent: Sendable, Equatable {
    // `{"type":"system","subtype":"init",…}`: emitted at the start of every turn.
    case systemInitialization(ClaudeSystemInitialization)
    // `{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":…}}}`
    case textDelta(String)
    // `{"type":"result",…}`: the one terminal event of every turn, interrupted ones included.
    case result(ClaudeTurnResult)
    // `{"type":"control_response","response":{…}}`: the answer to one of our control requests.
    case controlResponse(ClaudeControlResponse)
    // Any other event. `description` names it for logs, for example "system/status".
    case unknown(description: String)

    static func decode(line: String) throws -> ClaudeStreamEvent {
        try JSONDecoder().decode(ClaudeStreamEvent.self, from: Data(line.utf8))
    }
}

struct ClaudeSystemInitialization: Sendable, Equatable, Decodable {
    // The resolved model id for this turn, for example "claude-haiku-5-5".
    let model: String
    let claudeCodeVersion: String
    // Documented as optional; feature-detect with these rather than comparing versions.
    let capabilities: Set<ClaudeCodeCapability>

    private enum CodingKeys: String, CodingKey {
        case model
        case claudeCodeVersion = "claude_code_version"
        case capabilities
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        model = try container.decode(String.self, forKey: .model)
        claudeCodeVersion = try container.decode(String.self, forKey: .claudeCodeVersion)
        let rawCapabilities = try container.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        capabilities = Set(rawCapabilities.map(ClaudeCodeCapability.init(rawValue:)))
    }
}

// A feature flag from the `capabilities` array of `system/init`. Only the interrupt
// family is named; everything else is kept verbatim.
enum ClaudeCodeCapability: Sendable, Hashable {
    case interruptReceipt
    case interruptCancelQueued
    case interruptSendNow
    case interruptRequeueTaken
    case unrecognized(String)

    init(rawValue: String) {
        switch rawValue {
        case "interrupt_receipt_v1":
            self = .interruptReceipt
        case "interrupt_cancel_queued_v1":
            self = .interruptCancelQueued
        case "interrupt_send_now_v1":
            self = .interruptSendNow
        case "interrupt_requeue_taken_v1":
            self = .interruptRequeueTaken
        default:
            self = .unrecognized(rawValue)
        }
    }
}

struct ClaudeTurnResult: Sendable, Equatable, Decodable {
    // For example "success" or "error_during_execution"; informational only. `isError`
    // is what decides success, because an API error (such as an unknown model) arrives
    // as subtype "success" with `is_error` true.
    let subtype: String
    let isError: Bool
    // The full answer text on success, or the error message for API errors; absent
    // for interrupted turns.
    let resultText: String?
    let errorMessages: [String]

    private enum CodingKeys: String, CodingKey {
        case subtype
        case isError = "is_error"
        case resultText = "result"
        case errorMessages = "errors"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        subtype = try container.decode(String.self, forKey: .subtype)
        isError = try container.decode(Bool.self, forKey: .isError)
        resultText = try container.decodeIfPresent(String.self, forKey: .resultText)
        errorMessages = try container.decodeIfPresent([String].self, forKey: .errorMessages) ?? []
    }
}

struct ClaudeControlResponse: Sendable, Equatable, Decodable {
    enum Outcome: Sendable, Equatable {
        case success(ClaudeControlResponsePayload)
        case failure(message: String)
    }

    let requestID: String
    let outcome: Outcome

    private enum CodingKeys: String, CodingKey {
        case subtype
        case requestID = "request_id"
        case payload = "response"
        case errorMessage = "error"
    }

    private enum Subtype: String, Decodable {
        case success
        case error
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try container.decode(String.self, forKey: .requestID)
        let rawSubtype = try container.decode(String.self, forKey: .subtype)
        switch Subtype(rawValue: rawSubtype) {
        case .success:
            outcome = .success(try container.decodeIfPresent(ClaudeControlResponsePayload.self, forKey: .payload) ?? ClaudeControlResponsePayload(models: nil))
        case .error:
            outcome = .failure(message: try container.decodeIfPresent(String.self, forKey: .errorMessage) ?? "Claude Code rejected the request")
        case nil:
            outcome = .failure(message: "Unrecognised control response subtype \"\(rawSubtype)\"")
        }
    }
}

// The parts of a successful control response OpenClicky reads. Only `initialize`
// answers carry `models`. The same answer also carries an `account` object (email,
// organisation); it is deliberately not modelled, so it is never decoded, stored or logged.
struct ClaudeControlResponsePayload: Sendable, Equatable, Decodable {
    let models: [ClaudeCodeModelOption]?
}

// A model the installed Claude Code offers, as listed by its `initialize` answer.
public struct ClaudeCodeModelOption: Sendable, Equatable, Hashable, Decodable {
    // What to pass to `--model`, for example "sonnet" or "claude-sonnet-4-6".
    public let value: String
    public let displayName: String
    let description: String
    // The CLI marks older and pinned models as overflow; its own picker tucks them
    // away, and OpenClicky lists them under "More models".
    public let isOverflowModel: Bool

    // The `value` the handshake lists for the CLI's own default model ("Default
    // (recommended)"), Claude Code's documented `default` model alias. It is the model
    // the CLI runs when no `--model` is passed.
    static let commandLineDefaultModelValue = "default"

    public var isCommandLineDefault: Bool {
        value == Self.commandLineDefaultModelValue
    }

    private enum CodingKeys: String, CodingKey {
        case value
        case displayName
        case description
        case isOverflowModel = "overflow"
    }

    init(value: String, displayName: String, description: String, isOverflowModel: Bool) {
        self.value = value
        self.displayName = displayName
        self.description = description
        self.isOverflowModel = isOverflowModel
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decode(String.self, forKey: .value)
        displayName = try container.decode(String.self, forKey: .displayName)
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        isOverflowModel = try container.decodeIfPresent(Bool.self, forKey: .isOverflowModel) ?? false
    }
}

extension ClaudeStreamEvent: Decodable {
    private enum TopLevelCodingKeys: String, CodingKey {
        case type
        case subtype
        case event
        case response
    }

    private enum TopLevelEventType: String {
        case system
        case streamEvent = "stream_event"
        case result
        case controlResponse = "control_response"
    }

    private enum SystemEventSubtype: String {
        case initialization = "init"
    }

    // The `event` object of a `stream_event`: a raw Anthropic Messages streaming event.
    private struct PartialMessageEvent: Decodable {
        let type: String
        let delta: ContentDelta?

        // `message_delta` events carry a delta without a `type`, so it is optional.
        struct ContentDelta: Decodable {
            let type: String?
            let text: String?
        }
    }

    private enum PartialMessageEventType: String {
        case contentBlockDelta = "content_block_delta"
    }

    private enum ContentDeltaType: String {
        case textDelta = "text_delta"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: TopLevelCodingKeys.self)
        let rawEventType = try container.decode(String.self, forKey: .type)
        switch TopLevelEventType(rawValue: rawEventType) {
        case .system:
            let rawSubtype = try container.decodeIfPresent(String.self, forKey: .subtype) ?? ""
            if SystemEventSubtype(rawValue: rawSubtype) == .initialization {
                self = .systemInitialization(try ClaudeSystemInitialization(from: decoder))
            } else {
                self = .unknown(description: "system/\(rawSubtype)")
            }
        case .streamEvent:
            let partialMessageEvent = try container.decode(PartialMessageEvent.self, forKey: .event)
            if PartialMessageEventType(rawValue: partialMessageEvent.type) == .contentBlockDelta,
               let contentDelta = partialMessageEvent.delta,
               contentDelta.type.flatMap(ContentDeltaType.init(rawValue:)) == .textDelta,
               let deltaText = contentDelta.text {
                self = .textDelta(deltaText)
            } else {
                let deltaType = partialMessageEvent.delta?.type.map { "/\($0)" } ?? ""
                self = .unknown(description: "stream_event/\(partialMessageEvent.type)\(deltaType)")
            }
        case .result:
            self = .result(try ClaudeTurnResult(from: decoder))
        case .controlResponse:
            self = .controlResponse(try container.decode(ClaudeControlResponse.self, forKey: .response))
        case nil:
            self = .unknown(description: rawEventType)
        }
    }
}
