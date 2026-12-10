import Foundation

// The text of a streamed reply that can be shown as it arrives, for `AgentReplyStreamParser`.
//
// Speech holds back everything from the first "[" until the reply ends, which is fine
// for a spoken sentence but would leave a typed answer stuck on screen. So this holds
// back only text that could still become a directive tag: a "[" followed by a prefix of
// `[NEXT:`, `[POINT:` or `[JOB:` (any case). Once the text can no longer be one, it is
// shown, so "[Cmd] + S" streams like any other text. Line breaks are kept.
//
// It hides tags the way the end-of-reply reading removes them
// (`AgentReplyStreamParser.answerText(ofReplyText:)`, held equal by a test), so what is
// shown never holds a tag or a brief:
// - `[JOB:` hides everything from it to the end of the reply, wherever it appears,
//   even inside another tag (the parser cuts the reply at the first one);
// - `[NEXT:…]` is hidden up to its first unescaped "]", or up to the end of its line
//   when it is cut off there ("\" escapes the next character, as in the grammar);
// - `[POINT:…]` is hidden up to its first "]" that doesn't close a NEXT tag inside it,
//   or to the end of the reply;
// - a hidden NEXT or POINT tag is replaced as `textReplacingRemovedTag(after:)` says,
//   so the text on its two sides can't join into a new tag.
struct DisplayableReplyTextFilter: Sendable {
    private enum HiddenTagKind: Sendable {
        case next
        case point
        // A NEXT tag inside a POINT tag: when it ends, the POINT tag goes on.
        case nextInsidePoint
    }

    private enum FilterState: Sendable {
        // Showing text as it arrives.
        case showingText
        // Holding back a "[" and what followed it, while it is still a prefix of a tag opening.
        case holdingPossibleTagOpening(String)
        // Inside a NEXT or POINT tag, which is hidden. `lastCharactersSeen` is the end of
        // the tag's text so far, just long enough to notice a `[JOB:` inside it, or a
        // `[NEXT:` inside a POINT tag.
        case insideTag(HiddenTagKind, lastCharactersSeen: String, isEscapingNextCharacter: Bool)
        // At or after a `[JOB:` tag: nothing more is shown.
        case insideJobDirective
    }

    private static let tagOpeningStart: Character = "["
    private static let tagOpenings = [
        AgentReplyStreamParser.jobTagOpening,
        AgentReplyStreamParser.nextTagOpening,
        AgentReplyStreamParser.pointTagOpening,
    ]
    // Enough of a tag's text to recognise any tag opening that ends at its last character.
    private static let lastCharactersSeenLength = tagOpenings.map(\.count).max() ?? 0

    private var filterState = FilterState.showingText
    // The last character shown, across deltas, to decide what replaces a hidden tag.
    private var lastShownCharacter: Character?

