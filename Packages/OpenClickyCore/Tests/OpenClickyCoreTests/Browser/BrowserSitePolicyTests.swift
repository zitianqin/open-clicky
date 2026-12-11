import Foundation
import Testing
@testable import OpenClickyCore

// Which page addresses a job may read (plan B5, Revision 1: a deny list only).
struct BrowserSitePolicyTests {
    private func pattern(_ patternText: String) throws -> BrowserSitePattern {
        try BrowserSitePattern(validating: patternText)
    }

    private static func sharedCases() throws -> [BrowserSitePolicySharedCase] {
        let fileURL = BrowserExtensionFolder.fileURL("tests/site-policy-cases.json")
        return try JSONDecoder().decode(BrowserSitePolicySharedCasesFile.self, from: Data(contentsOf: fileURL)).cases
    }

    // Covers: a blocked site and its subdomains by whole labels, case, trailing dots,
    // punycode and names typed with their own letters; schemes; what the one host reader
    // refuses; IPv4 in every form and IPv6; the user's own machine and network; and public
    // names that only end like a local suffix.
    @Test(arguments: try sharedCases())
    func answersEachCaseTheExtensionAnswersToo(sharedCase: BrowserSitePolicySharedCase) throws {
        let blockedPatterns = try [sharedCase.blockedSite].compactMap { $0 }.map(pattern)
        #expect(blockedPatterns.map(\.hostName) == [sharedCase.blockedHostName].compactMap { $0 })
        let refusal = BrowserSitePolicy(blockedSites: blockedPatterns).refusal(forAddress: sharedCase.address)
        #expect(refusal == (try expectedRefusal(named: sharedCase.refusal, blockedPatterns: blockedPatterns)), "\(sharedCase.address)")
    }

    private struct UnknownRefusalName: Error {
        let refusalName: String
    }

    // The case of `BrowserSiteRefusal` a shared case names, as the extension's tests name it.
    private func expectedRefusal(named refusalName: String?, blockedPatterns: [BrowserSitePattern]) throws -> BrowserSiteRefusal? {
        switch refusalName {
        case nil: return nil
        case "schemeNotAllowed": return .schemeNotAllowed
        case "hostUnreadable": return .hostUnreadable
        case "ipAddress": return .ipAddress
        case "localNetwork": return .localNetwork
        case "blocked": return .blocked(by: try #require(blockedPatterns.first))
        case let unknownRefusalName?: throw UnknownRefusalName(refusalName: unknownRefusalName)
        }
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

// `BrowserExtension/tests/site-policy-cases.json`: one address, at most one blocked site
// (as typed in Settings, and the host name it is stored and sent as) and the refusal named
// as `BrowserSiteRefusal`'s case, or null when the page may be read.
struct BrowserSitePolicySharedCasesFile: Decodable {
    let cases: [BrowserSitePolicySharedCase]
}

struct BrowserSitePolicySharedCase: Decodable, Sendable, CustomTestStringConvertible {
    let address: String
    let blockedSite: String?
    let blockedHostName: String?
    let refusal: String?

    var testDescription: String { address }
}
