import Foundation

// Where the browser tools' calls go: OpenClicky's broker (`BrowserBrokerConnection`), or a
// fake in tests.
protocol BrowserToolCalling: Sendable {
    func call(_ request: BrowserToolRequest) async -> BrowserBrokerToolResult.Outcome
}

// The helper's connection to the broker, made at the first browser call with the turn's
// one-shot token from the helper's environment (`BrowserHelperTurnToken`). A failed connect
// spends nothing, so the next call tries again; once connected, the same connection serves
// the whole turn, since the token can't be presented twice.
actor BrowserBrokerConnection: BrowserToolCalling {
    private let turnToken: String?
    private var connectedClient: BrowserBrokerClient?

    init(turnToken: String?) {
        self.turnToken = turnToken
    }

    func call(_ request: BrowserToolRequest) async -> BrowserBrokerToolResult.Outcome {
        if connectedClient == nil, let turnToken {
            connectedClient = BrowserBrokerClient.connect(turnToken: turnToken)
        }
        guard let connectedClient else { return .refused(.notConnectedToOpenClicky) }
        return await connectedClient.call(request)
    }
}

// The browser group's two tools for one job turn, inside `MacToolbox`. Results are shaped
// for the model here (plan B8, follow-up M7 S4): every title, label and the page text with
// invisible scalars written out (`JobApprovalCardText.showingInvisibleScalars`; the text
// keeps its line breaks, tabs and joiners), and every result carries
// `BrowserToolCatalog.pageNotice`. The site policy was applied by the broker before and
// after each call, with the blocked sites as they were then.
//
// A read must name a tab this turn's listing gave, with its url and title exactly as given:
// the approval card quotes that title, so it is the page's own, not one the job made up.
actor BrowserToolbox {
    private struct ListedTab: Hashable {
        let tab: BrowserTabReference
        let address: String
        let shownTitle: String
    }

    private let browser: any BrowserToolCalling
    private var tabsListedThisTurn: Set<ListedTab> = []

    init(browser: any BrowserToolCalling) {
        self.browser = browser
    }

    func callTool(_ toolName: BrowserToolName, arguments: [String: JobJSONValue]) async -> MCPToolCallResult {
        let toolCall: BrowserToolCall
        do {
            toolCall = try BrowserToolInput.call(for: toolName, arguments: arguments)
        } catch {
            return .failure(error.description)
        }
        if case .readPage(let tab, let address) = toolCall.request {
            let namedTab = ListedTab(tab: tab, address: address, shownTitle: toolCall.listedTitle ?? "")
            guard tabsListedThisTurn.contains(namedTab) else {
                return .failure("Read only a tab \(BrowserToolName.listSharedTabs.rawValue) gave in this job turn, with its browser, tab, url and title exactly as given. List the shared tabs first.")
            }
        }
        switch await browser.call(toolCall.request) {
        case .sharedTabs(let sharedTabs):
            let listedTabs = sharedTabs.map { sharedTab in
                ListedTab(
                    tab: BrowserTabReference(browserConnectionNumber: sharedTab.browserConnectionNumber, tabID: sharedTab.tabID),
                    address: sharedTab.address,
                    shownTitle: Self.shown(sharedTab.title))
            }
            tabsListedThisTurn.formUnion(listedTabs)
            return Self.success([
                "tabs": .array(listedTabs.map { listedTab in
                    .object([
                        "browser": .integer(listedTab.tab.browserConnectionNumber),
                        "tab": .integer(listedTab.tab.tabID),
                        "url": .string(listedTab.address),
                        "title": .string(listedTab.shownTitle),
                    ])
                }),
            ])
        case .page(let pageContent):
            return Self.success([
                "title": .string(Self.shown(pageContent.title)),
                "url": .string(pageContent.address),
                "text": .string(JobApprovalCardText.showingInvisibleScalars(in: pageContent.text, keeping: UntrustedTextQuoting.keptInvisibleScalars)),
                "textTruncated": .bool(pageContent.isTextTruncated),
                "elements": .array(pageContent.elements.map(Self.value(of:))),
                "elementsTruncated": .bool(pageContent.isElementListTruncated),
            ])
        case .refused(let refusal):
            return .failure(refusal.description)
        }
    }

    private static func success(_ resultFields: [String: JobJSONValue]) -> MCPToolCallResult {
        var resultFields = resultFields
        resultFields["pageNotice"] = .string(BrowserToolCatalog.pageNotice)
        return .success(MCPStdioServer.encodedLine(.object(resultFields)))
    }

    private static func value(of pageElement: BrowserPageElement) -> JobJSONValue {
        var fields: [String: JobJSONValue] = [
            "role": .string(pageElement.role.rawValue),
            "label": .string(shown(pageElement.label)),
        ]
        if let linkAddress = pageElement.address { fields["url"] = .string(linkAddress) }
        return .object(fields)
    }

    // A title or label on one line: every invisible scalar but the joiners written out.
    private static func shown(_ text: String) -> String {
        JobApprovalCardText.showingInvisibleScalars(in: text, keeping: UntrustedTextQuoting.joinerScalars)
    }
}
