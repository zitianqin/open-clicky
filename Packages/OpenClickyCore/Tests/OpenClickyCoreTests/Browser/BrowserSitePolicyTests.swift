import Foundation
import Testing
@testable import OpenClickyCore

// Which page addresses a job may read (plan B5, Revision 1: a deny list only).
struct BrowserSitePolicyTests {
    private func pattern(_ patternText: String) throws -> BrowserSitePattern {
        try BrowserSitePattern(validating: patternText)
    }

    private func policy(blocking patternTexts: [String]) throws -> BrowserSitePolicy {
        BrowserSitePolicy(blockedSites: try patternTexts.map(pattern))
    }

    @Test(arguments: [
        // A blocked site covers itself and every subdomain, by whole labels only.
        ("https://example.com/", "example.com", true),
        ("https://mail.example.com/inbox", "example.com", true),
        ("https://a.b.example.com:8443/", "example.com", true),
        ("https://evil-example.com/", "example.com", false),
        ("https://example.com.evil.test/", "example.com", false),
        ("https://notexample.com/", "example.com", false),
        ("https://example.co/", "example.com", false),
        // Case and one trailing dot on either side are the same site.
        ("HTTPS://MAIL.EXAMPLE.COM/", "example.com", true),
        ("https://example.com./", "example.com", true),
        ("https://example.com/", "Example.COM.", true),
        // Punycode names match as written in their xn-- form.
        ("https://xn--bnk-qla.example/", "xn--bnk-qla.example", true),
        ("https://login.xn--bnk-qla.example/", "xn--bnk-qla.example", true),
        ("https://bank.example/", "xn--bnk-qla.example", false),
        // A name typed with its own letters is stored and matched in its xn-- form.
        ("https://xn--bcher-kva.de/", "bücher.de", true),
        ("https://shop.xn--bcher-kva.de/", "BÜCHER.de", true),
        ("https://bucher.de/", "bücher.de", false),
        // Blocking a subdomain doesn't block its parent.
        ("https://example.com/", "mail.example.com", false),
    ])
    func blocksASiteAndItsSubdomainsOnly(address: String, patternText: String, isBlocked: Bool) throws {
        let refusal = try policy(blocking: [patternText]).refusal(forAddress: address)
        #expect((refusal == .blocked(by: try pattern(patternText))) == isBlocked)
        if !isBlocked { #expect(refusal == nil) }
    }

    @Test(arguments: [
        ("file:///etc/hosts", BrowserSiteRefusal.schemeNotAllowed),
        ("chrome://settings/", .schemeNotAllowed),
        ("javascript:alert(1)", .schemeNotAllowed),
        ("ftp://example.com/", .schemeNotAllowed),
        ("not an address", .schemeNotAllowed),
        // What the one host reader refuses: a user part, a backslash, no `//`, look-alike encodings.
        ("https://example.org@example.com/", .hostUnreadable),
        ("https://user:secret@example.com/", .hostUnreadable),
        ("https://example.org\\@example.com/", .hostUnreadable),
        ("https:example.com", .hostUnreadable),
        ("https://ex%61mple.com/", .hostUnreadable),
        ("https://ex\u{E4}mple.com/", .hostUnreadable),
        ("https://example.com../", .hostUnreadable),
        // IPv4 in every form, IPv6, and the forms the host reader already refuses.
        ("https://93.184.215.14/", .ipAddress),
        ("http://127.0.0.1:8080/", .ipAddress),
        ("http://10.0.0.1/", .ipAddress),
        ("http://192.168.1.1./", .ipAddress),
        ("http://0x7f.1/", .hostUnreadable),
        ("http://2130706433/", .hostUnreadable),
        ("http://127.1/", .hostUnreadable),
        ("http://[::1]/", .ipAddress),
        ("http://[fe80::1]/", .ipAddress),
        ("http://[::ffff:127.0.0.1]/", .hostUnreadable),
        // The user's own machine and network.
        ("http://localhost:3000/", .localNetwork),
        ("http://LOCALHOST./", .localNetwork),
        ("http://app.localhost/", .localNetwork),
        ("http://printer.local/", .localNetwork),
        ("http://intranet/", .localNetwork),
        ("http://router.home.arpa/", .localNetwork),
        ("http://home.arpa./", .localNetwork),
        ("http://wiki.corp.internal/", .localNetwork),
        ("http://internal/", .localNetwork),
    ])
    func refusesWhatIsNotAPublicWebSite(address: String, expectedRefusal: BrowserSiteRefusal) throws {
        #expect(try policy(blocking: []).refusal(forAddress: address) == expectedRefusal)
    }

    // Names that only end like a reserved local suffix are public sites.
    @Test(arguments: ["https://example.com/", "https://myhome.arpa/", "https://notinternal.example/", "https://local.example/", "http://www.example.org/path?q=1#top", "https://a_b.example.net/", "https://xn--bnk-qla.example/"])
    func allowsAPublicSiteWhenNothingBlocksIt(address: String) throws {
        #expect(try policy(blocking: ["example.test"]).refusal(forAddress: address) == nil)
    }

    @Test(arguments: [
        ("", BrowserSitePatternError.empty),
        ("   ", .empty),
        ("https://example.com", .notAHostName),
        ("example.com/path", .notAHostName),
        ("*.example.com", .notAHostName),
        ("example..com", .notAHostName),
        ("127.0.0.1", .ipAddress),
        ("::1", .ipAddress),
        ("0x7f.1", .ipAddress),
    ])
    func refusesPatternsThatAreNotHostNames(patternText: String, expectedError: BrowserSitePatternError) {
        #expect(throws: expectedError) { try BrowserSitePattern(validating: patternText) }
    }

    @Test func storesAPatternTrimmedLowercasedAndWithoutItsTrailingDot() throws {
        #expect(try pattern("  Mail.Example.COM. ").hostName == "mail.example.com")
        #expect(try pattern("Bücher.de.").hostName == "xn--bcher-kva.de")
    }

    // A non-ASCII name Foundation can't convert is refused, never stored as something else.
    @Test(arguments: ["\u{FC}..de", "b\u{FC}cher de", "\u{FC}\u{0}.de"])
    func refusesANonASCIINameThatDoesNotConvert(patternText: String) {
        #expect(throws: BrowserSitePatternError.self) { try BrowserSitePattern(validating: patternText) }
    }

    @Test func decodingAPatternChecksItAgain() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode([BrowserSitePattern].self, from: Data(#"["Example.com"]"#.utf8)) == [try pattern("example.com")])
        #expect(throws: DecodingError.self) { try decoder.decode([BrowserSitePattern].self, from: Data(#"["https://example.com"]"#.utf8)) }
        #expect(String(decoding: try JSONEncoder().encode([try pattern("example.com")]), as: UTF8.self) == #"["example.com"]"#)
    }
}
