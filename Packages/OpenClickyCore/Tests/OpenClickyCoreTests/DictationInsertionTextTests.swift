import Testing
@testable import OpenClickyCore

struct DictationInsertionTextTests {
    private func insertedText(_ transcript: String, after textBeforeInsertionPoint: String?) -> String {
        DictationInsertionText.textToInsert(transcript: transcript, textBeforeInsertionPoint: textBeforeInsertionPoint)
    }

    // MARK: - Spacing

    @Test func aSpaceGoesBetweenAWordAndTheDictation() {
        #expect(insertedText("Some apples.", after: "I want to buy") == " Some apples")
    }

    @Test func noSpaceAfterWhitespaceOrAnOpeningBracket() {
        #expect(insertedText("Some apples.", after: "I want to buy ") == "Some apples")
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

    @Test func midSentenceTheRecognizersFullStopGoes() {
        #expect(insertedText("Some apples.", after: "apples, pears,") == " Some apples")
        #expect(insertedText("Twelve of them.", after: "we have 12") == " Twelve of them")
    }

    // The recognizer's sentence capital can't be told from a name's or a German noun's.
    @Test func midSentenceTheCaseIsLeftAlone() {
        #expect(insertedText("Paris is lovely.", after: "I think") == " Paris is lovely")
        #expect(insertedText("Haus ist groß.", after: "das") == " Haus ist groß")
    }

    @Test func midSentenceAQuestionMarkStays() {
        #expect(insertedText("Is it raining?", after: "so") == " Is it raining?")
    }

    @Test func midSentenceAnEllipsisStays() {
        #expect(insertedText("And then...", after: "well") == " And then...")
    }

    @Test func iAndWordsWithMoreCapitalsKeepTheirCase() {
        #expect(insertedText("I think so.", after: "well") == " I think so")
        #expect(insertedText("NASA launched it.", after: "and") == " NASA launched it")
        #expect(insertedText("iPhone sales.", after: "and") == " iPhone sales")
    }

    // MARK: - Scripts written without spaces

    @Test func noSpaceNextToChineseOrJapanese() {
        #expect(insertedText("苹果", after: "我想买") == "苹果")
        #expect(insertedText("りんご", after: "I want") == "りんご")
        #expect(insertedText("apples", after: "東京の") == "apples")
        // The long vowel mark is shared by Hiragana and Katakana.
        #expect(insertedText("apples", after: "コーヒー") == "apples")
    }

    @Test func noSpaceNextToThai() {
        #expect(insertedText("แอปเปิ้ล", after: "ฉันอยากซื้อ") == "แอปเปิ้ล")
    }

    // Korean puts spaces between words.
    @Test func aSpaceGoesNextToKorean() {
        #expect(insertedText("사과", after: "나는") == " 사과")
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
