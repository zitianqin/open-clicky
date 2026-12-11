import Foundation
import Testing
@testable import OpenClickyCore

// Each browser tool's input validation, and its schema agreeing with it.
struct BrowserToolInputTests {
    private func refusal(_ toolName: BrowserToolName, _ arguments: [String: JobJSONValue]) -> String? {
        do {
            _ = try BrowserToolInput.call(for: toolName, arguments: arguments)
            return nil
        } catch {
            return error.description
        }
    }

    private let validReadArguments: [String: JobJSONValue] = [
        "browser": .integer(1), "tab": .integer(42), "url": .string("https://example.com/a#b"), "title": .string(" Inbox\\u{200E} "),
    ]

    @Test func readsAReadPageCallKeepingTheAddressExactly() throws {
        var arguments = validReadArguments
        arguments["url"] = .string(" https://example.com/a#b")
        let toolCall = try BrowserToolInput.call(for: .readPage, arguments: arguments)
        #expect(toolCall.request == .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 42), address: " https://example.com/a#b"))
        // The title is kept exactly too: it is compared with the listing.
        #expect(toolCall.listedTitle == " Inbox\\u{200E} ")
        #expect(try BrowserToolInput.call(for: .listSharedTabs, arguments: [:]) == BrowserToolCall(request: .listSharedTabs, listedTitle: nil))
        var untitledArguments = validReadArguments
        untitledArguments["title"] = .string("")
        #expect(try BrowserToolInput.call(for: .readPage, arguments: untitledArguments).listedTitle == "")
    }

    @Test(arguments: [
        ("browser", JobJSONValue.integer(0)),
        ("browser", .integer(Int64(Int32.max) + 1)),
        ("browser", .string("1")),
        ("browser", .floatingPoint(1.5)),
        ("tab", .integer(-1)),
        ("tab", .bool(true)),
        ("url", .string("")),
        ("url", .string("https://example.com/\u{0}")),
        ("url", .string("https://example.com/" + String(repeating: "a", count: BrowserReadLimits.standard.maximumAddressUTF8ByteCount))),
        ("url", .integer(1)),
        ("title", .integer(1)),
        ("title", .string("a\u{0}")),
        ("title", .string(String(repeating: "a", count: BrowserToolInput.maximumListedTitleCharacterCount + 1))),
    ])
    func refusesAnArgumentOfTheWrongTypeOrRange(argumentName: String, value: JobJSONValue) {
        var arguments = validReadArguments
        arguments[argumentName] = value
        #expect(refusal(.readPage, arguments) != nil)
    }

    // Every argument a schema lists is accepted, and leaving out each required one is refused.
    @Test(arguments: BrowserToolName.allCases)
    func everySchemaAgreesWithTheValidation(toolName: BrowserToolName) throws {
        let inputSchema = BrowserToolCatalog.definition(of: toolName).inputSchema
        guard case .object(let propertySchemas) = inputSchema["properties"] else {
            Issue.record("no properties")
            return
        }
        let everyArgument = try propertySchemas.keys.reduce(into: [String: JobJSONValue]()) { arguments, argumentName in
            arguments[argumentName] = try #require(validReadArguments[argumentName], "no test value for \(argumentName)")
        }
        #expect(refusal(toolName, everyArgument) == nil)
        for requiredArgument in inputSchema["required"]?.arrayValue ?? [] {
            let requiredName = try #require(requiredArgument.stringValue)
            var argumentsWithoutIt = everyArgument
            argumentsWithoutIt[requiredName] = nil
            #expect(refusal(toolName, argumentsWithoutIt) == "\(requiredName) is required")
        }
    }

    @Test(arguments: BrowserToolName.allCases)
    func everyToolRefusesUnknownArgumentsAndSaysItsReadOnlyAndWhoWroteThePage(toolName: BrowserToolName) {
        let definition = BrowserToolCatalog.definition(of: toolName)
        #expect(refusal(toolName, ["unexpected": .bool(true)]) != nil)
        #expect(definition.inputSchema["additionalProperties"] == .bool(false))
        #expect(definition.isReadOnly)
        #expect(definition.description.hasSuffix(BrowserToolCatalog.pageNotice))
        #expect(definition.name == toolName.rawValue)
    }

    // The browser tools are served by the same helper as the Mac apps tools, so no name may clash.
    @Test func browserToolNamesDontClashWithMacToolNames() {
        #expect(Set(BrowserToolName.allCases.map(\.rawValue)).isDisjoint(with: MacToolName.allCases.map(\.rawValue)))
    }
}
