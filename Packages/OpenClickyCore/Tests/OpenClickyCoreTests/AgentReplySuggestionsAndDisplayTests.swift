import Foundation
import Testing
@testable import OpenClickyCore

// The NEXT tag's suggestions and the displayable answer text, both read by the one
// reply parser.
struct AgentReplySuggestionsAndDisplayTests {
    private struct ParsedReply {
        let spokenSentences: [String]
        // Every displayable delta plus the remainder, as the app would show it.
        let displayedText: String
        let ending: AgentReplyEnding
    }

    private func parse(_ deltas: [String]) -> ParsedReply {
        var replyParser = AgentReplyStreamParser(jobShortIDsInRecallBlock: [])
        var spokenSentences: [String] = []
        var displayedText = ""
        for delta in deltas {
            let streamUpdate = replyParser.appendStreamedText(delta)
            spokenSentences += streamUpdate.spokenSentences
            displayedText += streamUpdate.displayableTextDelta
        }
        let ending = replyParser.finishStream()
        return ParsedReply(
            spokenSentences: spokenSentences + ending.remainingSentences,
            displayedText: displayedText + ending.displayableRemainder,
            ending: ending
        )
    }

    // The reply cut into deltas of every size from 1 to 7 characters, so tags arrive
    // split at every possible place.
    private func everyChunking(of reply: String) -> [[String]] {
        (1...7).map { deltaLength in
            var deltas: [String] = []
            var remainingReply = Substring(reply)
            while !remainingReply.isEmpty {
                deltas.append(String(remainingReply.prefix(deltaLength)))
                remainingReply = remainingReply.dropFirst(deltaLength)
            }
            return deltas
        }
    }

    @Test func nextIsNeverSpokenOrShownHoweverTheReplyIsSplit() {
        let pointTarget = AgentPointTarget(pixelX: 10, pixelY: 20, elementLabel: "save", screenNumber: nil)
        let replies: [(reply: String, expectedPointTarget: AgentPointTarget?, expectedSuggestions: [String])] = [
            // The prompt's order: POINT, then NEXT.
            ("it's the blue button. [POINT:10,20:save] [NEXT:what does it do?|how do i undo it|show me more]", pointTarget, ["what does it do?", "how do i undo it", "show me more"]),
            // POINT is still read after NEXT.
            ("it's the blue button. [NEXT:what does it do?] [POINT:10,20:save]", pointTarget, ["what does it do?"]),
            // Any case.
            ("it's the blue button. [next:what does it do?]\n", nil, ["what does it do?"]),
            // Unclosed: dropped, and no suggestions.
            ("it's the blue button. [NEXT:what does it do?|how do i", nil, []),
        ]
        for (reply, expectedPointTarget, expectedSuggestions) in replies {
            for deltas in everyChunking(of: reply) {
                let parsedReply = parse(deltas)
                #expect(parsedReply.spokenSentences == ["it's the blue button."], "\(deltas)")
                #expect(parsedReply.displayedText.trimmingCharacters(in: .whitespacesAndNewlines) == "it's the blue button.", "\(deltas)")
                #expect(parsedReply.ending.pointTarget == expectedPointTarget, "\(deltas)")
                #expect(parsedReply.ending.suggestedNextSteps == expectedSuggestions, "\(deltas)")
            }
        }
    }

    @Test func nextFollowedByJobStillStartsTheJob() {
        let reply = "on it. [NEXT:how's it going?|cancel it] [JOB:start:Kyoto plan] Plan three days in Kyoto."
        for deltas in everyChunking(of: reply) {
            let parsedReply = parse(deltas)
            #expect(parsedReply.spokenSentences == ["on it."])
            // The space between the tags is shown; the transcript trims it at the end.
            #expect(parsedReply.displayedText == "on it.  ")
            #expect(parsedReply.ending.suggestedNextSteps == ["how's it going?", "cancel it"])
            #expect(parsedReply.ending.jobDirective == .success(.start(title: "Kyoto plan", brief: "Plan three days in Kyoto.")))
        }
    }

    // Whatever follows a `[JOB:` may be a brief, even when it is inside a NEXT tag: the
    // parser cuts the reply there, so nothing after it is shown or spoken.
    @Test func aJobTagInsideANextTagHidesEverythingAfterIt() {
        let reply = "ok. [NEXT:a [JOB:start:x] brief] more"
        for deltas in everyChunking(of: reply) {
            let parsedReply = parse(deltas)
            #expect(parsedReply.spokenSentences == ["ok."])
            #expect(parsedReply.displayedText == "ok. ")
            #expect(parsedReply.ending.suggestedNextSteps == [])
            #expect(parsedReply.ending.jobDirective == .success(.start(title: "x", brief: "brief] more")))
        }
    }

