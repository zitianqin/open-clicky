import Foundation
import Testing
@testable import OpenClickyCore

// The browser group inside the Mac apps toolbox, over a fake broker: which tools a turn
// gets, results shaped for the model (invisible scalars written out, the page notice on
// every result) and a read held to a tab this turn's listing gave.
struct BrowserToolboxTests {
    private actor FakeBrowser: BrowserToolCalling {
        private(set) var requests: [BrowserToolRequest] = []
        var outcomesByToolName: [BrowserToolName: BrowserBrokerToolResult.Outcome] = [:]

        func setOutcome(_ outcome: BrowserBrokerToolResult.Outcome, for toolName: BrowserToolName) {
            outcomesByToolName[toolName] = outcome
        }

        func call(_ request: BrowserToolRequest) async -> BrowserBrokerToolResult.Outcome {
            requests.append(request)
            switch request {
            case .listSharedTabs: return outcomesByToolName[.listSharedTabs] ?? .sharedTabs([])
            case .readPage: return outcomesByToolName[.readPage] ?? .refused(.browserDidNotAnswer)
            }
        }
    }

    private static let sharedTab = BrowserBrokerSharedTab(browserConnectionNumber: 2, tabID: 7, address: "https://mail.example.com/inbox", title: "Inbox\u{202E}moc.live")
    private static let shownTitle = #"Inbox\u{202E}moc.live"#

    private func makeToolbox(browser: FakeBrowser, enabledGroups: Set<MacToolGroup> = [.browserRead]) throws -> MacToolbox {
        var backends = MacToolBackends(contacts: FakeContactsAccess())
        backends.browser = browser
        return try MacToolbox(enabledGroups: enabledGroups, backends: backends, jobFolderURL: URL(filePath: "/nonexistent"), timeZone: .gmt)
    }

    private func call(_ toolbox: MacToolbox, _ toolName: BrowserToolName, _ arguments: [String: JobJSONValue] = [:]) async throws -> (value: JobJSONValue?, text: String, isError: Bool) {
        let callResult = try #require(await toolbox.callTool(named: toolName.rawValue, arguments: arguments))
        return (try? decodedJSON(callResult.text), callResult.text, callResult.isError)
    }

    private var readArguments: [String: JobJSONValue] {
        ["browser": .integer(2), "tab": .integer(7), "url": .string(Self.sharedTab.address), "title": .string(Self.shownTitle)]
    }

    @Test func offersTheBrowserToolsOnlyWithTheGroup() throws {
        let browser = FakeBrowser()
        #expect(try makeToolbox(browser: browser, enabledGroups: [.contacts]).toolDefinitions.map(\.name) == ["contacts_search"])
        #expect(try makeToolbox(browser: browser, enabledGroups: [.contacts, .browserRead]).toolDefinitions.map(\.name) == ["contacts_search", "browser_list_tabs", "browser_read_page"])
        #expect(throws: MacToolboxConfigurationError.missingBackend(.browserRead)) {
            try MacToolbox(enabledGroups: [.browserRead], backends: MacToolBackends(), jobFolderURL: URL(filePath: "/nonexistent"), timeZone: .gmt)
        }
        let helperArguments = MacAppsHelperArguments(enabledGroups: [.browserRead], jobFolderPath: nil, grantedConsentFolderPaths: [])
        #expect(helperArguments.allowedToolNames == Set(BrowserToolName.allCases.map(\.rawValue)))
    }

    @Test func aBrowserToolOfAnotherTurnIsUnknown() async throws {
        let toolbox = try makeToolbox(browser: FakeBrowser(), enabledGroups: [.contacts])
        #expect(await toolbox.callTool(named: BrowserToolName.listSharedTabs.rawValue, arguments: [:]) == nil)
    }

    // The title is shown with its hidden characters written out, the url as it is (the job
    // passes it back to be matched exactly), and the notice comes with the result.
    @Test func listsSharedTabsWithTitlesShownAndThePageNotice() async throws {
        let browser = FakeBrowser()
        await browser.setOutcome(.sharedTabs([Self.sharedTab]), for: .listSharedTabs)
        let listResult = try await call(try makeToolbox(browser: browser), .listSharedTabs)
        #expect(!listResult.isError)
        let listedTab = try #require(listResult.value?["tabs"]?.arrayValue?.first)
        #expect(listedTab == .object(["browser": .integer(2), "tab": .integer(7), "url": .string(Self.sharedTab.address), "title": .string(Self.shownTitle)]))
        #expect(listResult.value?["pageNotice"] == .string(BrowserToolCatalog.pageNotice))
    }

    // A read must name a listed tab with its title exactly as listed, so the card's title is
    // the page's; until then nothing reaches the browser.
    @Test func readsOnlyATabListedInThisTurn() async throws {
        let browser = FakeBrowser()
        await browser.setOutcome(.sharedTabs([Self.sharedTab]), for: .listSharedTabs)
        await browser.setOutcome(.page(BrowserPageContent(
            title: "Inbox\u{200B}",
            address: Self.sharedTab.address,
            text: "Hello\n\tthere\u{2066}",
            isTextTruncated: true,
            elements: [BrowserPageElement(role: .link, label: "Next\u{200F}", address: "https://mail.example.com/2")],
            isElementListTruncated: false)), for: .readPage)
        let toolbox = try makeToolbox(browser: browser)

        #expect(try await call(toolbox, .readPage, readArguments).isError)
        #expect(await browser.requests.isEmpty)

        _ = try await call(toolbox, .listSharedTabs)
        var madeUpTitleArguments = readArguments
        madeUpTitleArguments["title"] = .string("Bank statement")
        #expect(try await call(toolbox, .readPage, madeUpTitleArguments).isError)
        var otherTabArguments = readArguments
        otherTabArguments["tab"] = .integer(8)
        #expect(try await call(toolbox, .readPage, otherTabArguments).isError)

        let readResult = try await call(toolbox, .readPage, readArguments)
        #expect(!readResult.isError)
        #expect(readResult.value?["title"] == .string(#"Inbox\u{200B}"#))
        #expect(readResult.value?["text"] == .string("Hello\n\tthere\\u{2066}"))
        #expect(readResult.value?["textTruncated"] == .bool(true))
        #expect(readResult.value?["elements"] == .array([.object(["role": .string("link"), "label": .string(#"Next\u{200F}"#), "url": .string("https://mail.example.com/2")])]))
        #expect(readResult.value?["pageNotice"] == .string(BrowserToolCatalog.pageNotice))
        #expect(await browser.requests == [.listSharedTabs, .readPage(tab: BrowserTabReference(browserConnectionNumber: 2, tabID: 7), address: Self.sharedTab.address)])
    }

    @Test func aRefusalIsAnErrorTheModelReads() async throws {
        let browser = FakeBrowser()
        await browser.setOutcome(.refused(.extensionRefused(.paused)), for: .listSharedTabs)
        let listResult = try await call(try makeToolbox(browser: browser), .listSharedTabs)
        #expect(listResult.isError)
        #expect(listResult.text == BrowserCommandRefusal.paused.description)
    }

    // A helper started without a token can't reach the broker, and says so.
    @Test func aConnectionWithoutATokenIsRefused() async {
        #expect(await BrowserBrokerConnection(turnToken: nil).call(.listSharedTabs) == .refused(.notConnectedToOpenClicky))
    }
}
