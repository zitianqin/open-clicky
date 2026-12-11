import Foundation

// What OpenClicky and its browser extension say to each other, one JSON message per
// native-messaging frame (`NativeMessagingFrame`). The extension reads the same names
// from `BrowserExtension/wire-protocol.json` at the repo root; `BrowserWireProtocolTests`
// holds that file and these types to each other.
//
// A command: `{"version":1,"id":7,"command":"read_page","blockedSites":["example.com"],
// "limits":{…},"tab":42,"url":"https://…"}`. Its response: `{"version":1,"id":7,
// "result":"page","page":{…}}`, or `"result":"refused","refusal":"tab_not_shared"`.
// Every command carries the blocked sites and the limits, so the extension enforces the
// list as the user has it at that call (plan Revision 1 item 1) and has no caps of its own
// (plan B8); Swift cuts again on receipt (`boundedBy`).
//
// Both directions are coded in Swift, though OpenClicky only writes commands and reads
// responses: the broker's tests (M7 S3) stand in for the extension with a Swift fake that
// reads commands and writes responses through these same types.
enum BrowserWireProtocol {
    // Raised whenever a message's shape changes. Both sides refuse any other version: a
    // response is read version first, so a mismatch is reported as one, not as whatever
    // else in the message fails to decode.
    static let version = 1
    // What the extension passes to `connectNative`. Lowercase letters, digits, `_` and `.`
    // only (the native-messaging name rule), from the app's bundle identifier's stem.
    static let nativeMessagingHostName = "com.openclicky.browser_bridge"
}

enum BrowserCommandName: String, CaseIterable, Codable, Hashable, Sendable {
    case listSharedTabs = "list_shared_tabs"
    case readPage = "read_page"
}

enum BrowserResultName: String, CaseIterable, Codable, Hashable, Sendable {
    case sharedTabs = "shared_tabs"
    case page
    case refused
}

// Why the extension didn't carry a command out. Only a code crosses the wire: the text the
// model reads is written here, so nothing the extension or a page says reaches it as an
// explanation.
enum BrowserCommandRefusal: String, CaseIterable, Codable, Hashable, Sendable, CustomStringConvertible {
    // The user pressed Pause in the extension's popup.
    case paused
    // Not in the extension's shared-tab record: never shared, unshared, closed, reloaded
    // or gone to another site (plan Revision 2 item 2).
    case tabNotShared = "tab_not_shared"
    // The tab's address, without its fragment, isn't the `url` the command named.
    case tabChanged = "tab_changed"
    // Shared, but the browser's `activeTab` grant has ended.
    case grantEnded = "grant_ended"
    // The extension's own check of the blocked sites the command carried.
    case siteBlocked = "site_blocked"
    // The browser refused to run the reading code there.
    case pageUnreadable = "page_unreadable"
    // The extension read the command's id but not the rest: same version, another shape,
    // which means the extension and OpenClicky disagree on the protocol without saying so.
    case commandUnreadable = "command_unreadable"

    var description: String {
        switch self {
        case .paused: return "The user paused OpenClicky in their browser."
        case .tabNotShared: return "That tab isn't shared with OpenClicky any more. List the shared tabs again."
        case .tabChanged: return "That tab has moved to another address since it was listed. List the shared tabs again."
        case .grantEnded: return "The browser no longer lets OpenClicky read that tab. Ask the user to open the OpenClicky popup on this tab again."
        case .siteBlocked: return "The user blocked that site in OpenClicky's settings."
        case .pageUnreadable: return "The browser didn't let OpenClicky read that page."
        case .commandUnreadable: return "OpenClicky's browser extension couldn't read the request. The extension and OpenClicky may be from different releases; ask the user to update both and reload the extension."
        }
    }
}

// What kind of thing a page element listed with the text is.
enum BrowserPageElementRole: String, CaseIterable, Codable, Hashable, Sendable {
    case heading
    case link
    case button
    case field
}

// The caps a reading obeys, sent with every command; the extension has no caps of its own.
struct BrowserReadLimits: Codable, Hashable, Sendable {
    let maximumSharedTabCount: Int
    let maximumTitleUnicodeScalarCount: Int
    // A tab or link whose address is longer is left out on receipt: cutting an address
    // would make it point somewhere else.
    let maximumAddressUTF8ByteCount: Int
    let maximumPageTextUnicodeScalarCount: Int
    let maximumListedElementCount: Int
    let maximumElementLabelUnicodeScalarCount: Int

