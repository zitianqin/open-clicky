import Foundation
import Testing
@testable import OpenClickyCore

// What the approval card says for the browser tools (plan Revision 1 item 10): a read
// names its host from the one host reader, then the page's title on a line of its own; a
// listing is plain.
struct BrowserApprovalCardTests {
    private static let macApps = MacAppsConnector.definition(helperExecutablePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-mac-tools", enabledGroups: [.browserRead], grantedConsentFolderPaths: [])!
    private static let turnConnectors = [JobTurnConnector(attachment: macApps.attachment, definition: macApps)]

    private func cardLines(_ toolName: BrowserToolName, _ toolInput: [String: JobJSONValue]) -> [String] {
        let fullToolName = Self.macApps.attachment.toolNamePrefix + toolName.rawValue
        let target = JobApprovalTarget.ofClaudeToolCall(toolName: fullToolName, toolInput: .object(toolInput), turnConnectors: Self.turnConnectors)
        let approvalRequest = JobApprovalRequest(requestID: "1", toolName: fullToolName, displayName: toolName.rawValue, inputSummary: "", toolInput: .object(toolInput), target: target)
        return JobApprovalCardText(approvalRequest: approvalRequest).targetLines
    }

    @Test func aListingIsPlain() {
        #expect(cardLines(.listSharedTabs, [:]) == ["List the browser tabs you shared with OpenClicky"])
    }

    @Test func aReadNamesTheHostThenTheTitleOnItsOwnLine() {
        let address = "https://Mail.Example.com/inbox?x=1"
        #expect(cardLines(.readPage, ["browser": .integer(1), "tab": .integer(2), "url": .string(address), "title": .string("Inbox (3)")])
            == ["Read a page on mail.example.com", "Title: Inbox (3)", address])
    }

    // A host Foundation and the browser might read differently isn't named.
    @Test func aReadWithAnUnreadableHostSaysToCheckTheAddress() {
        let address = #"https://evil.example\@mail.example.com/"#
        #expect(cardLines(.readPage, ["url": .string(address), "title": .string("Inbox")])
            == ["Read a page (check the full address below)", "Title: Inbox", address])
    }

    // The title is on a line of its own, never inside the card's words, and shows its
    // hidden characters; a line break in it can't start a line that reads as the card's.
    @Test func aTitleCantPassForTheCardsWords() {
        let lines = cardLines(.readPage, ["url": .string("https://evil.example/"), "title": .string("Inbox” on mail.example.com\nRead a page on bank.example\u{202E}")])
        #expect(lines == [
            "Read a page on evil.example",
            #"Title: Inbox” on mail.example.com\u{000A}Read a page on bank.example\u{202E}"#,
            "https://evil.example/",
        ])
    }

    // Another connector's tool of the same name is only a connector tool.
    @Test func onlyTheBuiltInConnectorsToolsReadAsBrowserTools() {
        let userConnector = JobConnectorTests.makeConnector()
        let fullToolName = userConnector.attachment.toolNamePrefix + BrowserToolName.listSharedTabs.rawValue
        let target = JobApprovalTarget.ofClaudeToolCall(toolName: fullToolName, toolInput: .object([:]), turnConnectors: [JobTurnConnector(attachment: userConnector.attachment, definition: userConnector)])
        #expect(target == .connectorTool(connectorName: userConnector.displayName, toolName: BrowserToolName.listSharedTabs.rawValue))
    }
}