    // A NEXT tag must close on its own line; one cut off by its line break is dropped up
    // to there and the text after it is spoken and shown as usual.
    @Test func aNextTagCutOffByItsLineEndsThere() {
        let reply = "ok [NEXT:a|b\\\nmore text."
        for deltas in everyChunking(of: reply) {
            let parsedReply = parse(deltas)
            #expect(parsedReply.spokenSentences == ["ok", "more text."])
            #expect(parsedReply.displayedText == "ok \nmore text.")
            #expect(parsedReply.ending.suggestedNextSteps == [])
        }
    }

    @Test func itemsEscapeSeparatorsClosingBracketsAndBackslashes() {
        let parsedReply = parse([#"sure. [NEXT:what's in \[brackets\]?|a \| b|back\\slash]"#])
        #expect(parsedReply.ending.suggestedNextSteps == ["what's in [brackets]?", "a | b", #"back\slash"#])
        #expect(parsedReply.displayedText == "sure. ")
    }

    @Test func itemsAreCleanedAndCappedNeverCut() {
        let longestAllowedItem = String(repeating: "a", count: SuggestedNextSteps.maximumSuggestedNextStepCharacterCount)
        let tooLongItem = String(repeating: "b", count: SuggestedNextSteps.maximumSuggestedNextStepCharacterCount + 1)
        #expect(SuggestedNextSteps.cleaned([
            "  spaced \t out  ",
            "   ",
            tooLongItem,
            "Spaced Out",
            "line\u{2028}separator",
        ]) == ["spaced out", "line separator"])
        #expect(SuggestedNextSteps.cleaned([longestAllowedItem]) == [longestAllowedItem])

        // Bidi overrides and other format characters go; the joiners emoji and some
        // scripts need stay.
        #expect(SuggestedNextSteps.cleaned(["\u{202E}evil\u{202C} \u{2066}x\u{2069}\u{200B}", "family 👨\u{200D}👩\u{200D}👧"]) == ["evil x", "family 👨\u{200D}👩\u{200D}👧"])

        // A tag in an item can't come back as a directive when the item is sent.
        #expect(SuggestedNextSteps.cleaned(["open it [POINT:1,2"]) == ["open it"])

        #expect(SuggestedNextSteps.cleaned(["one", "two", "three", "four"]).count == SuggestedNextSteps.maximumSuggestedNextStepCount)
        #expect(SuggestedNextSteps.cleaned(nil) == [])
    }

    // Only the first NEXT tag gives suggestions; every one is removed.
    @Test func onlyTheFirstNextTagCounts() {
        let parsedReply = parse(["done. [NEXT:first] [NEXT:second]"])
        #expect(parsedReply.ending.suggestedNextSteps == ["first"])
        #expect(parsedReply.spokenSentences == ["done."])
        #expect(parsedReply.displayedText == "done.  ")
    }

    // Only text that could still become a directive tag is held back, so a typed
    // answer streams with its line breaks and ordinary brackets.
    @Test func displayedTextStreamsAndKeepsLineBreaks() {
        var replyParser = AgentReplyStreamParser(jobShortIDsInRecallBlock: [])
        var displayedBeforeTheEnd = ""
        for character in "first line\nsecond [Cmd] line\n[POINT:1,2:x]" {
            displayedBeforeTheEnd += replyParser.appendStreamedText(String(character)).displayableTextDelta
        }
        #expect(displayedBeforeTheEnd == "first line\nsecond [Cmd] line\n")
        #expect(replyParser.finishStream().displayableRemainder == "")

        // "[[POINT:" shows the first "[" and still hides the tag.
        #expect(parse(["look [[POINT:1,2:x] here"]).displayedText == "look [ here")

        // An opening cut off by the end of the reply is plain text, shown and spoken.
        let cutOffOpening = parse(["see [P"])
        #expect(cutOffOpening.displayedText == "see [P")
        #expect(cutOffOpening.spokenSentences == ["see", "[P"])
    }

    // Remembered answers go through the one stripper, so old suggestions never reach a
    // replacement session's prompt, escaped brackets included.
    @Test func rememberedAnswersLoseTheirSuggestions() {
        #expect(JobRecallBlock.removingDirectiveTags(from: #"a [NEXT:x\]y|z] b [next:cut off"#) == "a  b ")
        #expect(AgentSessionSystemPrompt.rememberedAnswerText(of: "it's the save button. [POINT:1,2:save] [NEXT:what else?|undo it]") == "it's the save button.")
    }
}
