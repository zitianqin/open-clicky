import Foundation

// Why a tool call's arguments were refused, before any framework was called. The text is
// the tool's error result, written for the model so it can correct the call.
public struct MCPToolInputError: Error, Hashable, Sendable, CustomStringConvertible {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

// Reads one call's arguments by name, remembering which it read, so any argument the
// tool doesn't take can be refused afterwards. Used by `MacToolInput` and
// `BrowserToolInput`, whose tools the same helper serves.
final class MCPToolArgumentReader {
    private let arguments: [String: JobJSONValue]
    private var readArgumentNames: Set<String> = []

    init(arguments: [String: JobJSONValue]) {
        self.arguments = arguments
    }

    func optionalString(_ argumentName: String) throws(MCPToolInputError) -> String? {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            return nil
        case .string(let stringValue):
            return stringValue
        default:
            throw MCPToolInputError("\(argumentName) must be a string")
        }
    }

    func requiredString(_ argumentName: String) throws(MCPToolInputError) -> String {
        guard let stringValue = try optionalString(argumentName) else {
            throw MCPToolInputError("\(argumentName) is required")
        }
        return stringValue
    }

    // Trimmed; nil when absent, refused when present but empty or longer than the cap.
    func optionalText(_ argumentName: String, maximumCharacterCount: Int) throws(MCPToolInputError) -> String? {
        guard let stringValue = try optionalString(argumentName) else { return nil }
        let trimmedText = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { throw MCPToolInputError("\(argumentName) is empty") }
        guard trimmedText.count <= maximumCharacterCount else {
            throw MCPToolInputError("\(argumentName) is longer than \(maximumCharacterCount) characters")
        }
        // NUL can't be stored by the frameworks' C layers and has no use in any field here.
        guard !trimmedText.unicodeScalars.contains("\u{0}") else {
            throw MCPToolInputError("\(argumentName) contains a NUL character")
        }
        return trimmedText
    }

    func requiredText(_ argumentName: String, maximumCharacterCount: Int) throws(MCPToolInputError) -> String {
        guard let text = try optionalText(argumentName, maximumCharacterCount: maximumCharacterCount) else {
            throw MCPToolInputError("\(argumentName) is required")
        }
        return text
    }

    func optionalBool(_ argumentName: String) throws(MCPToolInputError) -> Bool? {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            return nil
        case .bool(let boolValue):
            return boolValue
        default:
            throw MCPToolInputError("\(argumentName) must be true or false")
        }
    }

    // A whole number within `allowedRange`; a fraction, a string or a number outside it is refused.
    func requiredInteger(_ argumentName: String, allowedRange: ClosedRange<Int64>) throws(MCPToolInputError) -> Int64 {
        readArgumentNames.insert(argumentName)
        switch arguments[argumentName] {
        case nil, .null:
            throw MCPToolInputError("\(argumentName) is required")
        case .integer(let integerValue) where allowedRange.contains(integerValue):
            return integerValue
        default:
            throw MCPToolInputError("\(argumentName) must be a whole number from \(allowedRange.lowerBound) to \(allowedRange.upperBound)")
        }
    }

    func refuseUnreadArguments() throws(MCPToolInputError) {
        let unknownArgumentNames = Set(arguments.keys).subtracting(readArgumentNames).sorted()
        guard unknownArgumentNames.isEmpty else {
            throw MCPToolInputError("unknown argument\(unknownArgumentNames.count == 1 ? "" : "s"): \(unknownArgumentNames.joined(separator: ", "))")
        }
    }
}
