import Foundation

// One site the user blocked: a host name that also covers every subdomain, so
// `example.com` blocks `mail.example.com` but not `evil-example.com`. Stored lowercased,
// without a trailing dot, and in ASCII: a name with other letters (`bücher.de`) is stored
// in the `xn--` form browsers reach it by (`xn--bcher-kva.de`). Encoded as the plain host name, which is how the extension
// receives the list with every command (it enforces it too, plan Revision 1 item 1), and
// decoding checks it again, so a hand-edited list can't carry a pattern that matches
// nothing or everything.
public struct BrowserSitePattern: Codable, Hashable, Sendable, CustomStringConvertible {
    public let hostName: String

    public init(validating patternText: String) throws(BrowserSitePatternError) {
        let lowercasedText = patternText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowercasedText.isEmpty else { throw .empty }
        // An address or a path, checked first since its scheme's colon would read as IPv6.
        guard !lowercasedText.contains("/") else { throw .notAHostName }
        let hostName = WebAddressHost.withoutOneTrailingDot(try Self.asciiHostName(lowercasedText))
        if WebAddressHost.isIPAddress(hostName) { throw .ipAddress }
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

    // The name as is when it is ASCII; otherwise its `xn--` form from Foundation's IDNA
    // conversion (`URLComponents.encodedHost`, macOS 13). Where that fails it percent-
    // encodes instead, so anything still not plain ASCII, or holding a `%`, is refused:
    // a system that doesn't convert can't leave a pattern that matches nothing.
    private static func asciiHostName(_ lowercasedText: String) throws(BrowserSitePatternError) -> String {
        guard !lowercasedText.unicodeScalars.allSatisfy(\.isASCII) else { return lowercasedText }
        var hostComponents = URLComponents()
        hostComponents.host = lowercasedText
        guard let encodedHost = hostComponents.encodedHost?.lowercased(),
              encodedHost.unicodeScalars.allSatisfy(\.isASCII),
              !encodedHost.contains("%")
        else { throw .internationalNameNotConvertible }
        return encodedHost
    }

    // The host itself or any of its subdomains: the match is on whole labels.
    func matches(host: String) -> Bool {
        host == hostName || host.hasSuffix("." + hostName)
    }
}

// Why a typed pattern wasn't saved, worded for the Settings row that will show it.
public enum BrowserSitePatternError: Error, Hashable, Sendable, CustomStringConvertible {
    case empty
    // A name with non-ASCII letters that Foundation couldn't convert to its `xn--` form.
    case internationalNameNotConvertible
    case ipAddress
    case notAHostName

    public var description: String {
        switch self {
        case .empty: return "Type a site, like example.com."
        case .internationalNameNotConvertible: return "This name couldn't be read. Type it as the browser's address bar shows it."
        case .ipAddress: return "IP addresses are always blocked."
        case .notAHostName: return "Type a site's name only, like example.com, without https:// or a path."
        }
    }
}

// Whether a job may read a page at an address (plan B5, Revision 1: v1 has a deny list
// only). Pure, so the broker can check every call against the Settings list as it is at
// that call. In order: only http and https; the host must be one `WebAddressHost` reads
// the same way the browser does (the one host reader); IP addresses and the names reserved
// for the user's own machine or network are refused, since pages there aren't meant for
// the web; then the user's blocked sites.
struct BrowserSitePolicy: Hashable, Sendable {
    let blockedSites: [BrowserSitePattern]

    init(blockedSites: [BrowserSitePattern]) {
        self.blockedSites = blockedSites
    }

    func refusal(forAddress address: String) -> BrowserSiteRefusal? {
        guard let scheme = URL(string: address)?.scheme?.lowercased(), Self.allowedSchemes.contains(scheme) else {
            return .schemeNotAllowed
        }
        guard let readHost = WebAddressHost.unambiguousHost(of: address) else { return .hostUnreadable }
        let host = WebAddressHost.withoutOneTrailingDot(readHost)
        if WebAddressHost.isIPAddress(host) { return .ipAddress }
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

    // Names for this Mac or the user's network, by the name alone: `localhost` (RFC 6761,
    // and Chrome resolves its subdomains to this Mac too), `local` (Bonjour, RFC 6762),
    // `home.arpa` (home networks, RFC 8375), `internal` (private use, reserved by ICANN in
    // 2024), each with its subdomains, and any single-label name, resolved inside the
    // user's network. Nothing is looked up in DNS, so a name that resolves to a
    // private address isn't caught here.
    static let localNetworkNameSuffixes = ["localhost", "local", "home.arpa", "internal"]

    private static func isOnTheUsersMachineOrNetwork(_ host: String) -> Bool {
        !host.contains(".") || localNetworkNameSuffixes.contains { localSuffix in
            host == localSuffix || host.hasSuffix("." + localSuffix)
        }
    }
}

// Why a page's address can't be read. The text is the tool's error for the model.
enum BrowserSiteRefusal: Hashable, Sendable, CustomStringConvertible {
    case schemeNotAllowed
    case hostUnreadable
    case ipAddress
    case localNetwork
    case blocked(by: BrowserSitePattern)

    var description: String {
        switch self {
        case .schemeNotAllowed: return "Only http and https pages can be read."
        case .hostUnreadable: return "The page's address has a host that can't be read unambiguously, so it isn't read."
        case .ipAddress: return "Pages at an IP address aren't read."
        case .localNetwork: return "Pages on the user's own Mac or local network aren't read."
        case .blocked(let blockingPattern): return "The user blocked \(blockingPattern.hostName) in OpenClicky's settings."
        }
    }
}
