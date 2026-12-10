import Foundation

/// The words push-to-talk's recognizer is biased towards
/// (`SFSpeechRecognitionRequest.contextualStrings`): OpenClicky's built-in
/// names plus the custom words the user adds in Settings › Voice.
public enum SpeechRecognitionVocabulary {
    /// Names the recognizer would otherwise mishear in questions about this
    /// app and its agent.
    public static let builtInWords = [
        "OpenClicky",
        "Claude",
        "Claude Code",
        "Codex",
        "Anthropic",
        "OpenAI",
        "Xcode",
        "SwiftUI",
    ]

    /// Apple's documentation for `contextualStrings` says to "limit the total
    /// number of phrases to no more than 100".
    public static let maximumContextualStringCount = 100

    /// The built-in words always fit, so the user gets the rest of Apple's
    /// limit.
    public static let maximumCustomWordCount = maximumContextualStringCount - builtInWords.count

    /// The user's words as they are saved and shown: each one with control
    /// characters and runs of whitespace (a pasted line break or tab) turned
    /// into single spaces and trimmed, empties dropped, later duplicates that
    /// differ only in case dropped (the first spelling wins), and no more than
    /// `maximumCustomWordCount`.
    public static func cleanedCustomWords(_ customWords: [String]) -> [String] {
        var cleanedWords: [String] = []
        var seenComparisonKeys = Set<String>()
        for customWord in customWords {
            guard cleanedWords.count < maximumCustomWordCount else { break }
            let cleanedWord = cleanedWord(customWord)
            guard !cleanedWord.isEmpty,
                  seenComparisonKeys.insert(caseInsensitiveComparisonKey(cleanedWord)).inserted else { continue }
            cleanedWords.append(cleanedWord)
        }
        return cleanedWords
    }

    /// What a recognition request is given: the user's cleaned words first
    /// (they're the ones the user cared enough to add), then the built-in
    /// words that aren't already there, capped at
    /// `maximumContextualStringCount`.
    public static func contextualStrings(customWords: [String]) -> [String] {
        var contextualStrings = cleanedCustomWords(customWords)
        var seenComparisonKeys = Set(contextualStrings.map(caseInsensitiveComparisonKey))
        for builtInWord in builtInWords where seenComparisonKeys.insert(caseInsensitiveComparisonKey(builtInWord)).inserted {
            contextualStrings.append(builtInWord)
        }
        return Array(contextualStrings.prefix(maximumContextualStringCount))
    }

    /// Whether `candidateWord` would add a new word to `customWords`: it isn't
    /// empty once cleaned, isn't already there in any case, and the list
    /// isn't full.
    public static func canAdd(_ candidateWord: String, to customWords: [String]) -> Bool {
        let cleanedCandidateWord = cleanedWord(candidateWord)
        guard !cleanedCandidateWord.isEmpty, customWords.count < maximumCustomWordCount else { return false }
        let candidateComparisonKey = caseInsensitiveComparisonKey(cleanedCandidateWord)
        return !customWords.contains { caseInsensitiveComparisonKey($0) == candidateComparisonKey }
    }

    private static func cleanedWord(_ word: String) -> String {
        word.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func caseInsensitiveComparisonKey(_ word: String) -> String {
        word.folding(options: [.caseInsensitive], locale: nil)
    }
}
