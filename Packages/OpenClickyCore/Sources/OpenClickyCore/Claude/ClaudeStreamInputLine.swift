import Foundation

// The control requests OpenClicky sends on Claude Code's stdin.
enum ClaudeControlRequestSubtype: String, Encodable {
    // Handshake; the answer lists the models this CLI and account can use.
    case initialize
    // Stops the running turn; the turn still ends with its own `result`.
    case interrupt
}

// Encodes the lines written to `claude -p --input-format stream-json`.
enum ClaudeStreamInputLine {
    // `{"type":"user","message":{"role":"user","content":[…]}}`. Each screenshot is
    // preceded by its label so the model can tell screens apart; then the turn's context
    // block, if any, as a text block of its own; the user's words come last.
    static func userMessage(for turnInput: AgentTurnInput) -> String {
        var contentBlocks: [UserMessageContentBlock] = []
        for image in turnInput.images {
            contentBlocks.append(.text(image.label))
            contentBlocks.append(.jpegImage(base64EncodedJPEG: image.base64EncodedJPEG))
        }
        if let turnContext = turnInput.nonEmptyTurnContext {
            contentBlocks.append(.text(turnContext))
        }
        contentBlocks.append(.text(turnInput.userText))
        return encodeAsSingleLine(UserMessageLine(message: UserMessage(content: contentBlocks)))
    }

    // `{"type":"control_request","request_id":…,"request":{"subtype":…}}`
    static func controlRequest(requestID: String, subtype: ClaudeControlRequestSubtype) -> String {
        encodeAsSingleLine(ControlRequestLine(requestID: requestID, request: ControlRequest(subtype: subtype)))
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
            // contain nothing but strings.
            preconditionFailure("Encoding a stream-json input line failed: \(error)")
        }
    }

    private struct UserMessageLine: Encodable {
        let type = "user"
        let message: UserMessage
    }

    private struct UserMessage: Encodable {
        let role = "user"
        let content: [UserMessageContentBlock]
    }

    private enum UserMessageContentBlock: Encodable {
        case text(String)
        case jpegImage(base64EncodedJPEG: String)

        private enum CodingKeys: String, CodingKey {
            case type
            case text
            case source
        }

        private struct Base64ImageSource: Encodable {
            let type = "base64"
            let mediaType = "image/jpeg"
            let data: String

            private enum CodingKeys: String, CodingKey {
                case type
                case mediaType = "media_type"
                case data
            }
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
            case .jpegImage(let base64EncodedJPEG):
                try container.encode("image", forKey: .type)
                try container.encode(Base64ImageSource(data: base64EncodedJPEG), forKey: .source)
            }
        }
    }

    private struct ControlRequestLine: Encodable {
        let type = "control_request"
        let requestID: String
        let request: ControlRequest

        private enum CodingKeys: String, CodingKey {
            case type
            case requestID = "request_id"
            case request
        }
    }

    private struct ControlRequest: Encodable {
        let subtype: ClaudeControlRequestSubtype
    }
}
