import Foundation

// The one way third-party text (a web page's selection, a document, a window title) is
// quoted into a chat turn's context, where the chat can start and cancel jobs: each part
// cut to size, its directive tags removed, its invisible characters shown, then the whole
// part written as one JSON line that can't open or close a fence.
//
// `ScreenContextBlock` and `CalendarAgendaQuoting` use all of it. `JobRecallBlock` and
// `JobAbilitiesBlock` write their lines with `quotedLine` and remove tags with the same
// stripper, but don't show invisible characters or cap by scalars: their text is model-
// or user-written titles, names and details the chat refers to by name, and showing
// invisible characters there would change what it reads.
enum UntrustedTextQuoting {
    // Text is first cut to this many times its cap, before anything scans it: every later
    // step is linear in what is left (tag removal is linear per pass), so a selection of
    // megabytes costs no more than one at the cap. Twice the cap leaves room for a part
    // that is up to half directive tags to still fill its cap once they're removed; one
    // that is more than that is marked truncated anyway.
    static let preCutMultipleOfCap = 2
    // One pass removes every tag; another is needed only where removing one joined the
    // text around it into a new one ("[JO[POINT:x]B:…]"), which ordinary text never does.
    // A few allow for accidental overlaps; text needing more is built to get past the
    // stripper, so it is left out rather than scanned again and again (each pass is a
    // full scan, so unbounded nesting would make this quadratic).
    static let maximumDirectiveTagRemovalPassCount = 4
    // Shown to the chat in place of a part that was left out for that reason.
    static let leftOutForNestedTagsReason = "it hides directive tags inside one another"
    // JSON's `\uXXXX` escape always has four hexadecimal digits.
    static let jsonUnicodeEscapeHexadecimalDigitCount = 4
    // Invisible characters kept as they are: line breaks and tabs lay text out (the JSON
    // encoder escapes them anyway), and the zero-width joiner and non-joiner are needed by
    // emoji and by scripts such as Persian and the Indic scripts. Every other format,
    // control, line separator and paragraph separator character is written as `\u{XXXX}`
    // (`JobApprovalCardText.showingInvisibleScalars`), so a bidi override can't make
    // quoted text read differently from what it is.
    static let keptInvisibleScalars: Set<Unicode.Scalar> = Set<Unicode.Scalar>(["\n", "\r", "\t"]).union(joinerScalars)
    // The zero-width non-joiner and joiner: invisible, but part of how emoji ("👩‍💻") and
    // scripts such as Persian and the Indic scripts are spelled, so every path that shows
    // or speaks third-party text keeps them as they are.
    static let joinerScalars: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    struct QuotedPart: Equatable {
        // Empty when left out.
        let text: String
        let isTruncated: Bool
        let isLeftOut: Bool
        // How much work removing the tags took, for tests: the size of the text scanned
        // and the number of passes over it.
        let scannedUnicodeScalarCount: Int
        let directiveTagRemovalPassCount: Int
    }

    // A part capped at `maximumUnicodeScalarCount` (whole characters only, so a single
    // character made of thousands of combining marks counts at its real size), with
    // invisible characters shown and tags removed, in that order: escaping afterwards
    // could turn a tag the removal didn't see into a plain one ("[NEXT:" then U+E0020
    // becomes "[NEXT:\u{E0020}"). Tags are removed before the final cap, so a tag cut by
    // the cap can't survive in part; one cut by the pre-cut is still removed, since an
    // unclosed tag is removed up to its line's end.
    static func quotedPart(_ untrustedText: String, maximumUnicodeScalarCount: Int) -> QuotedPart {
        let preCut = wholeCharacterPrefix(of: untrustedText, maximumUnicodeScalarCount: maximumUnicodeScalarCount * preCutMultipleOfCap)
        let shownText = JobApprovalCardText.showingInvisibleScalars(in: preCut.text, keeping: keptInvisibleScalars)
        let scannedUnicodeScalarCount = shownText.unicodeScalars.count
        let tagRemoval = JobRecallBlock.removingDirectiveTags(from: shownText, maximumPassCount: maximumDirectiveTagRemovalPassCount)
        guard let textWithoutTags = tagRemoval.remainingText else {
            return QuotedPart(
                text: "",
                isTruncated: false,
                isLeftOut: true,
                scannedUnicodeScalarCount: scannedUnicodeScalarCount,
                directiveTagRemovalPassCount: tagRemoval.removalPassCount
            )
        }
        let finalCut = wholeCharacterPrefix(of: textWithoutTags, maximumUnicodeScalarCount: maximumUnicodeScalarCount)
        return QuotedPart(
            text: finalCut.text,
            isTruncated: preCut.isTruncated || finalCut.isTruncated,
            isLeftOut: false,
            scannedUnicodeScalarCount: scannedUnicodeScalarCount,
            directiveTagRemovalPassCount: tagRemoval.removalPassCount
        )
    }

    // The longest run of whole characters from the start whose Unicode scalars number at
    // most `maximumUnicodeScalarCount`. Stops at the cap, so a long text costs no more
    // than the cap (plus the one character that crosses it).
    static func wholeCharacterPrefix(of text: String, maximumUnicodeScalarCount: Int) -> (text: String, isTruncated: Bool) {
        var keptUnicodeScalarCount = 0
        for characterIndex in text.indices {
            keptUnicodeScalarCount += text[characterIndex].unicodeScalars.count
            if keptUnicodeScalarCount > maximumUnicodeScalarCount {
                return (String(text[..<characterIndex]), true)
            }
        }
        return (text, false)
    }

    // One value as one JSON line, keys sorted so the same value always gives the same text,
    // with `neutralisingFenceAndLineBreaks` applied.
    static func quotedLine(_ value: some Encodable) throws -> String {
        let quotedLineEncoder = JSONEncoder()
        quotedLineEncoder.outputFormatting = [.sortedKeys]
        return neutralisingFenceAndLineBreaks(in: String(decoding: try quotedLineEncoder.encode(value), as: UTF8.self))
    }

    // For an encoded JSON line, where these can only occur inside strings, so their escapes
    // decode to the same text. Every "<" becomes `<`, so no `<openclicky_…>` fence,
    // opening or closing, can come from quoted text (JSON's "/" escape alone stops only
    // closing ones). The line separators the encoder leaves raw (U+2028, U+2029 and NEL,
    // U+0085) are escaped, so a part stays on its one line.
    static func neutralisingFenceAndLineBreaks(in encodedLine: String) -> String {
        var neutralisedLine = ""
        for unicodeScalar in encodedLine.unicodeScalars {
            switch unicodeScalar {
            case "<", "\u{2028}", "\u{2029}", "\u{0085}":
                let hexadecimalValue = String(unicodeScalar.value, radix: 16)
                neutralisedLine += "\\u" + String(repeating: "0", count: jsonUnicodeEscapeHexadecimalDigitCount - hexadecimalValue.count) + hexadecimalValue
            default:
                neutralisedLine.unicodeScalars.append(unicodeScalar)
            }
        }
        return neutralisedLine
    }
}
