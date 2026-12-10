import Foundation
import UniformTypeIdentifiers

// The kinds of file `spotlight_search` can be narrowed to, each one system type, matched
// against `kMDItemContentTypeTree` (every type a file conforms to, measured in R6).
public enum SpotlightFileKind: String, CaseIterable, Hashable, Sendable {
    case pdf
    case image
    case presentation
    case spreadsheet
    case text
    case audio
    case movie

    var contentType: UTType {
        switch self {
        case .pdf: return .pdf
        case .image: return .image
        case .presentation: return .presentation
        case .spreadsheet: return .spreadsheet
        case .text: return .text
        case .audio: return .audio
        case .movie: return .movie
        }
    }
}

// A Spotlight query that is safe to run: built only by `SpotlightQueryText.query`, so the
// user's words are always escaped and the result cap always travels with the query string.
public struct SpotlightQuery: Hashable, Sendable {
    // The `MDQueryCreate` query string.
    public let queryString: String
    // Passed to `MDQuerySetMaxCount` with every query. Without it a query matching
    // everything ran 28 s and returned 914,108 items (R6).
    public let maximumResultCount: Int
}

public enum SpotlightQueryRefusal: Error, Hashable, Sendable, CustomStringConvertible {
    case empty
    case tooLong(characterLimit: Int)
    // Content clauses are word based: a query of only symbols matched 43,593 items (R6).
    case noLetterOrDigit
    case containsControlCharacter

    public var description: String {
        switch self {
        case .empty:
            return "query is empty"
        case .tooLong(let characterLimit):
            return "query is longer than \(characterLimit) characters"
        case .noLetterOrDigit:
            return "query needs at least one letter or digit"
        case .containsControlCharacter:
            return "query contains a control character"
        }
    }
}

// Builds the Spotlight query for `spotlight_search`: the words, as one literal value,
// match a file's name (anywhere in it) or its text content, ignoring case and diacritics,
// optionally narrowed to one kind. Measured in R6 against MDQuery:
// - inside a quoted value `\"`, `\*`, `\\` and `\?` each match the literal character, and
//   an unescaped `*` is a wildcard, so all four are escaped; `?` isn't a wildcard, but
//   escaping it costs nothing;
// - the injection `" || kMDItemDisplayName == "*` returned 914,112 items unescaped and 0
//   escaped;
// - an unterminated quote is accepted by `MDQueryCreate`, so the builder must never emit
//   one: every value it writes is opened and closed by the builder itself.
public enum SpotlightQueryText {
    // The tool's results, for the model to pick from (plan D11).
    public static let maximumResultCount = 25
    // Longer than any file name or phrase worth searching for, short enough to read on
    // the approval card.
    public static let maximumQueryCharacterCount = 200

    public static func query(words: String, kind: SpotlightFileKind?) throws(SpotlightQueryRefusal) -> SpotlightQuery {
        let cleanedWords = try cleaned(words)
        let escapedWords = escapedForQuotedValue(cleanedWords)
        // The name clause adds its own wildcards to match anywhere in the name; the words'
        // own stars are escaped above, so these two are the only wildcards in the query.
        var queryString = "(kMDItemDisplayName == \"*\(escapedWords)*\"cd || kMDItemTextContent == \"\(escapedWords)\"cd)"
        if let kind {
            queryString += " && kMDItemContentTypeTree == \"\(escapedForQuotedValue(kind.contentType.identifier))\""
        }
        return SpotlightQuery(queryString: queryString, maximumResultCount: maximumResultCount)
    }

    // Whitespace runs (line breaks included) become one space, then trimmed; any other
    // control character refuses the query rather than being guessed at.
    static func cleaned(_ words: String) throws(SpotlightQueryRefusal) -> String {
        var cleanedScalars = String.UnicodeScalarView()
        var previousWasWhitespace = false
        for scalar in words.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !previousWasWhitespace { cleanedScalars.append(" ") }
                previousWasWhitespace = true
                continue
            }
            previousWasWhitespace = false
            if scalar.properties.generalCategory == .control {
                throw .containsControlCharacter
            }
            cleanedScalars.append(scalar)
        }
        let cleanedWords = String(cleanedScalars).trimmingCharacters(in: .whitespaces)
        guard !cleanedWords.isEmpty else { throw .empty }
        guard cleanedWords.count <= maximumQueryCharacterCount else {
            throw .tooLong(characterLimit: maximumQueryCharacterCount)
        }
        guard containsLetterOrDigit(cleanedWords) else {
            throw .noLetterOrDigit
        }
        return cleanedWords
    }

    // Scalar by scalar, not character by character: a quote followed by a combining mark is
    // one `Character` that isn't equal to `"`, yet MDQuery still reads the quote.
    static func escapedForQuotedValue(_ text: String) -> String {
        var escapedScalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\", "\"", "*", "?":
                escapedScalars.append("\\")
                escapedScalars.append(scalar)
            default:
                escapedScalars.append(scalar)
            }
        }
        return String(escapedScalars)
    }

    // A letter (any script) or a number, by general category: marks and symbols alone
    // don't count. Also the rule for a contacts search.
    static func containsLetterOrDigit(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber:
                return true
            default:
                return false
            }
        }
    }
}
