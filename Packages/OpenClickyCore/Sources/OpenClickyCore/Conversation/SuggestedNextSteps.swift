import Foundation

// The 2–3 things the user might say next, which the agent writes in a `[NEXT:…]` tag at
// the end of its answer (grammar in `AgentReplyStreamParser`). The app shows each one as
// a button that sends its text as the user's next message, so what is shown is exactly
// what is sent: an item that doesn't fit is dropped, never cut short.
public enum SuggestedNextSteps {
    // Two or three keep the row of suggestions a quick glance, and the prompt asks for
    // that many; anything past three is dropped.
    public static let maximumSuggestedNextStepCount = 3
    // A suggestion is a short thing the user would say, not a paragraph: 80 characters
    // is a long spoken sentence and still fits one button on a couple of lines. A
    // longer item is dropped rather than truncated, because a cut-off button would send
    // text the user never saw.
    public static let maximumSuggestedNextStepCharacterCount = 80
    static let itemSeparator: Character = "|"

    // Format characters that change how text renders but carry meaning in some scripts
    // and emoji, so they stay: zero width non-joiner (Persian, Indic scripts) and zero
    // width joiner (Indic scripts, emoji sequences such as a family). Every other format
    // character, including bidi overrides, isolates and marks, is removed: none belongs
    // in a short suggestion, and an override could make a button read differently from
    // the text it sends.
    private static let formatCharactersKeptInSuggestions: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    // Removes every `[NEXT:…]` tag from `text` and returns what is left, plus the items
    // of the first tag that closes on its own line (nil if none does). A tag that the
    // end of its line or of `text` cuts off is removed up to there, so it is never spoken
    // or shown, and gives no suggestions.
    static func removingNextTags(from text: Substring) -> (textWithoutNextTags: String, writtenItems: [String]?) {
        var textWithoutNextTags = ""
        var writtenItems: [String]?
        var remainingText = text
        while let nextTagRange = remainingText.range(of: AgentReplyStreamParser.nextTagOpening, options: .caseInsensitive) {
            textWithoutNextTags += remainingText[..<nextTagRange.lowerBound]
            let textAfterTagOpening = remainingText[nextTagRange.upperBound...]
            if let escapedTagBody = AgentReplyStreamParser.readEscapedTagBody(from: textAfterTagOpening, fieldSeparator: itemSeparator) {
                if writtenItems == nil {
                    writtenItems = escapedTagBody.fields
                }
                remainingText = textAfterTagOpening[textAfterTagOpening.index(after: escapedTagBody.tagClosingIndex)...]
            } else {
                // Cut off: drop it up to the line break, which stays (it is outside the tag).
                let lineEndIndex = textAfterTagOpening.firstIndex(where: \.isNewline) ?? textAfterTagOpening.endIndex
                remainingText = textAfterTagOpening[lineEndIndex...]
            }
        }
        textWithoutNextTags += remainingText
        return (textWithoutNextTags, writtenItems)
    }

    // The items as they are shown and sent: directive tags removed; line breaks, control
    // characters and runs of whitespace turned into single spaces; format characters
    // removed (see `formatCharactersKeptInSuggestions`); trimmed. Empty items, items
    // longer than `maximumSuggestedNextStepCharacterCount` and later duplicates that
    // differ only in case are dropped, then at most `maximumSuggestedNextStepCount` are kept.
    static func cleaned(_ writtenItems: [String]?) -> [String] {
        var cleanedItems: [String] = []
        var seenComparisonKeys = Set<String>()
        for writtenItem in writtenItems ?? [] {
            guard cleanedItems.count < maximumSuggestedNextStepCount else { break }
            let cleanedItem = cleanedItem(writtenItem)
            guard !cleanedItem.isEmpty,
                  cleanedItem.count <= maximumSuggestedNextStepCharacterCount,
                  seenComparisonKeys.insert(cleanedItem.folding(options: [.caseInsensitive], locale: nil)).inserted
            else { continue }
            cleanedItems.append(cleanedItem)
        }
        return cleanedItems
    }

    private static func cleanedItem(_ writtenItem: String) -> String {
        var itemScalars = String.UnicodeScalarView()
        for scalar in JobRecallBlock.removingDirectiveTags(from: writtenItem).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator:
                // Keeps the words on either side apart.
                itemScalars.append(" ")
            case .format where !formatCharactersKeptInSuggestions.contains(scalar):
                continue
            default:
                itemScalars.append(scalar)
            }
        }
        return String(itemScalars)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
