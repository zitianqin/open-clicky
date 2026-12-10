import Foundation

// The text of a streamed reply that can be shown as it arrives, for `AgentReplyStreamParser`.
//
// Speech holds back everything from the first "[" until the reply ends, which is fine
// for a spoken sentence but would leave a typed answer stuck on screen. So this holds
// back only text that could still become a directive tag: a "[" followed by a prefix of
// `[NEXT:`, `[POINT:` or `[JOB:` (any case). Once the text can no longer be one, it is
// shown, so "[Cmd] + S" streams like any other text. Line breaks are kept.
//
// It removes tags the same way the parser's end-of-reply reading does, so what is shown
// never holds a tag or a brief:
// - `[JOB:` hides everything from it to the end of the reply, wherever it appears,
//   even inside another tag (the parser cuts the reply at the first one);
// - `[NEXT:…]` is hidden up to its first unescaped "]", or up to the end of its line
//   when it is cut off there ("\" escapes the next character, as in the grammar);
// - `[POINT:…]` is hidden up to its first "]", or to the end of the reply.
struct DisplayableReplyTextFilter: Sendable {
    private enum DirectiveTagKind: Sendable {
        case next
        case point
    }

    private enum FilterState: Sendable {
        // Showing text as it arrives.
        case showingText
        // Holding back a "[" and what followed it, while it is still a prefix of a tag opening.
        case holdingPossibleTagOpening(String)
        // Inside a NEXT or POINT tag, which is hidden. `lastCharactersSeen` is the end of
        // the tag's text so far, just long enough to notice a `[JOB:` inside it.
        case insideTag(DirectiveTagKind, lastCharactersSeen: String, isEscapingNextCharacter: Bool)
        // At or after a `[JOB:` tag: nothing more is shown.
        case insideJobDirective
    }

    private static let tagOpeningStart: Character = "["
    private static let tagOpenings = [
        AgentReplyStreamParser.jobTagOpening,
        AgentReplyStreamParser.nextTagOpening,
        AgentReplyStreamParser.pointTagOpening,
    ]

    private var filterState = FilterState.showingText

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
                    displayableText.append(character)
                }

            case .holdingPossibleTagOpening(let heldBackText):
                let possibleTagOpening = heldBackText + String(character)
                let uppercasedPossibleTagOpening = possibleTagOpening.uppercased()
                if uppercasedPossibleTagOpening == AgentReplyStreamParser.jobTagOpening {
                    filterState = .insideJobDirective
                } else if uppercasedPossibleTagOpening == AgentReplyStreamParser.nextTagOpening {
                    filterState = .insideTag(.next, lastCharactersSeen: "", isEscapingNextCharacter: false)
                } else if uppercasedPossibleTagOpening == AgentReplyStreamParser.pointTagOpening {
                    filterState = .insideTag(.point, lastCharactersSeen: "", isEscapingNextCharacter: false)
                } else if Self.tagOpenings.contains(where: { $0.hasPrefix(uppercasedPossibleTagOpening) }) {
                    filterState = .holdingPossibleTagOpening(possibleTagOpening)
                } else {
                    // Not a tag after all: show the "[" and read what followed it again,
                    // since that may itself start a tag ("[[POINT:…").
                    displayableText.append(Self.tagOpeningStart)
                    filterState = .showingText
                    charactersToRead = Array(possibleTagOpening.dropFirst())[...] + charactersToRead
                }

            case .insideTag(let directiveTagKind, let lastCharactersSeen, let isEscapingNextCharacter):
                let updatedLastCharactersSeen = String((lastCharactersSeen + String(character)).suffix(AgentReplyStreamParser.jobTagOpening.count))
                if updatedLastCharactersSeen.uppercased() == AgentReplyStreamParser.jobTagOpening {
                    filterState = .insideJobDirective
                    continue
                }
                switch directiveTagKind {
                case .next where character.isNewline:
                    // A NEXT tag must close on its own line, even after a "\"; the line
                    // break is outside it.
                    filterState = .showingText
                    displayableText.append(character)
                case .next where isEscapingNextCharacter:
                    filterState = .insideTag(.next, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                case .next where character == AgentReplyStreamParser.titleEscapeCharacter:
                    filterState = .insideTag(.next, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: true)
                case .next, .point:
                    if character == AgentReplyStreamParser.tagClosing {
                        filterState = .showingText
                    } else {
                        filterState = .insideTag(directiveTagKind, lastCharactersSeen: updatedLastCharactersSeen, isEscapingNextCharacter: false)
                    }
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
}
