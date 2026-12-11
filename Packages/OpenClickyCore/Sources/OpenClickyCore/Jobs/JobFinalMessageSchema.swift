import Foundation

// The JSON Schema of a turn's final message (Claude's `--json-schema`): exactly
// `JobFinalMessage`'s fields, all required, nothing else. The descriptions tell the model
// what each is for.
enum JobFinalMessageSchema {
    static let json: String = {
        let stringType = "string"
        let finalMessageSchema: [String: Any] = [
            "type": "object",
            "properties": [
                "spokenSummary": [
                    "type": stringType,
                    "description": "One or two plain sentences for OpenClicky to read aloud: what you did or found.",
                ],
                "details": [
                    "type": stringType,
                    "description": "Everything the user should know: results, assumptions, anything left undone.",
                ],
                "outputFiles": [
                    "type": "array",
                    "items": ["type": stringType],
                    "description": "The files you wrote for the user, as paths relative to the job folder.",
                ],
            ],
            "required": ["spokenSummary", "details", "outputFiles"],
            "additionalProperties": false,
        ]
        do {
            let schemaData = try JSONSerialization.data(withJSONObject: finalMessageSchema, options: [.sortedKeys, .withoutEscapingSlashes])
            return String(decoding: schemaData, as: UTF8.self)
        } catch {
            // The dictionary above holds only strings, arrays and booleans.
            preconditionFailure("Encoding the final message schema failed: \(error)")
        }
    }()

    // The same schema as a JSON value, for an agent that takes it inside a request
    // (Codex's `outputSchema` on `turn/start`).
    static let jsonValue: JobJSONValue = {
        do {
            return try JSONDecoder().decode(JobJSONValue.self, from: Data(json.utf8))
        } catch {
            // `json` is encoded from a dictionary just above.
            preconditionFailure("Decoding the final message schema failed: \(error)")
        }
    }()
}
