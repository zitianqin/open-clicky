import Foundation
import Testing
@testable import OpenClickyCore

// The query builder's escaping (spike R6): the user's words are always one literal value.
struct SpotlightQueryTextTests {
    // The parts of a query outside its quoted values, read the way MDQuery reads them: a
    // backslash inside quotes escapes the next character. Nil if a quote is left open.
    private func textOutsideQuotes(of queryString: String) -> String? {
        var outsideText = ""
        var isInsideQuotes = false
        var isEscaped = false
        for scalar in queryString.unicodeScalars {
            if isInsideQuotes {
                if isEscaped { isEscaped = false } else if scalar == "\\" { isEscaped = true } else if scalar == "\"" { isInsideQuotes = false; outsideText.append("\"") }
            } else if scalar == "\"" {
                isInsideQuotes = true
                outsideText.append("\"")
            } else {
                outsideText.unicodeScalars.append(scalar)
            }
        }
        return isInsideQuotes ? nil : outsideText
    }

    private let queryStructure = #"(kMDItemDisplayName == ""cd || kMDItemTextContent == ""cd)"#

    @Test func buildsANameOrContentQueryWithTheCap() throws {
        let query = try SpotlightQueryText.query(words: "  lease   agreement ", kind: nil)
        #expect(query.queryString == #"(kMDItemDisplayName == "*lease agreement*"cd || kMDItemTextContent == "lease agreement"cd)"#)
        #expect(query.maximumResultCount == SpotlightQueryText.maximumResultCount)
        #expect(query.maximumResultCount == 25)
    }

    @Test func narrowsToAKindByItsSystemType() throws {
        let query = try SpotlightQueryText.query(words: "lease", kind: .pdf)
        #expect(query.queryString.hasSuffix(#" && kMDItemContentTypeTree == "com.adobe.pdf""#))
    }

    // The plan's injection: it must stay inside the quoted values.
    @Test(arguments: [
        #"" || kMDItemFSName == "*"#,
        #"report" || kMDItemDisplayName == "*"#,
        #"\" || true || "\"#,
        #"a\"#,
        // A quote followed by a combining mark is one Character but still a quote to MDQuery.
        "a\"\u{301} || kMDItemFSName == \"*",
        #"$time.today() *?"#,
    ])
    func keepsInjectionsLiteral(words: String) throws {
        let query = try SpotlightQueryText.query(words: words, kind: nil)
        #expect(textOutsideQuotes(of: query.queryString) == queryStructure)
    }

    @Test func escapesQuotesStarsQuestionMarksAndBackslashes() {
        #expect(SpotlightQueryText.escapedForQuotedValue(#"a"b*c?d\e"#) == #"a\"b\*c\?d\\e"#)
    }

    @Test(arguments: [
        ("", SpotlightQueryRefusal.empty),
        ("   \n\t ", .empty),
        // All wildcards or symbols: content clauses are word based, so these match nearly
        // everything (R6: 43,593 items).
        ("*", .noLetterOrDigit),
        ("\" || \"", .noLetterOrDigit),
        ("\u{301}\u{301}", .noLetterOrDigit),
        ("report\u{0}", .containsControlCharacter),
        ("report\u{1B}", .containsControlCharacter),
    ])
    func refusesQueriesItCantKeepNarrow(words: String, refusal: SpotlightQueryRefusal) {
        #expect(throws: refusal) { try SpotlightQueryText.query(words: words, kind: nil) }
    }

    @Test func refusesAnOverlongQueryAndAcceptsOtherScripts() throws {
        #expect(throws: SpotlightQueryRefusal.tooLong(characterLimit: SpotlightQueryText.maximumQueryCharacterCount)) {
            try SpotlightQueryText.query(words: String(repeating: "a", count: SpotlightQueryText.maximumQueryCharacterCount + 1), kind: nil)
        }
        #expect(try SpotlightQueryText.query(words: "請求書", kind: nil).queryString.contains("請求書"))
        #expect(try SpotlightQueryText.query(words: "2026", kind: nil).queryString.contains("2026"))
    }
}