    // Returns the part of `textDelta` (plus anything held back before it) that can be
    // shown now.
    mutating func appendStreamedText(_ textDelta: String) -> String {
        var displayableText = ""
        var charactersToRead = Array(textDelta)[...]
        while let character = charactersToRead.popFirst() {
            switch filterState {
            case .showingText:
                if character == Self.tagOpeningStart {
                    filterState = .holdingPossibleTagOpening(String(character))
                } else {
                    show(String(character), appendingTo: &displayableText)
                }

            case .holdingPossibleTagOpening(let heldBackText):
                let possibleTagOpening = heldBackText + String(character)
                if Self.isText(possibleTagOpening, theTagOpening: AgentReplyStreamParser.jobTagOpening) {
                    filterState = .insideJobDirective
                } else if Self.isText(possibleTagOpening, theTagOpening: AgentReplyStreamParser.nextTagOpening) {
                    startHidingTag(.next, appendingTo: &displayableText)
                } else if Self.isText(possibleTagOpening, theTagOpening: AgentReplyStreamParser.pointTagOpening) {
                    startHidingTag(.point, appendingTo: &displayableText)
                } else if Self.tagOpenings.contains(where: { tagOpening in Self.doesTagOpening(tagOpening, startWith: possibleTagOpening) }) {
                    filterState = .holdingPossibleTagOpening(possibleTagOpening)
                } else {
                    // Not a tag after all: show the "[" and read what followed it again,
                    // since that may itself start a tag ("[[POINT:…").
                    show(String(Self.tagOpeningStart), appendingTo: &displayableText)
                    filterState = .showingText
                    charactersToRead = Array(possibleTagOpening.dropFirst())[...] + charactersToRead
                }

            case .insideTag(let hiddenTagKind, let lastCharactersSeen, let isEscapingNextCharacter):
                let updatedLastCharactersSeen = String((lastCharactersSeen + String(character)).suffix(Self.lastCharactersSeenLength))
                if Self.doesText(updatedLastCharactersSeen, endWithTagOpening: AgentReplyStreamParser.jobTagOpening) {
                    filterState = .insideJobDirective
                    continue
                }
                switch hiddenTagKind {
                case .next where character.isNewline:
                    // A NEXT tag must close on its own line, even after a "\"; the line
                    // break is outside it.
                    filterState = .showingText
                    show(String(character), appendingTo: &displayableText)
                case .nextInsidePoint where character.isNewline:
                    // The line break ends the NEXT tag but is still inside the POINT tag.
                    filterState = .insideTag(.point, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                case .next where isEscapingNextCharacter, .nextInsidePoint where isEscapingNextCharacter:
                    filterState = .insideTag(hiddenTagKind, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                case .next where character == AgentReplyStreamParser.titleEscapeCharacter,
                     .nextInsidePoint where character == AgentReplyStreamParser.titleEscapeCharacter:
                    filterState = .insideTag(hiddenTagKind, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: true)
                case .next where character == AgentReplyStreamParser.tagClosing:
                    filterState = .showingText
                case .nextInsidePoint where character == AgentReplyStreamParser.tagClosing:
                    filterState = .insideTag(.point, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                case .point where character == AgentReplyStreamParser.tagClosing:
                    filterState = .showingText
                case .point where Self.doesText(updatedLastCharactersSeen, endWithTagOpening: AgentReplyStreamParser.nextTagOpening):
                    // Its "]" doesn't end the POINT tag, as at the end of the reply.
                    filterState = .insideTag(.nextInsidePoint, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                case .next, .nextInsidePoint, .point:
                    filterState = .insideTag(hiddenTagKind, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                }

            case .insideJobDirective:
                return displayableText
            }
        }
        return displayableText
    }

    // Call when the reply has ended. Returns the held-back text that turned out not to
    // be a tag: an opening cut off by the end of the reply ("see [P") is plain text, as
    // it is when spoken.
    mutating func finishStream() -> String {
        if case .holdingPossibleTagOpening(let heldBackText) = filterState {
            return heldBackText
        }
        return ""
    }

    private mutating func startHidingTag(_ hiddenTagKind: HiddenTagKind, appendingTo displayableText: inout String) {
        show(AgentReplyStreamParser.textReplacingRemovedTag(after: lastShownCharacter), appendingTo: &displayableText)
        filterState = .insideTag(hiddenTagKind, lastCharactersSeen: "", isEscapingNextCharacter: false)
    }

    private mutating func show(_ shownText: String, appendingTo displayableText: inout String) {
        displayableText += shownText
        lastShownCharacter = shownText.last ?? lastShownCharacter
    }

    // The end-of-reply reading finds tag openings with `.caseInsensitive`, so the filter
    // compares the same way: `uppercased()` would also match characters that search
    // doesn't (the dotless "ı" uppercases to "I"), hiding a tag that is then spoken.
    private static func isText(_ text: String, theTagOpening tagOpening: String) -> Bool {
        text.compare(tagOpening, options: .caseInsensitive) == .orderedSame
    }

    private static func doesTagOpening(_ tagOpening: String, startWith text: String) -> Bool {
        tagOpening.range(of: text, options: [.caseInsensitive, .anchored]) != nil
    }

    private static func doesText(_ text: String, endWithTagOpening tagOpening: String) -> Bool {
        text.range(of: tagOpening, options: [.caseInsensitive, .anchored, .backwards]) != nil
    }
}