    // Text long enough for an article, elements enough for a page's navigation and
    // headings, all far below the model's context and the 1 MiB frame.
    static let standard = BrowserReadLimits(
        maximumSharedTabCount: 50,
        maximumTitleUnicodeScalarCount: 300,
        maximumAddressUTF8ByteCount: 8192,
        maximumPageTextUnicodeScalarCount: 20_000,
        maximumListedElementCount: 150,
        maximumElementLabelUnicodeScalarCount: 200
    )
}

struct BrowserExtensionCommand: Codable, Hashable, Sendable {
    enum Body: Hashable, Sendable {
        case listSharedTabs
        // `address` is the tab's address as the job last saw it; the extension refuses
        // (`tabChanged`) unless the tab is still there.
        case readPage(tabID: Int64, address: String)

        var commandName: BrowserCommandName {
            switch self {
            case .listSharedTabs: return .listSharedTabs
            case .readPage: return .readPage
            }
        }
    }

    // Matches a response to its command; the broker numbers them per connection.
    let requestID: Int64
    let blockedSites: [BrowserSitePattern]
    let limits: BrowserReadLimits
    let body: Body

    init(requestID: Int64, blockedSites: [BrowserSitePattern], limits: BrowserReadLimits, body: Body) {
        self.requestID = requestID
        self.blockedSites = blockedSites
        self.limits = limits
        self.body = body
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, command, blockedSites, limits, tab, url
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try BrowserWireProtocolVersionMismatch.check(try container.decode(Int.self, forKey: .version))
        requestID = try container.decode(Int64.self, forKey: .id)
        blockedSites = try container.decode([BrowserSitePattern].self, forKey: .blockedSites)
        limits = try container.decode(BrowserReadLimits.self, forKey: .limits)
        switch try container.decode(BrowserCommandName.self, forKey: .command) {
        case .listSharedTabs:
            body = .listSharedTabs
        case .readPage:
            body = .readPage(tabID: try container.decode(Int64.self, forKey: .tab), address: try container.decode(String.self, forKey: .url))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(BrowserWireProtocol.version, forKey: .version)
        try container.encode(requestID, forKey: .id)
        try container.encode(body.commandName, forKey: .command)
        try container.encode(blockedSites, forKey: .blockedSites)
        try container.encode(limits, forKey: .limits)
        if case .readPage(let tabID, let address) = body {
            try container.encode(tabID, forKey: .tab)
            try container.encode(address, forKey: .url)
        }
    }
}

// A tab the user shared, as `list_shared_tabs` returns it. `tabID` is the browser's own,
// unique within that browser's connection (plan Revision 1 item 8).
struct BrowserSharedTab: Codable, Hashable, Sendable {
    let tabID: Int64
    let address: String
    let title: String

    init(tabID: Int64, address: String, title: String) {
        self.tabID = tabID
        self.address = address
        self.title = title
    }

    private enum CodingKeys: String, CodingKey {
        case tabID = "tab", address = "url", title
    }
}

struct BrowserPageElement: Codable, Hashable, Sendable {
    let role: BrowserPageElementRole
    let label: String
    // Where a link goes; nil for anything else.
    let address: String?

    init(role: BrowserPageElementRole, label: String, address: String?) {
        self.role = role
        self.label = label
        self.address = address
    }

    private enum CodingKeys: String, CodingKey {
        case role, label, address = "url"
    }
}

// One page as `read_page` returns it: its title, the address it is at now (after any
// redirect), its visible text and the elements that give it structure.
struct BrowserPageContent: Codable, Hashable, Sendable {
    let title: String
    let address: String
    let text: String
    let isTextTruncated: Bool
    let elements: [BrowserPageElement]
    let isElementListTruncated: Bool

    init(title: String, address: String, text: String, isTextTruncated: Bool, elements: [BrowserPageElement], isElementListTruncated: Bool) {
        self.title = title
        self.address = address
        self.text = text
        self.isTextTruncated = isTextTruncated
        self.elements = elements
        self.isElementListTruncated = isElementListTruncated
    }

    private enum CodingKeys: String, CodingKey {
        case title, address = "url", text, isTextTruncated, elements, isElementListTruncated
    }
}

struct BrowserExtensionResponse: Codable, Hashable, Sendable {
    enum Outcome: Hashable, Sendable {
        case sharedTabs([BrowserSharedTab])
        case page(BrowserPageContent)
        case refused(BrowserCommandRefusal)

