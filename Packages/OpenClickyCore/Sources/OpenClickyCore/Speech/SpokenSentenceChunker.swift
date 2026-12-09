import Foundation

// Turns a streamed answer into sentences that can be spoken as soon as each one is
// complete, so speech starts long before the answer finishes.
//
// Pointing tags: answers may contain `[POINT:x,y:label]` or `[POINT:x,y:label:screenN]`,
// which must never be spoken. Everything from the first "[" onward is therefore held
// back until the stream ends (a tag can arrive split across many deltas, so it can't be
// recognised early). At the end, the held-back text is spoken with POINT tags removed,
// so ordinary brackets aren't lost. Because the text before a "[" can't grow any
// further, it is spoken right away, even if it doesn't end in punctuation.
//
// Sentence boundaries: ".", "!", "?" or "…" (plus any closing quotes or parentheses)
// followed by whitespace, a line break, or a full-width "。！？" (CJK text puts no space
// after them). A "." is not a boundary when:
// - it is followed directly by a non-space character ("3.5", "file.txt")
// - it ends a single letter or a dotted abbreviation ("J. Smith", "e.g. the", "U.S. Army")
// - it ends one of a few common abbreviations (`abbreviationsThatRarelyEndASentence`)
// The case of the next word is deliberately ignored: the app's persona writes in all
// lowercase, so a lowercase word after a "." is usually a new sentence.
// A boundary is also skipped if the text before it has no letters, so list numbering
// such as "1." stays attached to its item.
public struct SpokenSentenceChunker: Sendable {
    // Lowercased words that are almost always abbreviations rather than the end of a
    // sentence: titles before a name, and "vs", "etc", "approx". Compared case-insensitively.
    // Kept deliberately short: a missed split only delays speech until the next boundary,
    // and a wrong split only adds a brief pause.
    static let abbreviationsThatRarelyEndASentence: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "st", "jr", "sr", "vs", "etc", "approx",
    ]

    private static let sentenceTerminators: Set<Character> = [".", "!", "?", "…"]
    private static let fullWidthSentenceTerminators: Set<Character> = ["。", "！", "？"]
    private static let closingPunctuation: Set<Character> = ["\"", "'", "”", "’", ")"]
    private static let heldBackTextStart: Character = "["

    // Text before the first "[" that hasn't been spoken yet.
    private var unspokenText = ""
    // Everything from the first "[" onward, or nil if no "[" has arrived yet.
    private var heldBackText: String?

    public init() {}

    // Adds the next streamed delta and returns any sentences it completed.
    public mutating func appendStreamedText(_ textDelta: String) -> [String] {
        if heldBackText != nil {
            heldBackText?.append(textDelta)
            return []
        }
        guard let heldBackTextStartIndex = textDelta.firstIndex(of: Self.heldBackTextStart) else {
            unspokenText.append(textDelta)
            return takeCompleteSentences(isEndOfText: false)
        }
        unspokenText.append(contentsOf: textDelta[..<heldBackTextStartIndex])
        heldBackText = String(textDelta[heldBackTextStartIndex...])
        // Nothing more will ever be added before the "[", so all of it can be spoken.
        return takeCompleteSentences(isEndOfText: true)
    }

    // Call when the stream has ended. Returns the remaining sentences, with POINT tags removed.
    public mutating func finishStream() -> [String] {
        if let heldBackText {
            unspokenText.append(Self.removingPointTags(from: heldBackText))
            self.heldBackText = nil
        }
        return takeCompleteSentences(isEndOfText: true)
    }

    // Ends the stream like `finishStream`, but returns the held-back text (everything from
    // the first "[", or nil if none arrived) as it streamed in instead of speaking it, for
    // a caller that reads directives in it (`AgentReplyStreamParser`).
    mutating func finishStreamReturningHeldBackText() -> (remainingSentences: [String], heldBackText: String?) {
        let unspokenHeldBackText = heldBackText
        heldBackText = nil
        return (takeCompleteSentences(isEndOfText: true), unspokenHeldBackText)
    }

    // Removes complete `[POINT:…]` tags, and an unterminated one cut off by the end of the
    // stream. In any case, like the JOB tag and the recall block's stripping.
    static func removingPointTags(from text: String) -> String {
        text
            .replacing(/\[POINT:[^\]]*\]/.ignoresCase(), with: "")
            .replacing(/\[POINT:[^\]]*$/.ignoresCase(), with: "")
    }

    private mutating func takeCompleteSentences(isEndOfText: Bool) -> [String] {
        let characters = Array(unspokenText)
        var sentences: [String] = []
        var sentenceStartIndex = 0
        var characterIndex = 0

        func emitSentence(endingBefore sentenceEndIndex: Int) {
            let sentence = String(characters[sentenceStartIndex..<sentenceEndIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty {
                sentences.append(sentence)
            }
            sentenceStartIndex = sentenceEndIndex
        }

        while characterIndex < characters.count {
            let character = characters[characterIndex]

            if character.isNewline || Self.fullWidthSentenceTerminators.contains(character) {
                let sentenceEndIndex = characterIndex + 1
                if Self.containsLetter(characters[sentenceStartIndex..<sentenceEndIndex]) {
                    emitSentence(endingBefore: sentenceEndIndex)
                }
                characterIndex = sentenceEndIndex
                continue
            }

            guard Self.sentenceTerminators.contains(character) else {
                characterIndex += 1
                continue
            }

            // Include runs like "?!", "..." and a closing quote or parenthesis.
            var sentenceEndIndex = characterIndex + 1
            while sentenceEndIndex < characters.count,
                  Self.sentenceTerminators.contains(characters[sentenceEndIndex]) || Self.closingPunctuation.contains(characters[sentenceEndIndex]) {
                sentenceEndIndex += 1
            }

            switch boundaryDecision(
                characters: characters,
                terminatorIndex: characterIndex,
                sentenceStartIndex: sentenceStartIndex,
                sentenceEndIndex: sentenceEndIndex,
                isEndOfText: isEndOfText
            ) {
            case .boundary:
                emitSentence(endingBefore: sentenceEndIndex)
            case .notBoundary:
                break
            case .needsMoreText:
                unspokenText = String(characters[sentenceStartIndex...])
                return sentences
            }
            characterIndex = sentenceEndIndex
        }

        if isEndOfText {
            emitSentence(endingBefore: characters.count)
            unspokenText = ""
        } else {
            unspokenText = String(characters[sentenceStartIndex...])
        }
        return sentences
    }

    private enum BoundaryDecision {
        case boundary
        case notBoundary
        // The decision depends on characters that haven't streamed in yet.
        case needsMoreText
    }

    private func boundaryDecision(
        characters: [Character],
        terminatorIndex: Int,
        sentenceStartIndex: Int,
        sentenceEndIndex: Int,
        isEndOfText: Bool
    ) -> BoundaryDecision {
        guard Self.containsLetter(characters[sentenceStartIndex..<sentenceEndIndex]) else {
            return .notBoundary
        }
        guard sentenceEndIndex < characters.count else {
            return isEndOfText ? .boundary : .needsMoreText
        }
        guard characters[sentenceEndIndex].isWhitespace else {
            return .notBoundary
        }
        guard characters[terminatorIndex] == "." else {
            return .boundary
        }
        if characters[sentenceEndIndex].isNewline {
            // A line break ends the sentence whatever word came before the ".".
            return .boundary
        }
        if Self.isAbbreviation(wordEndingAt: terminatorIndex, in: characters) {
            return .notBoundary
        }
        return .boundary
    }

    // Looks at the word directly before the "." at `periodIndex`.
    private static func isAbbreviation(wordEndingAt periodIndex: Int, in characters: [Character]) -> Bool {
        var wordStartIndex = periodIndex
        while wordStartIndex > 0, !characters[wordStartIndex - 1].isWhitespace {
            wordStartIndex -= 1
        }
        let word = String(characters[wordStartIndex..<periodIndex])
        let isSingleLetter = word.count == 1 && word.first?.isLetter == true
        let isDottedAbbreviation = word.contains(".") && word.allSatisfy { $0.isLetter || $0 == "." }
        return isSingleLetter || isDottedAbbreviation || abbreviationsThatRarelyEndASentence.contains(word.lowercased())
    }

    private static func containsLetter(_ characters: ArraySlice<Character>) -> Bool {
        characters.contains { $0.isLetter }
    }
}
