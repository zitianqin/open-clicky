import Testing
@testable import OpenClickyCore

// Sequences shaped like M4 spike 1's 319 s recording (scratchpad m4-spikes/s1-long-*.log),
// where the on-device recognizer started over about every 60 s of fed audio.
struct SegmentedTranscriptAccumulatorTests {
    // The spike's script: numbered sentences read one after another.
    private static let spokenSentences = [
        "the weather this morning was cold and clear so we walked to the market before lunch",
        "please remember to send the quarterly report to the finance team by friday afternoon",
        "the train to the city leaves every 20 minutes from the second platform",
        "she opened the window and listened to the birds singing in the garden",
        "our new project needs a simple design that people can understand quickly",
        "after dinner we watched a documentary about mountains and glaciers",
    ]

    // Partials as the recognizer grows them: each one the previous plus a few words.
    private static func growingPartials(ofText fullText: String, wordsPerPartial: Int = 3) -> [String] {
        let words = fullText.split(separator: " ")
        return stride(from: wordsPerPartial, through: words.count, by: wordsPerPartial).map { wordCount in
            words.prefix(wordCount).joined(separator: " ")
        } + (words.count % wordsPerPartial == 0 ? [] : [fullText])
    }

    private static func firstSegmentText() -> String {
        // About 1,000 characters, like the spike's 1021 before the first reset.
        (1...12).map { markerNumber in
            spokenSentences[(markerNumber - 1) % spokenSentences.count] + " marker \(markerNumber)"
        }.joined(separator: " ")
    }

    // Feeds `partials` spread evenly over the audio from `startSecond` to `endSecond`.
    private static func feed(
        _ partials: [String],
        from startSecond: Double,
        to endSecond: Double,
        into accumulator: inout SegmentedTranscriptAccumulator
    ) -> String {
        var latestTranscript = accumulator.transcript
        for (partialIndex, partial) in partials.enumerated() {
            let audioSecondsFed = startSecond + (endSecond - startSecond) * Double(partialIndex + 1) / Double(partials.count)
            latestTranscript = accumulator.transcript(afterReceiving: partial, audioSecondsFed: audioSecondsFed)
        }
        return latestTranscript
    }

    @Test func partialsThatGrowAreOneSegment() {
        var accumulator = SegmentedTranscriptAccumulator()
        let latestTranscript = Self.feed(Self.growingPartials(ofText: Self.firstSegmentText()), from: 0, to: 60, into: &accumulator)
        #expect(latestTranscript == Self.firstSegmentText())
        #expect(accumulator.committedSegments.isEmpty)
    }

    // The spike's first reset: 1021 characters at 60.9 s of audio, then 6 characters.
    @Test func aShrinkToAFewCharactersKeepsTheEarlierSegment() {
        let firstSegment = Self.firstSegmentText()
        #expect(firstSegment.count > 900)
        var accumulator = SegmentedTranscriptAccumulator()
        _ = Self.feed(Self.growingPartials(ofText: firstSegment), from: 0, to: 60.8, into: &accumulator)

        #expect(accumulator.transcript(afterReceiving: "Please", audioSecondsFed: 60.9) == firstSegment + " Please")
        #expect(accumulator.committedSegments == [firstSegment])

        // The new segment then grows on its own.
        #expect(accumulator.transcript(afterReceiving: "Please remember to send", audioSecondsFed: 62) == firstSegment + " Please remember to send")
    }

