import Testing
@testable import OpenClickyCore

// Sequences shaped like M4 spike 1's 319 s recording (scratchpad m4-spikes/s1-long-*.log),
// where the on-device recognizer started over about every 60 s of audio.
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

    @Test func partialsThatGrowAreOneSegment() {
        var accumulator = SegmentedTranscriptAccumulator()
        var latestTranscript = ""
        for partial in Self.growingPartials(ofText: Self.firstSegmentText()) {
            latestTranscript = accumulator.transcript(afterReceiving: partial)
        }
        #expect(latestTranscript == Self.firstSegmentText())
        #expect(accumulator.committedSegments.isEmpty)
    }

    // The spike's first reset: 1021 characters, then a 6-character partial.
    @Test func aShrinkToAFewCharactersKeepsTheEarlierSegment() {
        let firstSegment = Self.firstSegmentText()
        #expect(firstSegment.count > 900)
        var accumulator = SegmentedTranscriptAccumulator()
        for partial in Self.growingPartials(ofText: firstSegment) {
            _ = accumulator.transcript(afterReceiving: partial)
        }

        #expect(accumulator.transcript(afterReceiving: "Please") == firstSegment + " Please")
        #expect(accumulator.committedSegments == [firstSegment])

        // The new segment then grows on its own.
        #expect(accumulator.transcript(afterReceiving: "Please remember to send") == firstSegment + " Please remember to send")
    }

    // A reset whose first word happens to be the old segment's first word still is one:
    // far more went away than a revision ever removes.
    @Test func aNewSegmentStartingWithTheSameWordIsStillAReset() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment)
        #expect(accumulator.transcript(afterReceiving: "The") == firstSegment + " The")
    }

    // "marker three" becoming "marker 3" shortens the text a little: one segment.
    @Test func aRevisionThatShortensSlightlyIsNotAReset() {
        let spokenText = Self.spokenSentences[0] + " marker three " + Self.spokenSentences[1]
        let revisedText = Self.spokenSentences[0] + " marker 3. " + Self.spokenSentences[1]
        #expect(revisedText.count < spokenText.count)

        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: spokenText)
        #expect(accumulator.transcript(afterReceiving: revisedText) == revisedText)
        #expect(accumulator.committedSegments.isEmpty)
    }

    // A short text revised down to its first words continues it.
    @Test func aShortTextRevisedToItsStartIsNotAReset() {
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: "Hello there")
        #expect(accumulator.transcript(afterReceiving: "Hello") == "Hello")
        #expect(accumulator.committedSegments.isEmpty)
    }

    // The spike's final held only the last segment; the transcript keeps every one.
    @Test func theFinalAfterResetsKeepsEverySegment() {
        let segments = [
            Self.firstSegmentText(),
            Self.spokenSentences.joined(separator: " ") + " marker 24 the weather this morning was cold.",
            "And listen to the bird singing in the garden marker 58 " + Self.spokenSentences[4],
        ]
        var accumulator = SegmentedTranscriptAccumulator()
        for segment in segments.dropLast() {
            for partial in Self.growingPartials(ofText: segment) {
                _ = accumulator.transcript(afterReceiving: partial)
            }
        }
        // The last segment begins with a one-character partial, as at the spike's 241 s.
        _ = accumulator.transcript(afterReceiving: "A")
        let finalTranscript = accumulator.transcript(afterReceiving: segments[2])
        #expect(finalTranscript == segments.joined(separator: " "))
    }

    // A reset right before the end: the final is much shorter than the last partial.
    @Test func aFinalThatIsItselfAResetKeepsTheLastPartial() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment)
        #expect(accumulator.transcript(afterReceiving: "Thank you.") == firstSegment + " Thank you.")
    }

    // An empty partial right after a reset neither adds a space nor loses the old text.
    @Test func anEmptyPartialAfterAResetKeepsTheOldText() {
        let firstSegment = Self.firstSegmentText()
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment)
        #expect(accumulator.transcript(afterReceiving: "") == firstSegment)
        #expect(accumulator.transcript(afterReceiving: "Next") == firstSegment + " Next")
    }

    @Test func segmentsInAScriptWithoutSpacesJoinWithoutOne() {
        let firstSegment = String(repeating: "今天天气很好我们去市场。", count: 10)
        var accumulator = SegmentedTranscriptAccumulator()
        _ = accumulator.transcript(afterReceiving: firstSegment)
        #expect(accumulator.transcript(afterReceiving: "然后") == firstSegment + "然后")
    }
}
