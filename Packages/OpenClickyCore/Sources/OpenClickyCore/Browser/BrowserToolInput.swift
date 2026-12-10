import Foundation

// A tab, by the browser connection it came over and the browser's own tab id (plan
// Revision 1 item 8: no handle indirection). Connection numbers are given by the broker.
struct BrowserTabReference: Hashable, Sendable {
    let browserConnectionNumber: Int64
    let tabID: Int64
}

// One browser tool call's arguments, checked.
enum BrowserToolRequest: Hashable, Sendable {
    case listSharedTabs
    // `address` is matched exactly against the tab's, so it is kept as written.
    case readPage(tab: BrowserTabReference, address: String)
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

    static func request(for toolName: BrowserToolName, arguments: [String: JobJSONValue]) throws(MCPToolInputError) -> BrowserToolRequest {
        let reader = MCPToolArgumentReader(arguments: arguments)
        let request: BrowserToolRequest
        switch toolName {
        case .listSharedTabs:
            request = .listSharedTabs
        case .readPage:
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
        return request
    }
}