    // A reset whose first word happens to be the old segment's first word still is one.
    @Test func aNewSegmentStartingWithTheSameWordIsStillAReset() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment, audioSecondsFed: 60)
        #expect(accumulator.transcript(afterReceiving: "The", audioSecondsFed: 61) == firstSegment + " The")
    }

    // Before the gate even a large revision that doesn't continue the words is one segment.
    @Test func anEarlyLargeRevisionIsNotAReset() {
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Um, so, uh, what I mean is, like", audioSecondsFed: 4)
        #expect(accumulator.transcript(afterReceiving: "What I mean is", audioSecondsFed: 5) == "What I mean is")
        #expect(accumulator.committedSegments.isEmpty)
    }

    // "marker three" becoming "marker 3" shortens the text a little: one segment, even
    // past the gate, since it continues the old words.
    @Test func aRevisionThatShortensSlightlyIsNotAReset() {
        let spokenText = Self.spokenSentences[0] + " " + Self.spokenSentences[1] + " marker three"
        let revisedText = Self.spokenSentences[0] + " " + Self.spokenSentences[1] + " marker 3."
        #expect(revisedText.count < spokenText.count)

        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: spokenText, audioSecondsFed: 50)
        #expect(accumulator.transcript(afterReceiving: revisedText, audioSecondsFed: 51) == revisedText)
        #expect(accumulator.committedSegments.isEmpty)
    }

    // A short segment followed by silence is caught once the gate has passed.
    @Test func aShortSegmentIsCaughtAfterTheGate() {
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Let me see", audioSecondsFed: 3)
        #expect(accumulator.transcript(afterReceiving: "Okay", audioSecondsFed: 61) == "Let me see Okay")
        #expect(accumulator.committedSegments == ["Let me see"])
    }

    // The gate counts from the last reset, not from the start of the recording.
    @Test func theGateRestartsAtEachReset() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment, audioSecondsFed: 60)
        _ = accumulator.transcript(afterReceiving: "Um, so, uh, what I mean is, like", audioSecondsFed: 61)
        #expect(accumulator.transcript(afterReceiving: "What I mean is", audioSecondsFed: 70) == firstSegment + " What I mean is")
        #expect(accumulator.committedSegments == [firstSegment])
    }

    // The spike's final held only the last segment; the transcript keeps every one.
    @Test func theLogSequenceKeepsEverySegmentInTheFinal() {
        let segments = [
            Self.firstSegmentText(),
            Self.spokenSentences.joined(separator: " ") + " marker 24 the weather this morning was cold.",
            "And listen to the bird singing in the garden marker 58 " + Self.spokenSentences[4],
        ]
        var accumulator = SegmentedTranscriptAccumulator()
        _ = Self.feed(Self.growingPartials(ofText: segments[0]), from: 0, to: 60.8, into: &accumulator)
        _ = Self.feed(Self.growingPartials(ofText: segments[1]), from: 60.9, to: 121, into: &accumulator)
        // The last segment begins with a one-character partial, as at the spike's 241 s.
        _ = accumulator.transcript(afterReceiving: "A", audioSecondsFed: 121.1)
        let finalTranscript = accumulator.transcript(afterReceiving: segments[2], audioSecondsFed: 140)
        #expect(finalTranscript == segments.joined(separator: " "))
    }

    // A reset right before the end: the final is much shorter than the last partial.
    @Test func aFinalThatIsItselfAResetKeepsTheLastPartial() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment, audioSecondsFed: 60)
        #expect(accumulator.transcript(afterReceiving: "Thank you.", audioSecondsFed: 61) == firstSegment + " Thank you.")
    }

    // An empty partial right after a reset neither adds a space nor loses the old text.
    @Test func anEmptyPartialAfterAResetKeepsTheOldText() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment, audioSecondsFed: 60)
        #expect(accumulator.transcript(afterReceiving: "", audioSecondsFed: 61) == firstSegment)
        #expect(accumulator.transcript(afterReceiving: "Next", audioSecondsFed: 62) == firstSegment + " Next")
    }

    @Test func segmentsInAScriptWithoutSpacesJoinWithoutOne() {
        let firstSegment = String(repeating: "今天天气很好我们去市场。", count: 10)
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment, audioSecondsFed: 60)
        #expect(accumulator.transcript(afterReceiving: "然后", audioSecondsFed: 61) == firstSegment + "然后")
    }

    // A revision that shortens a Chinese segment past the gate isn't a reset, though the
    // segment has no spaces between its words.
    @Test func aRevisionOfTextWithoutSpacesIsNotAReset() {
        let spokenText = String(repeating: "今天天气很好", count: 8) + "我们去市场了"
        let revisedText = String(repeating: "今天天气很好", count: 8) + "我们去市场"
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: spokenText, audioSecondsFed: 50)
        #expect(accumulator.transcript(afterReceiving: revisedText, audioSecondsFed: 51) == revisedText)
        #expect(accumulator.committedSegments.isEmpty)
    }

    // A short segment followed by a longer first partial after the reset is still kept.
    @Test func aLongerTextThatDoesNotContinueIsAResetAfterTheGate() {
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Okay.", audioSecondsFed: 2)
        #expect(accumulator.transcript(afterReceiving: "Alright", audioSecondsFed: 61) == "Okay. Alright")
        #expect(accumulator.committedSegments == ["Okay."])
    }

    // Growing partials keep the old text whole, so they never reset, even past the gate.
    @Test func aGrowingPartialPastTheGateIsNotAReset() {
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Okay.", audioSecondsFed: 50)
        #expect(accumulator.transcript(afterReceiving: "Okay, so then", audioSecondsFed: 51) == "Okay, so then")
        #expect(accumulator.committedSegments.isEmpty)
    }

    // A revision of an early word in a long segment breaks the shared start but keeps the
    // length, so it isn't a reset, whether the text stays as long or grows.
    @Test func anEarlyWordRevisionPastTheGateIsNotAReset() {
        let rest = " so loud that the whole street heard me and the neighbours came out to look"
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "I scream" + rest, audioSecondsFed: 50)
        #expect(accumulator.transcript(afterReceiving: "Ice cream" + rest, audioSecondsFed: 51) == "Ice cream" + rest)
        #expect(accumulator.transcript(afterReceiving: "Ice cream" + rest + " again", audioSecondsFed: 52) == "Ice cream" + rest + " again")
        #expect(accumulator.committedSegments.isEmpty)
    }

    // The final is re-decoded in full and may change early words; it still replaces the
    // last partial rather than being added after it.
    @Test func aFinalThatRevisesEarlyWordsIsNotAReset() {
        let rest = " three is where the cable goes in, and the next one is a little further along"
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Marker" + rest, audioSecondsFed: 55)
        #expect(accumulator.transcript(afterReceiving: "Mark her" + rest + ".", audioSecondsFed: 55) == "Mark her" + rest + ".")
        #expect(accumulator.committedSegments.isEmpty)
    }
}
