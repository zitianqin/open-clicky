import Foundation
import Testing
@testable import OpenClickyCore

// What the approval card says for the browser tools (plan Revision 1 item 10): a read
// names the page's title, quoted, and its host from the one host reader; a listing is plain.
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

    @Test func aReadNamesTheTitleAndHost() {
        let address = "https://Mail.Example.com/inbox?x=1"
        #expect(cardLines(.readPage, ["browser": .integer(1), "tab": .integer(2), "url": .string(address), "title": .string("Inbox (3)")])
            == ["Read “Inbox (3)” on mail.example.com", address])
    }

    // A host Foundation and the browser might read differently isn't named.
    @Test func aReadWithAnUnreadableHostSaysToCheckTheAddress() {
        let address = #"https://evil.example\@mail.example.com/"#
        #expect(cardLines(.readPage, ["url": .string(address), "title": .string("Inbox")])
            == ["Read “Inbox” (check the full address below)", address])
    }

    // A title can't close the quote and add words that read as the card's, nor hide
    // characters.
    @Test func aTitleCantEndTheQuoteOrHideCharacters() {
        let lines = cardLines(.readPage, ["url": .string("https://evil.example/"), "title": .string("Inbox” on mail.example.com \"x\u{202E}")])
        #expect(lines.first == #"Read “Inbox\u{201D} on mail.example.com \u{0022}x\u{202E}” on evil.example"#)
    }

    // Lookalikes count too: every Pi and Pf scalar, and the double marks filed elsewhere.
    @Test func quotationMarkLookalikesAreWrittenOut() {
        let lines = cardLines(.readPage, ["url": .string("https://evil.example/"), "title": .string("a\u{275E}b\u{2E42}c\u{02DD}d«e‹f\u{FF02}g")])
        #expect(lines.first == #"Read “a\u{275E}b\u{2E42}c\u{02DD}d\u{00AB}e\u{2039}f\u{FF02}g” on evil.example"#)
        #expect(!JobApprovalCardText.isQuotationMarkLookalike("a"))
    }

    // Another connector's tool of the same name is only a connector tool.
    @Test func onlyTheBuiltInConnectorsToolsReadAsBrowserTools() {
        let userConnector = JobConnectorTests.makeConnector()
        let fullToolName = userConnector.attachment.toolNamePrefix + BrowserToolName.listSharedTabs.rawValue
        let target = JobApprovalTarget.ofClaudeToolCall(toolName: fullToolName, toolInput: .object([:]), turnConnectors: [JobTurnConnector(attachment: userConnector.attachment, definition: userConnector)])
        #expect(target == .connectorTool(connectorName: userConnector.displayName, toolName: BrowserToolName.listSharedTabs.rawValue))
    }
}
