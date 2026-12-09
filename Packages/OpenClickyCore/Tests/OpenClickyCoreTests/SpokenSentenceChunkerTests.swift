import Testing
@testable import OpenClickyCore

struct SpokenSentenceChunkerTests {
    // Feeds `deltas` in order and returns every sentence the chunker emitted, in order,
    // with the sentences emitted per delta for latency checks.
    private func speak(_ deltas: [String]) -> (sentencesPerDelta: [[String]], sentencesAtEnd: [String]) {
        var spokenSentenceChunker = SpokenSentenceChunker()
        let sentencesPerDelta = deltas.map { spokenSentenceChunker.appendStreamedText($0) }
        return (sentencesPerDelta, spokenSentenceChunker.finishStream())
    }

    private func allSentences(_ deltas: [String]) -> [String] {
        let spokenOutput = speak(deltas)
        return spokenOutput.sentencesPerDelta.flatMap { $0 } + spokenOutput.sentencesAtEnd
    }

    @Test func emitsEachSentenceOnceTheNextOneStarts() {
        let spokenOutput = speak(["Open the menu", ". Then click", " Save! Done?", " Yes"])
        #expect(spokenOutput.sentencesPerDelta == [[], ["Open the menu."], ["Then click Save!"], ["Done?"]])
        #expect(spokenOutput.sentencesAtEnd == ["Yes"])
    }

    @Test func pointTagIsNeverSpokenEvenWhenSplitAcrossDeltas() {
        let spokenOutput = speak(["That's the Save button. Click it ", "[POI", "NT:120,340:save button:screen2]"])
        #expect(spokenOutput.sentencesPerDelta == [["That's the Save button."], ["Click it"], []])
        #expect(spokenOutput.sentencesAtEnd.isEmpty)
    }

    @Test func textAfterAPointTagAndOrdinaryBracketsAreKept() {
        #expect(allSentences(["Press [Cmd] + S to save. ", "[POINT:10,20:file menu]"]) == ["Press", "[Cmd] + S to save."])
        #expect(allSentences(["Look here [POINT:1,2:x] then save."]) == ["Look here", "then save."])
        #expect(allSentences(["Almost there [POINT:1,2:x"]) == ["Almost there"])
    }

    @Test func decimalsAndFileNamesDoNotEndSentences() {
        #expect(allSentences(["It costs 3", ".5 dollars. Open notes", ".txt now."]) == ["It costs 3.5 dollars.", "Open notes.txt now."])
    }

    @Test func abbreviationsDoNotEndSentences() {
        #expect(allSentences(["Use a shortcut, e.g. the one Mr. Smith set up. Ask J. Doe in the U.S. office."])
            == ["Use a shortcut, e.g. the one Mr. Smith set up.", "Ask J. Doe in the U.S. office."])
    }

    @Test func listNumbersStayWithTheirItems() {
        #expect(allSentences(["Steps:\n1. Open Settings.\n2. Click General."]) == ["Steps:", "1. Open Settings.", "2. Click General."])
    }

    @Test func fullWidthTerminatorsEndSentencesWithoutASpace() {
        #expect(allSentences(["打开设置。然后点击保存！"]) == ["打开设置。", "然后点击保存！"])
    }

    @Test func lowercaseSentencesEndAsSoonAsTheNextOneStarts() {
        let spokenOutput = speak([
            "you'll want to open the color inspector — it's right up in the top right area of the toolbar.",
            " click that and you'll get all the color wheels and curves.",
            " [POINT:1100,42:color inspector]",
        ])
        #expect(spokenOutput.sentencesPerDelta == [
            [],
            ["you'll want to open the color inspector — it's right up in the top right area of the toolbar."],
            ["click that and you'll get all the color wheels and curves."],
        ])
        #expect(spokenOutput.sentencesAtEnd.isEmpty)
    }

    @Test func lowercaseAbbreviationsDoNotEndSentences() {
        #expect(allSentences(["try cmd vs. ctrl, e.g. the one dr. smith uses. it takes approx. two seconds. done."])
            == ["try cmd vs. ctrl, e.g. the one dr. smith uses.", "it takes approx. two seconds.", "done."])
    }
}
