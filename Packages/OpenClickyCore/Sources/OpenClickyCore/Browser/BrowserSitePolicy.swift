import Foundation

// One site the user blocked: a host name that also covers every subdomain, so
// `example.com` blocks `mail.example.com` but not `evil-example.com`. Stored lowercased,
// without a trailing dot. Encoded as the plain host name, which is how the extension
// receives the list with every command (it enforces it too, plan Revision 1 item 1), and
// decoding checks it again, so a hand-edited list can't carry a pattern that matches
// nothing or everything.
public struct BrowserSitePattern: Codable, Hashable, Sendable, CustomStringConvertible {
    public let hostName: String

    public init(validating patternText: String) throws(BrowserSitePatternError) {
        let lowercasedText = patternText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowercasedText.isEmpty else { throw .empty }
        guard lowercasedText.unicodeScalars.allSatisfy(\.isASCII) else { throw .notASCII }
        let hostName = BrowserSitePolicy.withoutOneTrailingDot(lowercasedText)
        // An address or a path, checked first since its scheme's colon would read as IPv6.
        guard !hostName.contains("/") else { throw .notAHostName }
        if BrowserSitePolicy.isIPAddress(hostName) { throw .ipAddress }
        guard BrowserSitePolicy.isWellFormedHostName(hostName) else { throw .notAHostName }
        self.hostName = hostName
    }

    public init(from decoder: Decoder) throws {
        let patternText = try decoder.singleValueContainer().decode(String.self)
        do {
            try self.init(validating: patternText)
        } catch {
            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: error.description))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        try singleValueContainer.encode(hostName)
    }

    public var description: String { hostName }

    // The host itself or any of its subdomains: the match is on whole labels.
    func matches(host: String) -> Bool {
        host == hostName || host.hasSuffix("." + hostName)
    }
}

// Why a typed pattern wasn't saved, worded for the Settings row that will show it.
public enum BrowserSitePatternError: Error, Hashable, Sendable, CustomStringConvertible {
    case empty
    // A name with accented or other non-ASCII letters is reached through its `xn--` form,
    // and Foundation has no public way to convert one, so the user writes that form.
    case notASCII
    case ipAddress
    case notAHostName

    public var description: String {
        switch self {
        case .empty: return "Type a site, like example.com."
        case .notASCII: return "Type the site's xn-- form, as the browser's address bar shows it."
        case .ipAddress: return "IP addresses are always blocked."
        case .notAHostName: return "Type a site's name only, like example.com, without https:// or a path."
        }
    }
}

// Whether a job may read a page at an address (plan B5, Revision 1: v1 has a deny list
// only). Pure, so the broker can check every call against the Settings list as it is at
// that call. In order: only http and https; the host must be one `JobApprovalCardText`
// reads the same way the browser does (the one host reader); IP addresses, `localhost`,
// `.local` and single-label hosts are refused, since they reach the user's own machine or
// network, where pages aren't meant for the web; then the user's blocked sites.
public struct BrowserSitePolicy: Hashable, Sendable {
    public let blockedSites: [BrowserSitePattern]

    public init(blockedSites: [BrowserSitePattern]) {
        self.blockedSites = blockedSites
    }

    public func refusal(forAddress address: String) -> BrowserSiteRefusal? {
        guard let scheme = URL(string: address)?.scheme?.lowercased(), Self.allowedSchemes.contains(scheme) else {
            return .schemeNotAllowed
        }
        guard let readHost = JobApprovalCardText.unambiguousHost(of: address) else { return .hostUnreadable }
        let host = Self.withoutOneTrailingDot(readHost)
        if Self.isIPAddress(host) { return .ipAddress }
        guard Self.isWellFormedHostName(host) else { return .hostUnreadable }
        if Self.isOnTheUsersMachineOrNetwork(host) { return .localNetwork }
        if let blockingPattern = blockedSites.first(where: { $0.matches(host: host) }) {
            return .blocked(by: blockingPattern)
        }
        return nil
    }

    static let allowedSchemes: Set<String> = ["http", "https"]
    // RFC 1035's limits on a name and on each of its labels.
    static let maximumHostNameUTF8ByteCount = 253
    static let maximumLabelUTF8ByteCount = 63

    // `example.com.` and `example.com` are the same site; only one dot is dropped, so
    // `example.com..` keeps an empty label and is refused as malformed.
    static func withoutOneTrailingDot(_ host: String) -> String {
        host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    // IPv6 (the only hosts with a colon), or a last label WHATWG reads as a number, which
    // makes the whole host an IPv4 address in one of its forms.
    static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") || host.hasPrefix("[") { return true }
        guard let lastLabel = host.split(separator: ".", omittingEmptySubsequences: false).last else { return false }
        return JobApprovalCardText.isNumericIPv4Label(lastLabel)
    }

    // Lowercase ASCII letters, digits, hyphens and underscores (which real subdomains
    // use), in non-empty labels, within RFC 1035's lengths.
    static func isWellFormedHostName(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= maximumHostNameUTF8ByteCount else { return false }
        return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty
                && label.utf8.count <= maximumLabelUTF8ByteCount
                && label.unicodeScalars.allSatisfy { hostNameScalars.contains($0) }
        }
    }

    private static let hostNameScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")

    // `localhost` and its subdomains reach this Mac (RFC 6761, and Chrome resolves them so);
    // `.local` names are found on the local network by Bonjour; a single-label name is
    // resolved inside the user's network.
    private static func isOnTheUsersMachineOrNetwork(_ host: String) -> Bool {
        host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || !host.contains(".")
    }
}

// Why a page's address can't be read. The text is the tool's error for the model.
public enum BrowserSiteRefusal: Hashable, Sendable, CustomStringConvertible {
    case schemeNotAllowed
    case hostUnreadable
    case ipAddress
    case localNetwork
    case blocked(by: BrowserSitePattern)

    public var description: String {
        switch self {
        case .schemeNotAllowed: return "Only http and https pages can be read."
        case .hostUnreadable: return "The page's address has a host that can't be read unambiguously, so it isn't read."
        case .ipAddress: return "Pages at an IP address aren't read."
        case .localNetwork: return "Pages on the user's own Mac or local network aren't read."
        case .blocked(let blockingPattern): return "The user blocked \(blockingPattern.hostName) in OpenClicky's settings."
        }
    }
}
