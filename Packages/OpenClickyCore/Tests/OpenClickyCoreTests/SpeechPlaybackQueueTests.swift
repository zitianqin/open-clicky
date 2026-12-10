import Testing
@testable import OpenClickyCore

// Utterances are their text, buffers are labels and formats are sample rates, so each
// expectation reads as the commands the app would perform.
struct SpeechPlaybackQueueTests {
    typealias Queue = SpeechPlaybackQueue<String, String, Int>
    typealias Command = Queue.Command

    private static let voiceSampleRate = 22_050
    private static let otherVoiceSampleRate = 24_000
    /// Any non-zero length: the queue only tells audio from zero-length buffers.
    private static let someFrames = 256

    /// The ticket of the utterance a `startRendering` command handed over.
    private func renderedTicket(in commands: [Command]) -> Queue.UtteranceTicket? {
        for command in commands {
            if case .startRendering(_, let ticket) = command { return ticket }
        }
        return nil
    }

    @Test func rendersOneUtteranceAtATimeInOrderAndEmptiesOnceAtTheEnd() throws {
        var queue = Queue()
        let firstStart = queue.enqueue("First.")
        let firstTicket = try #require(renderedTicket(in: firstStart))
        #expect(firstStart == [.startRendering("First.", firstTicket)])
        // The second waits: two writes in flight render out of order.
        #expect(queue.enqueue("Second.") == [])
        #expect(queue.hasQueuedSpeech)
        #expect(!queue.isSpeaking)

        #expect(queue.receiveRenderedBuffer("first-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket) == [
            .speakingStarted, .schedule("first-a", Self.voiceSampleRate, firstTicket), .utterancePlaybackStarted("First."),
        ])
        #expect(queue.isSpeaking)
        let afterFirstRendered = queue.finishRendering(firstTicket)
        let secondTicket = try #require(renderedTicket(in: afterFirstRendered))
        #expect(afterFirstRendered == [.startRendering("Second.", secondTicket)])

        #expect(queue.receiveRenderedBuffer("second-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: secondTicket) == [
            .schedule("second-a", Self.voiceSampleRate, secondTicket),
        ])
        #expect(queue.finishRendering(secondTicket) == [])

        // Speech is over only once the last scheduled buffer has played.
        #expect(queue.bufferPlayedBack(for: firstTicket) == [.utterancePlaybackStarted("Second.")])
        #expect(queue.isSpeaking)
        #expect(queue.bufferPlayedBack(for: secondTicket) == [.queueEmptied])
        #expect(!queue.isSpeaking)
        #expect(!queue.hasQueuedSpeech)
        #expect(queue.bufferPlayedBack(for: secondTicket) == [])
    }

    // Playback can drain before rendering ends; the queue isn't empty until it has.
    @Test func doesNotEmptyWhilePlaybackOutrunsRendering() throws {
        var queue = Queue()
        let ticket = try #require(renderedTicket(in: queue.enqueue("Long sentence.")))
        _ = queue.receiveRenderedBuffer("a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: ticket)
        #expect(queue.bufferPlayedBack(for: ticket) == [])
        #expect(queue.hasQueuedSpeech)
        #expect(queue.finishRendering(ticket) == [.queueEmptied])
    }

    @Test func utteranceWithNoAudioStillStartsAndEndsSpeech() throws {
        var queue = Queue()
        let ticket = try #require(renderedTicket(in: queue.enqueue("…")))
        #expect(queue.finishRendering(ticket) == [.speakingStarted, .queueEmptied])
        #expect(!queue.hasQueuedSpeech)
    }

    // Zero-length buffers came mid-utterance (long text, a stop mid-render) and once
    // after didFinish, so they must neither end the utterance nor be scheduled.
    @Test func zeroLengthBuffersDoNotEndTheUtterance() throws {
        var queue = Queue()
        let firstTicket = try #require(renderedTicket(in: queue.enqueue("Long first.")))
        _ = queue.enqueue("Second.")
        _ = queue.receiveRenderedBuffer("first-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket)

        #expect(queue.receiveRenderedBuffer("empty", frameCount: 0, format: Self.voiceSampleRate, for: firstTicket) == [])
        #expect(queue.receiveRenderedBuffer("first-b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket) == [
            .schedule("first-b", Self.voiceSampleRate, firstTicket),
        ])

        // Only the delegate's end starts the next utterance.
        let secondTicket = try #require(renderedTicket(in: queue.finishRendering(firstTicket)))
        #expect(queue.receiveRenderedBuffer("late-empty", frameCount: 0, format: Self.voiceSampleRate, for: firstTicket) == [])
        #expect(queue.receiveRenderedBuffer("second-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: secondTicket) == [
            .schedule("second-a", Self.voiceSampleRate, secondTicket),
        ])
    }

    // didFinish and didCancel may both arrive for one utterance; the second must not
    // end the utterance rendering after it.
    @Test func endSignalledTwiceOnlyEndsTheUtteranceOnce() throws {
        var queue = Queue()
        let firstTicket = try #require(renderedTicket(in: queue.enqueue("First.")))
        _ = queue.enqueue("Second.")
        _ = queue.enqueue("Third.")
        _ = queue.receiveRenderedBuffer("first-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket)

        let secondTicket = try #require(renderedTicket(in: queue.finishRendering(firstTicket)))
        #expect(queue.finishRendering(firstTicket) == [])
        #expect(queue.hasQueuedSpeech)

        _ = queue.receiveRenderedBuffer("second-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: secondTicket)
        let thirdTicket = try #require(renderedTicket(in: queue.finishRendering(secondTicket)))
        #expect(queue.finishRendering(secondTicket) == [])
        #expect(queue.finishRendering(thirdTicket) == [])
        #expect(queue.finishRendering(thirdTicket) == [])

        // The third rendered no audio, so only the second is reported playing.
        #expect(queue.bufferPlayedBack(for: firstTicket) == [.utterancePlaybackStarted("Second.")])
        #expect(queue.bufferPlayedBack(for: secondTicket) == [.queueEmptied])
    }

    // The synthesizer keeps delivering a stopped utterance's buffers, and the player's
    // stop() reports every buffer it drops. None of that may touch speech queued after.
    @Test func staleEventsAfterStopDoNotAffectSpeechQueuedAfterIt() throws {
        var queue = Queue()
        let stoppedTicket = try #require(renderedTicket(in: queue.enqueue("Stopped.")))
        _ = queue.enqueue("Never rendered.")
        _ = queue.receiveRenderedBuffer("stopped-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: stoppedTicket)
        _ = queue.receiveRenderedBuffer("stopped-b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: stoppedTicket)

        #expect(queue.stopAll() == [.queueEmptied])
        #expect(!queue.isSpeaking)
        #expect(!queue.hasQueuedSpeech)

        let nextTicket = try #require(renderedTicket(in: queue.enqueue("After the stop.")))
        _ = queue.receiveRenderedBuffer("next-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: nextTicket)

        // Late events about the stopped utterance: completion handlers fired by the
        // player's stop, more rendered buffers and its end-of-utterance buffer.
        #expect(queue.bufferPlayedBack(for: stoppedTicket) == [])
        #expect(queue.bufferPlayedBack(for: stoppedTicket) == [])
        #expect(queue.receiveRenderedBuffer("stopped-c", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: stoppedTicket) == [])
        #expect(queue.finishRendering(stoppedTicket) == [])
        #expect(queue.isSpeaking)
        #expect(queue.hasQueuedSpeech)

        #expect(queue.finishRendering(nextTicket) == [])
        #expect(queue.bufferPlayedBack(for: nextTicket) == [.queueEmptied])
    }

    // The engine stopping by itself (a speaker unplugged mid-sentence) means no more
    // playback reports will come for what was scheduled, so the app stops everything.
    @Test func engineStoppedMidSpeechEmptiesTheQueueSoNothingStaysSpeaking() throws {
        var queue = Queue()
        let ticket = try #require(renderedTicket(in: queue.enqueue("Interrupted.")))
        _ = queue.enqueue("Queued behind it.")
        _ = queue.receiveRenderedBuffer("a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: ticket)
        _ = queue.finishRendering(ticket)

        #expect(queue.stopAll() == [.queueEmptied])
        #expect(!queue.isSpeaking)
        #expect(!queue.hasQueuedSpeech)
        #expect(queue.stopAll() == [])

        let nextTicket = try #require(renderedTicket(in: queue.enqueue("Next answer.")))
        #expect(queue.receiveRenderedBuffer("b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: nextTicket) == [
            .speakingStarted, .schedule("b", Self.voiceSampleRate, nextTicket), .utterancePlaybackStarted("Next answer."),
        ])
    }

    @Test func stoppingAnEmptyQueueDoesNothing() {
        var queue = Queue()
        #expect(queue.stopAll() == [])
    }

    // A voice with another sample rate needs the player reconnected, which would cut off
    // the previous voice's audio, so its buffers wait until that has played.
    @Test func buffersOfANewFormatWaitForTheOldFormatToFinishPlaying() throws {
        var queue = Queue()
        let firstTicket = try #require(renderedTicket(in: queue.enqueue("Old voice.")))
        _ = queue.enqueue("New voice.")
        _ = queue.receiveRenderedBuffer("old-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket)
        _ = queue.receiveRenderedBuffer("old-b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket)
        let secondTicket = try #require(renderedTicket(in: queue.finishRendering(firstTicket)))

        #expect(queue.receiveRenderedBuffer("new-a", frameCount: Self.someFrames, format: Self.otherVoiceSampleRate, for: secondTicket) == [])
        #expect(queue.receiveRenderedBuffer("new-b", frameCount: Self.someFrames, format: Self.otherVoiceSampleRate, for: secondTicket) == [])
        #expect(queue.finishRendering(secondTicket) == [])

        #expect(queue.bufferPlayedBack(for: firstTicket) == [])
        #expect(queue.bufferPlayedBack(for: firstTicket) == [
            .schedule("new-a", Self.otherVoiceSampleRate, secondTicket),
            .schedule("new-b", Self.otherVoiceSampleRate, secondTicket),
            .utterancePlaybackStarted("New voice."),
        ])
        #expect(queue.bufferPlayedBack(for: secondTicket) == [])
        #expect(queue.bufferPlayedBack(for: secondTicket) == [.queueEmptied])
    }

    // MARK: - Playback start (captions follow it)

    // Rendering runs ahead of playback: the second sentence is scheduled while the first
    // is still playing, and is only reported once the first one's last buffer has played.
    @Test func nextUtteranceStartsPlayingWhenThePreviousOnesLastBufferPlaysBack() throws {
        var queue = Queue()
        let firstTicket = try #require(renderedTicket(in: queue.enqueue("First.")))
        _ = queue.enqueue("Second.")
        #expect(queue.receiveRenderedBuffer("first-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket) == [
            .speakingStarted, .schedule("first-a", Self.voiceSampleRate, firstTicket), .utterancePlaybackStarted("First."),
        ])
        #expect(queue.receiveRenderedBuffer("first-b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket) == [
            .schedule("first-b", Self.voiceSampleRate, firstTicket),
        ])
        let secondTicket = try #require(renderedTicket(in: queue.finishRendering(firstTicket)))
        #expect(queue.receiveRenderedBuffer("second-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: secondTicket) == [
            .schedule("second-a", Self.voiceSampleRate, secondTicket),
        ])
        #expect(queue.finishRendering(secondTicket) == [])

        #expect(queue.bufferPlayedBack(for: firstTicket) == [])
        #expect(queue.bufferPlayedBack(for: firstTicket) == [.utterancePlaybackStarted("Second.")])
        #expect(queue.bufferPlayedBack(for: secondTicket) == [.queueEmptied])
    }

    // With the player idle when a sentence's first buffer arrives, it starts at once.
    @Test func utteranceScheduledWhileThePlayerIsIdleStartsPlayingAtOnce() throws {
        var queue = Queue()
        let firstTicket = try #require(renderedTicket(in: queue.enqueue("First.")))
        _ = queue.enqueue("Second.")
        _ = queue.receiveRenderedBuffer("first-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: firstTicket)
        let secondTicket = try #require(renderedTicket(in: queue.finishRendering(firstTicket)))
        #expect(queue.bufferPlayedBack(for: firstTicket) == [])

        #expect(queue.receiveRenderedBuffer("second-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: secondTicket) == [
            .schedule("second-a", Self.voiceSampleRate, secondTicket), .utterancePlaybackStarted("Second."),
        ])
    }

    // Playback can catch up with rendering mid-sentence; the sentence's next buffer
    // continues it rather than starting it again.
    @Test func utteranceIsReportedStartingOnlyOnceWhenPlaybackCatchesUpWithRendering() throws {
        var queue = Queue()
        let ticket = try #require(renderedTicket(in: queue.enqueue("Long sentence.")))
        _ = queue.receiveRenderedBuffer("a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: ticket)
        #expect(queue.bufferPlayedBack(for: ticket) == [])
        #expect(queue.receiveRenderedBuffer("b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: ticket) == [
            .schedule("b", Self.voiceSampleRate, ticket),
        ])
    }

    // After a stop, the player's completion handlers for dropped buffers must not report
    // the next answer's sentence as playing early, and the next answer gets its own start.
    @Test func staleEventsAfterStopDoNotReportPlaybackStarts() throws {
        var queue = Queue()
        let stoppedTicket = try #require(renderedTicket(in: queue.enqueue("Stopped.")))
        _ = queue.receiveRenderedBuffer("stopped-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: stoppedTicket)
        _ = queue.receiveRenderedBuffer("stopped-b", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: stoppedTicket)
        #expect(queue.stopAll() == [.queueEmptied])

        let nextTicket = try #require(renderedTicket(in: queue.enqueue("After the stop.")))
        #expect(queue.receiveRenderedBuffer("next-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: nextTicket) == [
            .speakingStarted, .schedule("next-a", Self.voiceSampleRate, nextTicket), .utterancePlaybackStarted("After the stop."),
        ])
        _ = queue.enqueue("Queued after it.")
        let queuedTicket = try #require(renderedTicket(in: queue.finishRendering(nextTicket)))
        #expect(queue.receiveRenderedBuffer("queued-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: queuedTicket) == [
            .schedule("queued-a", Self.voiceSampleRate, queuedTicket),
        ])

        #expect(queue.bufferPlayedBack(for: stoppedTicket) == [])
        #expect(queue.bufferPlayedBack(for: stoppedTicket) == [])
        #expect(queue.bufferPlayedBack(for: nextTicket) == [.utterancePlaybackStarted("Queued after it.")])
    }

    // A sentence that renders no audio is never heard, so it gets no start; the one
    // after it still does.
    @Test func utteranceWithNoAudioIsNotReportedPlaying() throws {
        var queue = Queue()
        let silentTicket = try #require(renderedTicket(in: queue.enqueue("…")))
        _ = queue.enqueue("Heard.")
        let heardTicket = try #require(renderedTicket(in: queue.finishRendering(silentTicket)))
        #expect(queue.receiveRenderedBuffer("heard-a", frameCount: Self.someFrames, format: Self.voiceSampleRate, for: heardTicket) == [
            .schedule("heard-a", Self.voiceSampleRate, heardTicket), .utterancePlaybackStarted("Heard."),
        ])
    }
}
