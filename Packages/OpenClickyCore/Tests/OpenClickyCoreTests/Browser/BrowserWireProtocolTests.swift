import Foundation
import Testing
@testable import OpenClickyCore

// The messages between OpenClicky and its extension, held to the names the extension reads.
struct BrowserWireProtocolTests {
    // `BrowserExtension/wire-protocol.json` at the repo root, which the extension reads.
    private struct WireProtocolFile: Decodable {
        let version: Int
        let nativeMessagingHostName: String
        let commands: [String]
        let results: [String]
        let refusals: [String]
        let elementRoles: [String]
        let keys: [String: [String]]
        let limitCeilings: [String: Int]
    }

    // The keys a sample of each type is encoded with, across every case of it.
    private func encodedKeys(of samples: [some Encodable]) throws -> Set<String> {
        try samples.reduce(into: Set<String>()) { encodedKeys, sample in
            guard case .object(let encodedFields) = try JSONDecoder().decode(JobJSONValue.self, from: JSONEncoder().encode(sample)) else {
                Issue.record("not an object")
                return
            }
            encodedKeys.formUnion(encodedFields.keys)
        }
    }

    // The extension reads every key from the file, so Swift can't rename one silently.
    @Test func theExtensionsFileNamesEveryKeyTheSwiftTypesWrite() throws {
        let fileKeys = try wireProtocolFile().keys.mapValues(Set.init)
        let sharedTab = BrowserSharedTab(tabID: 1, address: "https://example.com/", title: "A")
        let link = BrowserPageElement(role: .link, label: "More", address: "https://example.org/")
        let page = BrowserPageContent(title: "T", address: "https://example.com/", text: "x", isTextTruncated: false, elements: [link], isElementListTruncated: false)
        #expect(fileKeys["command"] == (try encodedKeys(of: [
            BrowserExtensionCommand(requestID: 1, blockedSites: [], limits: .standard, body: .listSharedTabs),
            BrowserExtensionCommand(requestID: 2, blockedSites: [], limits: .standard, body: .readPage(tabID: 1, address: "https://example.com/")),
        ])))
        #expect(fileKeys["response"] == (try encodedKeys(of: [
            BrowserExtensionResponse(requestID: 1, outcome: .sharedTabs([sharedTab])),
            BrowserExtensionResponse(requestID: 2, outcome: .page(page)),
            BrowserExtensionResponse(requestID: 3, outcome: .refused(.paused)),
        ])))
        #expect(fileKeys["sharedTab"] == (try encodedKeys(of: [sharedTab])))
        #expect(fileKeys["page"] == (try encodedKeys(of: [page])))
        #expect(fileKeys["element"] == (try encodedKeys(of: [link])))
        #expect(fileKeys["limits"] == (try encodedKeys(of: [BrowserReadLimits.standard])))
        #expect(fileKeys.count == 6)
    }

    private func wireProtocolFile() throws -> WireProtocolFile {
        let fileURL = BrowserExtensionFolder.fileURL("wire-protocol.json")
        return try JSONDecoder().decode(WireProtocolFile.self, from: Data(contentsOf: fileURL))
    }

    // The extension imports wire-protocol.js, generated from the JSON (a service worker
    // can't import JSON, FINDINGS §40); nothing but this test and the extension's own runs
    // that check, so `swift test` (which every release runs) holds them equal too. The
    // module is its generator's comment lines, then `export default <JSON>;`.
    @Test func theExtensionsGeneratedModuleHoldsTheSameJSON() throws {
        let moduleText = try String(contentsOf: BrowserExtensionFolder.fileURL("wire-protocol.js"), encoding: .utf8)
        let exportPrefix = "export default "
        let codeLines = moduleText.split(separator: "\n", omittingEmptySubsequences: false).drop { $0.hasPrefix("//") }
        let code = codeLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(code.hasPrefix(exportPrefix) && code.hasSuffix(";"))
        let moduleJSONText = code.dropFirst(exportPrefix.count).dropLast()
        let moduleValue = try JSONSerialization.jsonObject(with: Data(moduleJSONText.utf8)) as? NSDictionary
        let fileValue = try JSONSerialization.jsonObject(with: Data(contentsOf: BrowserExtensionFolder.fileURL("wire-protocol.json"))) as? NSDictionary
        #expect(moduleValue != nil)
        #expect(moduleValue == fileValue)
    }

    // The extension clamps every limit to the file's ceiling, so the limits OpenClicky sends
    // must sit within them, or the extension would quietly read less than asked.
    @Test func theStandardLimitsSitWithinTheExtensionsCeilings() throws {
        let limitCeilings = try wireProtocolFile().limitCeilings
        let standardLimits = try JSONDecoder().decode([String: Int].self, from: JSONEncoder().encode(BrowserReadLimits.standard))
        #expect(Set(limitCeilings.keys) == Set(standardLimits.keys))
        for (limitKey, standardLimit) in standardLimits {
            #expect(standardLimit <= limitCeilings[limitKey] ?? -1, "\(limitKey)")
        }
    }

    @Test func theExtensionsFileNamesWhatTheSwiftTypesDo() throws {
        let wireProtocolFile = try wireProtocolFile()
        #expect(wireProtocolFile.version == BrowserWireProtocol.version)
        #expect(wireProtocolFile.nativeMessagingHostName == BrowserWireProtocol.nativeMessagingHostName)
        #expect(Set(wireProtocolFile.commands) == Set(BrowserCommandName.allCases.map(\.rawValue)))
        #expect(Set(wireProtocolFile.results) == Set(BrowserResultName.allCases.map(\.rawValue)))
        #expect(Set(wireProtocolFile.refusals) == Set(BrowserCommandRefusal.allCases.map(\.rawValue)))
        #expect(Set(wireProtocolFile.elementRoles) == Set(BrowserPageElementRole.allCases.map(\.rawValue)))
        // Each list is written once, so a duplicate would be a typo.
        for names in [wireProtocolFile.commands, wireProtocolFile.results, wireProtocolFile.refusals, wireProtocolFile.elementRoles] {
            #expect(Set(names).count == names.count)
        }
    }

    // The native-messaging name rule: lowercase letters, digits, `_` and `.`, no dot at
    // either end and no two dots together.
    @Test func theHostNameFollowsTheNativeMessagingNameRule() {
        let hostName = BrowserWireProtocol.nativeMessagingHostName
        #expect(hostName.allSatisfy { "abcdefghijklmnopqrstuvwxyz0123456789_.".contains($0) })
        #expect(!hostName.hasPrefix(".") && !hostName.hasSuffix(".") && !hostName.contains(".."))
    }

    private static let blockedSites = [try! BrowserSitePattern(validating: "example.org")]

    @Test(arguments: [
        BrowserExtensionCommand.Body.listSharedTabs,
        .readPage(tabID: 42, address: "https://example.com/a"),
    ])
    func aCommandRoundTripsWithItsVersionListAndLimits(body: BrowserExtensionCommand.Body) throws {
        let command = BrowserExtensionCommand(requestID: 7, blockedSites: Self.blockedSites, limits: .standard, body: body)
        let encodedCommand = try JSONEncoder().encode(command)
        #expect(try JSONDecoder().decode(BrowserExtensionCommand.self, from: encodedCommand) == command)
        let encodedFields = try JSONDecoder().decode(JobJSONValue.self, from: encodedCommand)
        #expect(encodedFields["version"] == .integer(Int64(BrowserWireProtocol.version)))
        #expect(encodedFields["command"] == .string(body.commandName.rawValue))
        #expect(encodedFields["blockedSites"] == .array([.string("example.org")]))
        #expect(encodedFields["limits"]?["maximumPageTextUnicodeScalarCount"] == .integer(20_000))
    }

    @Test func theReadPageCommandIsWrittenTheWayTheExtensionReadsIt() throws {
        let command = BrowserExtensionCommand(requestID: 7, blockedSites: [], limits: .standard, body: .readPage(tabID: 42, address: "https://example.com/"))
        let encodedFields = try JSONDecoder().decode(JobJSONValue.self, from: JSONEncoder().encode(command))
        #expect(encodedFields["id"] == .integer(7))
        #expect(encodedFields["tab"] == .integer(42))
        #expect(encodedFields["url"] == .string("https://example.com/"))
    }

    @Test func responsesAsTheExtensionWritesThemAreRead() throws {
        let sharedTabsJSON = #"{"version":1,"id":3,"result":"shared_tabs","tabs":[{"tab":42,"url":"https://example.com/","title":"Example"}]}"#
        #expect(try JSONDecoder().decode(BrowserExtensionResponse.self, from: Data(sharedTabsJSON.utf8))
            == BrowserExtensionResponse(requestID: 3, outcome: .sharedTabs([BrowserSharedTab(tabID: 42, address: "https://example.com/", title: "Example")])))
        let pageJSON = #"{"version":1,"id":4,"result":"page","page":{"title":"T","url":"https://example.com/","text":"Hello","isTextTruncated":false,"elements":[{"role":"link","label":"More","url":"https://example.org/"},{"role":"heading","label":"Top"}],"isElementListTruncated":false}}"#
        let pageResponse = try JSONDecoder().decode(BrowserExtensionResponse.self, from: Data(pageJSON.utf8))
        guard case .page(let pageContent) = pageResponse.outcome else {
            Issue.record("not a page")
            return
        }
        #expect(pageContent.elements == [
            BrowserPageElement(role: .link, label: "More", address: "https://example.org/"),
            BrowserPageElement(role: .heading, label: "Top", address: nil),
        ])
        let refusedJSON = #"{"version":1,"id":5,"result":"refused","refusal":"tab_changed"}"#
        #expect(try JSONDecoder().decode(BrowserExtensionResponse.self, from: Data(refusedJSON.utf8)).outcome == .refused(.tabChanged))
    }

    @Test(arguments: [
        BrowserExtensionResponse.Outcome.sharedTabs([BrowserSharedTab(tabID: 1, address: "https://example.com/", title: "A")]),
        .page(BrowserPageContent(title: "T", address: "https://example.com/", text: "x", isTextTruncated: true, elements: [], isElementListTruncated: false)),
        .refused(.paused),
    ])
    func aResponseRoundTrips(outcome: BrowserExtensionResponse.Outcome) throws {
        let response = BrowserExtensionResponse(requestID: 9, outcome: outcome)
        #expect(try JSONDecoder().decode(BrowserExtensionResponse.self, from: JSONEncoder().encode(response)) == response)
    }

    // Another version is reported as a mismatch, even when the rest wouldn't decode.
    @Test func aMessageOfAnotherVersionIsAMismatch() {
        let futureResponse = #"{"version":2,"id":1,"result":"something_new"}"#
        #expect(throws: BrowserWireProtocolVersionMismatch(receivedVersion: 2)) {
            try JSONDecoder().decode(BrowserExtensionResponse.self, from: Data(futureResponse.utf8))
        }
        let futureCommand = #"{"version":2,"id":1,"command":"something_new"}"#
        #expect(throws: BrowserWireProtocolVersionMismatch(receivedVersion: 2)) {
            try JSONDecoder().decode(BrowserExtensionCommand.self, from: Data(futureCommand.utf8))
        }
    }

    @Test func unknownResultsRefusalsAndRolesDontDecode() {
        for responseJSON in [
            #"{"version":1,"id":1,"result":"screenshot"}"#,
            #"{"version":1,"id":1,"result":"refused","refusal":"because"}"#,
            #"{"version":1,"id":1,"result":"page","page":{"title":"","url":"https://example.com/","text":"","isTextTruncated":false,"elements":[{"role":"image","label":"x"}],"isElementListTruncated":false}}"#,
        ] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(BrowserExtensionResponse.self, from: Data(responseJSON.utf8)) }
        }
    }

    // Swift cuts again whatever the extension sent.
    @Test func aPageIsCutToTheLimitsOnReceipt() {
        let limits = BrowserReadLimits(
            maximumSharedTabCount: 1, maximumTitleUnicodeScalarCount: 3, maximumAddressUTF8ByteCount: 30,
            maximumPageTextUnicodeScalarCount: 5, maximumListedElementCount: 1, maximumElementLabelUnicodeScalarCount: 2)
        let page = BrowserPageContent(
            title: "Title", address: "https://example.com/",
            // "e" plus a combining acute is one character of two scalars, never split.
            text: "abcde\u{0301}f", isTextTruncated: false,
            elements: [
                BrowserPageElement(role: .link, label: "Long", address: "https://example.com/" + String(repeating: "p", count: 40)),
                BrowserPageElement(role: .button, label: "Second", address: nil),
            ],
            isElementListTruncated: false)
        let boundedResponse = BrowserExtensionResponse(requestID: 1, outcome: .page(page)).boundedBy(limits)
        #expect(boundedResponse.outcome == .page(BrowserPageContent(
            title: "Tit", address: "https://example.com/", text: "abcd", isTextTruncated: true,
            elements: [BrowserPageElement(role: .link, label: "Lo", address: nil)], isElementListTruncated: true)))

        let longAddressPage = BrowserPageContent(title: "", address: "https://example.com/" + String(repeating: "p", count: 40), text: "", isTextTruncated: false, elements: [], isElementListTruncated: false)
        #expect(BrowserExtensionResponse(requestID: 1, outcome: .page(longAddressPage)).boundedBy(limits).outcome == .refused(.tabChanged))

        let sharedTabs = [
            BrowserSharedTab(tabID: 1, address: "https://example.com/" + String(repeating: "p", count: 40), title: "Long"),
            BrowserSharedTab(tabID: 2, address: "https://example.com/", title: "Fourth"),
            BrowserSharedTab(tabID: 3, address: "https://example.org/", title: "Over"),
        ]
        #expect(BrowserExtensionResponse(requestID: 1, outcome: .sharedTabs(sharedTabs)).boundedBy(limits).outcome
            == .sharedTabs([BrowserSharedTab(tabID: 2, address: "https://example.com/", title: "Fou")]))
    }
}
