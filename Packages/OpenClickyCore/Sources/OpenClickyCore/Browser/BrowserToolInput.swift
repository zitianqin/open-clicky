import Foundation

// A tab, by the browser connection it came over and the browser's own tab id (plan
// Revision 1 item 8: no handle indirection). Connection numbers are given by the broker.
struct BrowserTabReference: Hashable, Sendable {
    let browserConnectionNumber: Int64
    let tabID: Int64
}

// One browser tool call's arguments, checked, as the broker carries them out.
enum BrowserToolRequest: Hashable, Sendable {
    case listSharedTabs
    // `address` is matched exactly against the tab's, so it is kept as written.
    case readPage(tab: BrowserTabReference, address: String)
}

// A checked call as the job made it: the request, and for a read the tab's title as the
// listing gave it. The title stays in the helper, which holds the read to a tab it listed
// in this turn with exactly that title, address, browser and tab, so the approval card's
// "Read “<title>” on <host>" is the page's own title (plan Revision 1 item 10).
struct BrowserToolCall: Hashable, Sendable {
    let request: BrowserToolRequest
    let listedTitle: String?
}

// Checks each browser tool's arguments the way `MacToolInput` does: only the names the
// schema lists, each of its JSON type and range; anything else is refused with a reason,
// never coerced. Whether the address's site may be read is `BrowserSitePolicy`'s, checked
// by the broker against the Settings list at the call.
enum BrowserToolInput {
    // Positive, and within the browsers' 32-bit tab ids, so a number can't overflow on
    // its way into JavaScript.
    static let allowedBrowserNumbers: ClosedRange<Int64> = 1...Int64(Int32.max)
    static let allowedTabIDs: ClosedRange<Int64> = 0...Int64(Int32.max)

    // A listed title is the page's, cut to its scalar cap, with each invisible scalar
    // written out as `\u{…}` (at most `\u{10FFFF}`, ten characters) before the job sees it.
    static let maximumListedTitleCharacterCount = BrowserReadLimits.standard.maximumTitleUnicodeScalarCount * 10

    static func call(for toolName: BrowserToolName, arguments: [String: JobJSONValue]) throws(MCPToolInputError) -> BrowserToolCall {
        let reader = MCPToolArgumentReader(arguments: arguments)
        let request: BrowserToolRequest
        var listedTitle: String?
        switch toolName {
        case .listSharedTabs:
            request = .listSharedTabs
        case .readPage:
            // Kept exactly as written, like the address: it is compared with the listing,
            // and a page may have an empty title.
            let title = try reader.requiredString("title")
            guard title.count <= maximumListedTitleCharacterCount, !title.unicodeScalars.contains("\u{0}") else {
                throw MCPToolInputError("title must be the tab's title exactly as \(BrowserToolName.listSharedTabs.rawValue) gave it")
            }
            listedTitle = title
            let tab = BrowserTabReference(
                browserConnectionNumber: try reader.requiredInteger("browser", allowedRange: allowedBrowserNumbers),
                tabID: try reader.requiredInteger("tab", allowedRange: allowedTabIDs))
            let address = try reader.requiredString("url")
            let maximumAddressUTF8ByteCount = BrowserReadLimits.standard.maximumAddressUTF8ByteCount
            guard !address.isEmpty, address.utf8.count <= maximumAddressUTF8ByteCount else {
                throw MCPToolInputError("url must be the tab's url, at most \(maximumAddressUTF8ByteCount) bytes")
            }
            guard !address.unicodeScalars.contains("\u{0}") else {
                throw MCPToolInputError("url contains a NUL character")
            }
            request = .readPage(tab: tab, address: address)
        }
        try reader.refuseUnreadArguments()
        return BrowserToolCall(request: request, listedTitle: listedTitle)
    }
}
