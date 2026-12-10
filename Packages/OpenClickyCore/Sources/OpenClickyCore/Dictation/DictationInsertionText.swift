import Foundation

// Fits a dictated transcript to the text it's typed next to.
//
// Apple's recognizer writes every utterance as a sentence of its own: capital first,
// full stop last ("Some apples."). Typed after "I want to buy" that reads wrong, so the
// text just before the insertion point decides:
//
// - Spacing: a space goes in front when the character right before the insertion point
//   is neither whitespace nor an opening bracket or quote ("buy" + "some", but "(" +
//   "some" and " " + "some").
// - Sentence start (nothing before, a line break, or . ! ? and the like): the first
//   letter is capitalised; the full stop stays.
// - Mid-sentence (a letter, digit, comma, semicolon or dash before): the recognizer's
//   capital on an ordinary first word is lowered, and its full stop is dropped, since the
//   dictation most likely continues the sentence. "I" and words with more capitals
//   ("NASA", "iPhone") are left alone. A name at the start ("Paris is …") is lowered
//   too: the recognizer's capital can't be told apart from a name's.
// - Anything else (a colon, a closing quote, a symbol) leaves the transcript as it is.
//
// The app reads the text with Accessibility. When it can't be read, nothing is
// changed: guessing a space or a case could only make it worse.
public enum DictationInsertionText {
    // How much text before the insertion point the app reads. Enough to step back over
    // the spaces and line break between two sentences to the mark that ended the first;
    // a run of blank space longer than this counts as a break, like a line break.
    public static let precedingContextCharacterCount = 16

    // Characters after which a word follows with no space: opening brackets and
    // opening quotes.
    static let openingCharacters: Set<Character> = ["(", "[", "{", "<", "“", "‘", "«", "‹", "„", "¿", "¡"]

    // Marks that end a sentence, in the scripts the recognizer can write.
    static let sentenceEndingCharacters: Set<Character> = [".", "!", "?", "…", "。", "！", "？"]

    // Marks after which the sentence goes on.
    static let midSentencePunctuationCharacters: Set<Character> = [",", ";", "-", "–", "—", "、", "，"]

    // "I" and its contractions are capitalised mid-sentence too.
    static let alwaysCapitalisedFirstWords: Set<String> = ["I", "I'm", "I’m", "I'll", "I’ll", "I've", "I’ve", "I'd", "I’d"]

    // The text to type for `transcript`. `textBeforeInsertionPoint` is up to
    // `precedingContextCharacterCount` characters right before the insertion point (the
    // start of the selection, which the paste replaces): "" at the start of the text, nil
    // if it couldn't be read.
    public static func textToInsert(transcript: String, textBeforeInsertionPoint: String?) -> String {
        let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranscript.isEmpty, let textBeforeInsertionPoint else { return trimmedTranscript }

        let adjustedTranscript: String
        switch sentencePosition(after: textBeforeInsertionPoint) {
        case .sentenceStart:
            adjustedTranscript = capitalisingFirstLetter(of: trimmedTranscript)
        case .midSentence:
            adjustedTranscript = removingRecognizerFullStop(from: loweringRecognizerCapital(of: trimmedTranscript))
        case .unknown:
            adjustedTranscript = trimmedTranscript
        }

        guard let characterBeforeInsertionPoint = textBeforeInsertionPoint.last,
              !characterBeforeInsertionPoint.isWhitespace,
              !openingCharacters.contains(characterBeforeInsertionPoint) else {
            return adjustedTranscript
        }
        return " " + adjustedTranscript
    }

    enum SentencePosition: Equatable {
        case sentenceStart
        case midSentence
        case unknown
    }

    static func sentencePosition(after textBeforeInsertionPoint: String) -> SentencePosition {
        guard let lastVisibleCharacterIndex = textBeforeInsertionPoint.lastIndex(where: { !$0.isWhitespace }) else {
            // Nothing, or only blank space, before the insertion point.
            return .sentenceStart
        }
        let blankSpaceAfterLastVisibleCharacter = textBeforeInsertionPoint[textBeforeInsertionPoint.index(after: lastVisibleCharacterIndex)...]
        if blankSpaceAfterLastVisibleCharacter.contains(where: \.isNewline) {
            return .sentenceStart
        }

        let lastVisibleCharacter = textBeforeInsertionPoint[lastVisibleCharacterIndex]
        if sentenceEndingCharacters.contains(lastVisibleCharacter) {
            return .sentenceStart
        }
        if lastVisibleCharacter.isLetter || lastVisibleCharacter.isNumber
            || midSentencePunctuationCharacters.contains(lastVisibleCharacter) {
            return .midSentence
        }
        return .unknown
    }

    private static func capitalisingFirstLetter(of text: String) -> String {
        guard let firstCharacter = text.first, firstCharacter.isLowercase else { return text }
        let uppercasedFirstCharacter = String(firstCharacter).uppercased()
        // ß would otherwise become "SS".
        guard uppercasedFirstCharacter.count == 1 else { return text }
        return uppercasedFirstCharacter + text.dropFirst()
    }

    // Lowers the capital the recognizer put on the first word, when that word has
    // just the one capital (so "NASA" and "iPhone" keep theirs) and isn't "I".
    private static func loweringRecognizerCapital(of text: String) -> String {
        let firstWord = text.prefix { !$0.isWhitespace }
            .trimmingCharacters(in: .punctuationCharacters.subtracting(CharacterSet(charactersIn: "'’")))
        guard let firstCharacter = firstWord.first,
              firstCharacter.isUppercase,
              !firstWord.dropFirst().contains(where: \.isUppercase),
              !alwaysCapitalisedFirstWords.contains(firstWord),
              let firstCharacterOfText = text.first, firstCharacterOfText == firstCharacter else {
            return text
        }
        return String(firstCharacter).lowercased() + text.dropFirst()
    }

    // Drops one closing full stop, but not an ellipsis, and not ? or !, which the user
    // meant.
    private static func removingRecognizerFullStop(from text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        return String(text.dropLast())
    }
}
