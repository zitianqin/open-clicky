import Testing
@testable import OpenClickyCore

struct DictationInsertionTextTests {
    private func insertedText(_ transcript: String, after textBeforeInsertionPoint: String?) -> String {
        DictationInsertionText.textToInsert(transcript: transcript, textBeforeInsertionPoint: textBeforeInsertionPoint)
    }

    // MARK: - Spacing

    @Test func aSpaceGoesBetweenAWordAndTheDictation() {
        #expect(insertedText("Some apples.", after: "I want to buy") == " some apples")
    }

    @Test func noSpaceAfterWhitespaceOrAnOpeningBracket() {
        #expect(insertedText("Some apples.", after: "I want to buy ") == "some apples")
        #expect(insertedText("Some apples.", after: "buy (") == "Some apples.")
        #expect(insertedText("Some apples.", after: "He said “") == "Some apples.")
    }

    @Test func aSpaceGoesAfterTheEndOfASentence() {
        #expect(insertedText("Then we left.", after: "It rained.") == " Then we left.")
    }

    // MARK: - Sentence start

    @Test func theStartOfTheTextBeginsASentence() {
        #expect(insertedText("hello there.", after: "") == "Hello there.")
    }

    @Test func aLineBreakBeginsASentence() {
        #expect(insertedText("next item.", after: "first item\n") == "Next item.")
    }

    @Test func blankSpaceAfterAFullStopBeginsASentence() {
        #expect(insertedText("Then we left.", after: "It rained.  ") == "Then we left.")
        #expect(insertedText("really?", after: "Is it done? ") == "Really?")
    }

    // MARK: - Mid-sentence

    @Test func midSentenceTheRecognizersCapitalAndFullStopGo() {
        #expect(insertedText("Some apples.", after: "apples, pears,") == " some apples")
        #expect(insertedText("Twelve of them.", after: "we have 12") == " twelve of them")
    }

    @Test func midSentenceAQuestionMarkStays() {
        #expect(insertedText("Is it raining?", after: "so") == " is it raining?")
    }

    @Test func midSentenceAnEllipsisStays() {
        #expect(insertedText("And then...", after: "well") == " and then...")
    }

    @Test func iAndWordsWithMoreCapitalsKeepTheirCase() {
        #expect(insertedText("I think so.", after: "well") == " I think so")
        #expect(insertedText("I'm here.", after: "well") == " I'm here")
        #expect(insertedText("NASA launched it.", after: "and") == " NASA launched it")
        #expect(insertedText("iPhone sales.", after: "and") == " iPhone sales")
    }

    // MARK: - Unknown context

    @Test func unreadableContextChangesNothing() {
        #expect(insertedText("  Some apples.  ", after: nil) == "Some apples.")
    }

    @Test func aColonOrClosingQuoteLeavesTheCaseAlone() {
        #expect(insertedText("Some apples.", after: "Note:") == " Some apples.")
        #expect(insertedText("Some apples.", after: "she said”") == " Some apples.")
    }

    @Test func anEmptyTranscriptInsertsNothing() {
        #expect(insertedText("   ", after: "word") == "")
    }
}
