import Foundation

// Reading the host out of a web address the way every reader of it agrees on: the one
// host reader for the job approval card (`JobApprovalCardText`) and the browser site
// policy (`BrowserSitePolicy`).
enum WebAddressHost {
    // The host the address reaches, or nil when it can't be named for sure. Foundation's
    // URL parser and the WHATWG one the CLI's fetch follows disagree on some addresses
    // (measured: `https://evil.com\@apple.com` is apple.com to Foundation and evil.com to
    // Node; `https:evil.com` has no host for Foundation), so a host is only named when the
    // address has none of what they read differently: a backslash, a scheme without `//`,
    // a user or password part, a scheme and host Foundation had to percent-encode, a percent
    // sign in the scheme and host (WHATWG decodes it and then folds fullwidth and other
    // look-alike characters to ASCII, so `%EF%BC%90%EF%BD%98%EF%BC%97%EF%BD%86.%EF%BC%91`
    // reaches 127.0.0.1; a real host is never percent-encoded), or an IPv4 address written
    // other than as four decimal numbers (`0x7f.1` and `2130706433` reach 127.0.0.1). Only
    // the scheme and host are compared, so a path with accented letters still names its
    // host. Lowercased the way the fetch reaches it, so `paypaI.com` shows as `paypai.com`.
    static func unambiguousHost(of address: String) -> String? {
        guard !address.contains("\\"),
              let schemeSeparatorRange = address.range(of: "://")
        else { return nil }
        let addressAfterScheme = address[schemeSeparatorRange.upperBound...]
        let authorityEndIndex = addressAfterScheme.firstIndex(where: { "/?#".contains($0) }) ?? addressAfterScheme.endIndex
        let schemeAndAuthority = String(address[..<authorityEndIndex])
        guard !schemeAndAuthority.contains("%"),
              let parsedSchemeAndAuthority = URL(string: schemeAndAuthority),
              parsedSchemeAndAuthority.absoluteString == schemeAndAuthority,
              parsedSchemeAndAuthority.scheme?.count == address.distance(from: address.startIndex, to: schemeSeparatorRange.lowerBound),
              parsedSchemeAndAuthority.user(percentEncoded: true) == nil,
              parsedSchemeAndAuthority.password(percentEncoded: true) == nil,
              let host = parsedSchemeAndAuthority.host(percentEncoded: true)?.lowercased(),
              !host.isEmpty,
              !isIPv4AddressWrittenUnusually(host)
        else { return nil }
        return host
    }

    // WHATWG reads a host whose last label is a number (decimal, or hexadecimal after
    // `0x`) as an IPv4 address in any of several short forms; only the usual four decimal
    // numbers, each 0 to 255 without a leading zero, read the same everywhere.
    private static func isIPv4AddressWrittenUnusually(_ host: String) -> Bool {
        let labels = withoutOneTrailingDot(host).split(separator: ".", omittingEmptySubsequences: false)
        guard let lastLabel = labels.last, isNumericIPv4Label(lastLabel) else { return false }
        let isUsualFourDecimalNumbers = labels.count == 4 && labels.allSatisfy { label in
            guard !label.isEmpty, label.allSatisfy(\.isASCII), label.allSatisfy(\.isNumber),
                  let labelValue = Int(label), labelValue <= 255
            else { return false }
            return label == "0" || !label.hasPrefix("0")
        }
        return !isUsualFourDecimalNumbers
    }

    // Whether WHATWG would read this label, as a host's last, as a number.
    private static func isNumericIPv4Label(_ label: Substring) -> Bool {
        guard !label.isEmpty else { return false }
        if label.hasPrefix("0x") {
            return label.dropFirst(2).allSatisfy(\.isHexDigit)
        }
        return label.allSatisfy { $0.isASCII && $0.isNumber }
    }

    // `example.com.` and `example.com` are the same host; only one dot is dropped, so
    // `example.com..` keeps an empty label.
    static func withoutOneTrailingDot(_ host: String) -> String {
        host.hasSuffix(".") ? String(host.dropLast()) : host
    }

    // IPv6 (the only hosts with a colon), or a last label WHATWG reads as a number, which
    // makes the whole host an IPv4 address in one of its forms.
    static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        guard let lastLabel = withoutOneTrailingDot(host).split(separator: ".", omittingEmptySubsequences: false).last else { return false }
        return isNumericIPv4Label(lastLabel)
    }
}