        var resultName: BrowserResultName {
            switch self {
            case .sharedTabs: return .sharedTabs
            case .page: return .page
            case .refused: return .refused
            }
        }
    }

    let requestID: Int64
    let outcome: Outcome

    init(requestID: Int64, outcome: Outcome) {
        self.requestID = requestID
        self.outcome = outcome
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, result, tabs, page, refusal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try BrowserWireProtocolVersionMismatch.check(try container.decode(Int.self, forKey: .version))
        requestID = try container.decode(Int64.self, forKey: .id)
        switch try container.decode(BrowserResultName.self, forKey: .result) {
        case .sharedTabs:
            outcome = .sharedTabs(try container.decode([BrowserSharedTab].self, forKey: .tabs))
        case .page:
            outcome = .page(try container.decode(BrowserPageContent.self, forKey: .page))
        case .refused:
            outcome = .refused(try container.decode(BrowserCommandRefusal.self, forKey: .refusal))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(BrowserWireProtocol.version, forKey: .version)
        try container.encode(requestID, forKey: .id)
        try container.encode(outcome.resultName, forKey: .result)
        switch outcome {
        case .sharedTabs(let sharedTabs): try container.encode(sharedTabs, forKey: .tabs)
        case .page(let pageContent): try container.encode(pageContent, forKey: .page)
        case .refused(let refusal): try container.encode(refusal, forKey: .refusal)
        }
    }

    // The outcome cut to `limits` again, whatever the extension did: text and labels to
    // their scalar caps (whole characters only), lists to their counts, and tabs and link
    // addresses over the address cap left out, since a cut address points elsewhere.
    func boundedBy(_ limits: BrowserReadLimits) -> BrowserExtensionResponse {
        func cut(_ text: String, to maximumUnicodeScalarCount: Int) -> (text: String, isTruncated: Bool) {
            UntrustedTextQuoting.wholeCharacterPrefix(of: text, maximumUnicodeScalarCount: maximumUnicodeScalarCount)
        }
        func fits(_ address: String) -> Bool {
            address.utf8.count <= limits.maximumAddressUTF8ByteCount
        }
        switch outcome {
        case .sharedTabs(let sharedTabs):
            let boundedTabs = sharedTabs.filter { fits($0.address) }.prefix(limits.maximumSharedTabCount).map { sharedTab in
                BrowserSharedTab(tabID: sharedTab.tabID, address: sharedTab.address, title: cut(sharedTab.title, to: limits.maximumTitleUnicodeScalarCount).text)
            }
            return BrowserExtensionResponse(requestID: requestID, outcome: .sharedTabs(boundedTabs))
        case .page(let pageContent):
            // A page whose own address is too long to check again can't be trusted to be
            // the one asked for, so it is refused like a changed tab.
            guard fits(pageContent.address) else {
                return BrowserExtensionResponse(requestID: requestID, outcome: .refused(.tabChanged))
            }
            let cutText = cut(pageContent.text, to: limits.maximumPageTextUnicodeScalarCount)
            let boundedElements = pageContent.elements.prefix(limits.maximumListedElementCount).map { pageElement in
                BrowserPageElement(
                    role: pageElement.role,
                    label: cut(pageElement.label, to: limits.maximumElementLabelUnicodeScalarCount).text,
                    address: pageElement.address.flatMap { fits($0) ? $0 : nil })
            }
            return BrowserExtensionResponse(requestID: requestID, outcome: .page(BrowserPageContent(
                title: cut(pageContent.title, to: limits.maximumTitleUnicodeScalarCount).text,
                address: pageContent.address,
                text: cutText.text,
                isTextTruncated: pageContent.isTextTruncated || cutText.isTruncated,
                elements: Array(boundedElements),
                isElementListTruncated: pageContent.isElementListTruncated || pageContent.elements.count > limits.maximumListedElementCount)))
        case .refused:
            return self
        }
    }
}

// A message of another protocol version: the extension and the app are from different
// releases, and the user should reload the extension.
struct BrowserWireProtocolVersionMismatch: Error, Hashable, Sendable {
    let receivedVersion: Int

    static func check(_ receivedVersion: Int) throws {
        guard receivedVersion == BrowserWireProtocol.version else {
            throw BrowserWireProtocolVersionMismatch(receivedVersion: receivedVersion)
        }
    }
}
