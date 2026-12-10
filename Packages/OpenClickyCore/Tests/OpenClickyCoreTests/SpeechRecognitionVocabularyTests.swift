import Testing
@testable import OpenClickyCore

struct SpeechRecognitionVocabularyTests {
    @Test func cleaningTrimsCollapsesWhitespaceAndDropsControlCharactersAndEmpties() {
        let cleanedWords = SpeechRecognitionVocabulary.cleanedCustomWords(["  Zitadel ", "", "   ", "Hacker\nNews", "Tab\tSeparated", "Bell\u{07}Labs"])
        #expect(cleanedWords == ["Zitadel", "Hacker News", "Tab Separated", "Bell Labs"])
    }

    @Test func cleaningDropsCaseInsensitiveDuplicatesKeepingTheFirstSpelling() {
        let cleanedWords = SpeechRecognitionVocabulary.cleanedCustomWords(["Zitadel", "zitadel", " ZITADEL", "Supabase"])
        #expect(cleanedWords == ["Zitadel", "Supabase"])
    }

    @Test func cleaningCapsTheCountAfterDroppingDuplicates() {
        let tooManyWords = (0..<(SpeechRecognitionVocabulary.maximumCustomWordCount + 5)).map { "word\($0)" }
        let cleanedWords = SpeechRecognitionVocabulary.cleanedCustomWords(["word0", "WORD0"] + tooManyWords)
        #expect(cleanedWords.count == SpeechRecognitionVocabulary.maximumCustomWordCount)
        #expect(cleanedWords.first == "word0")
        #expect(cleanedWords.last == "word\(SpeechRecognitionVocabulary.maximumCustomWordCount - 1)")
    }

    @Test func contextualStringsPutTheUsersWordsFirstThenTheBuiltInOnes() {
        let contextualStrings = SpeechRecognitionVocabulary.contextualStrings(customWords: ["Zitadel"])
        #expect(contextualStrings == ["Zitadel"] + SpeechRecognitionVocabulary.builtInWords)
    }

    @Test func contextualStringsDoNotRepeatABuiltInWordTheUserAlsoAdded() {
        let contextualStrings = SpeechRecognitionVocabulary.contextualStrings(customWords: ["xcode"])
        #expect(contextualStrings.filter { $0.lowercased() == "xcode" } == ["xcode"])
        #expect(contextualStrings.count == SpeechRecognitionVocabulary.builtInWords.count)
    }

    // Apple: "Limit the total number of phrases to no more than 100."
    @Test func aFullCustomListStillFitsAppleLimitWithEveryBuiltInWord() {
        let fullCustomList = (0..<200).map { "word\($0)" }
        let contextualStrings = SpeechRecognitionVocabulary.contextualStrings(customWords: fullCustomList)
        #expect(contextualStrings.count == SpeechRecognitionVocabulary.maximumContextualStringCount)
        #expect(Array(contextualStrings.suffix(SpeechRecognitionVocabulary.builtInWords.count)) == SpeechRecognitionVocabulary.builtInWords)
    }

    @Test func canAddRefusesEmptyDuplicateAndOverflowingWords() {
        #expect(SpeechRecognitionVocabulary.canAdd(" Zitadel ", to: ["Supabase"]))
        #expect(!SpeechRecognitionVocabulary.canAdd("  \n ", to: []))
        #expect(!SpeechRecognitionVocabulary.canAdd("supabase", to: ["Supabase"]))
        let fullCustomList = (0..<SpeechRecognitionVocabulary.maximumCustomWordCount).map { "word\($0)" }
        #expect(!SpeechRecognitionVocabulary.canAdd("Zitadel", to: fullCustomList))
    }
}
