import Foundation

/// The bookkeeping behind speech played through the app's own audio player:
/// the synthesizer renders each utterance into audio buffers
/// (`AVSpeechSynthesizer.write`), and an `AVAudioPlayerNode` plays them on the
/// speaker the user picked. This type decides what happens next for each event;
/// the app performs the returned commands in order and owns no state of its own
/// about the queue.
///
/// Why each rule exists (measured on macOS 27.2 with `write`):
/// - **One utterance renders at a time.** Two `write` calls made back to back
///   render out of order (the second came out first), so the next utterance is
///   only handed to the synthesizer once the previous one has finished
///   rendering. Rendering runs far faster than real time, so this costs no
///   playback gap.
/// - **The end of an utterance is the synthesizer delegate's `didFinish`**
///   (or `didCancel`, handled the same way though never seen with `write`),
///   which the app turns into `finishRendering(_:)`. It fired for every
///   written utterance, on the main thread like the buffers, and in 256
///   utterances no audio buffer came after it. A zero-length buffer is not the
///   end: a long utterance sent one every couple of sentences, a stop sent one
///   mid-render, and once one came after `didFinish`. So zero-length buffers
///   are ignored, and a repeated end signal is ignored too.
/// - **Stopping doesn't stop callbacks.** After `stopSpeaking` the synthesizer
///   kept rendering the stopped utterance to the end, alongside the next one,
///   then reported `didFinish` for it; the player node's `stop()` calls the
///   completion handler of every buffer it drops. Each ticket carries the stop
///   generation it was issued in, and anything from an older generation is
///   ignored, so a late event can't end, start or count towards speech queued
///   after the stop.
/// - **The player is connected with one audio format at a time.** Voices can
///   render at different sample rates, and the player has to be reconnected for
///   a new one, which would cut off anything still playing. So a buffer whose
///   format differs from the one playing waits until playback drains, then
///   plays in order.
/// - **An utterance starts playing when its first buffer reaches the
///   player with nothing earlier left to play**: either it is scheduled while
///   the player is idle, or the previous utterance's last buffer reports
///   playing back (the player plays scheduled buffers in order). That moment,
///   not rendering, is what `utterancePlaybackStarted` reports, so captions
///   change when the listener hears the next sentence. Rendering runs ahead of
///   playback, so a sentence can be fully rendered long before it is heard.
/// - **The engine can stop by itself** (the speaker is unplugged, AirPods switch
///   to their call profile). The app then calls `stopAll()`, which empties the
///   queue so `isSpeaking` and `hasQueuedSpeech` can't stay stuck on.
///
/// Generic so the rules are tested without audio: the app uses
/// `AVSpeechUtterance`, `AVAudioPCMBuffer` and `AVAudioFormat`.
public struct SpeechPlaybackQueue<Utterance, Buffer, BufferFormat: Equatable> {
    /// Identifies one queued utterance within one stop generation.
    public struct UtteranceTicket: Hashable, Sendable {
        let stopGeneration: Int
        let sequenceNumber: Int
    }

    /// What the app must do, in the order returned.
    public enum Command {
        /// Hand the utterance to the synthesizer's `write`; report its buffers
        /// with `receiveRenderedBuffer` and the delegate's `didFinish` or
        /// `didCancel` for it with `finishRendering`, both with this ticket.
        case startRendering(Utterance, UtteranceTicket)
        /// Make sure the player is connected with this format and running,
        /// then schedule the buffer and report its playback with
        /// `bufferPlayedBack(for:)`. The queue never asks for a different
        /// format while earlier buffers are still playing.
        case schedule(Buffer, BufferFormat, UtteranceTicket)
        /// Speech began: the first event of the first utterance since the
        /// queue was last empty. `isSpeaking` is now true.
        case speakingStarted
        /// The utterance's audio started playing: its first buffer was just
        /// scheduled with nothing earlier left to play, or the previous
        /// utterance's last buffer just played back. Comes after the
        /// `schedule` of that first buffer, once per utterance that has audio.
        /// An utterance that renders no audio, or is stopped before it plays,
        /// never gets one.
        case utterancePlaybackStarted(Utterance)
        /// Everything queued has been played, or was stopped. `isSpeaking` and
        /// `hasQueuedSpeech` are now false, and the audio output can stop so it
        /// doesn't hold the speaker while idle.
        case queueEmptied
    }

    private struct QueuedUtterance {
        let utterance: Utterance
        let ticket: UtteranceTicket
    }

    private struct BufferWaitingToBeScheduled {
        let buffer: Buffer
        let format: BufferFormat
        let queuedUtterance: QueuedUtterance
    }

    /// An utterance with buffers handed to the player that haven't reported
    /// playing back yet.
    private struct UtteranceAwaitingPlayback {
        let queuedUtterance: QueuedUtterance
        var scheduledBufferCountAwaitingPlayback: Int
    }

    private var stopGeneration = 0
    private var nextSequenceNumber = 0

    /// Utterances queued but not yet handed to the synthesizer, oldest first.
    private var utterancesWaitingToRender: [QueuedUtterance] = []
    /// The utterance the synthesizer is rendering, if any.
    private var renderingUtterance: QueuedUtterance?
    /// Rendered buffers held back because the player is still playing buffers
    /// of another format, oldest first.
    private var buffersWaitingToBeScheduled: [BufferWaitingToBeScheduled] = []
    /// Utterances with buffers handed to the player whose playback hasn't
    /// been reported yet, in the order the player plays them. The first one
    /// is the utterance being heard.
    private var utterancesAwaitingPlayback: [UtteranceAwaitingPlayback] = []
    /// The last utterance `utterancePlaybackStarted` was reported for, so an
    /// utterance whose playback briefly caught up with its rendering isn't
    /// reported again when its next buffer arrives.
    private var ticketOfLastUtteranceThatStartedPlaying: UtteranceTicket?
    /// The format of the buffers the player is playing, or nil once they have
    /// all played (the player may then be reconnected for any format).
    private var formatBeingPlayed: BufferFormat?

    /// True from the first audio of a run of speech until the queue empties.
    public private(set) var isSpeaking = false

    public init() {}

    /// True while anything queued hasn't finished playing, including an
    /// utterance queued a moment ago that hasn't started rendering yet.
    public var hasQueuedSpeech: Bool {
        !utterancesWaitingToRender.isEmpty
            || renderingUtterance != nil
            || !buffersWaitingToBeScheduled.isEmpty
            || !utterancesAwaitingPlayback.isEmpty
    }

    /// Queues an utterance after everything already queued.
    public mutating func enqueue(_ utterance: Utterance) -> [Command] {
        let ticket = UtteranceTicket(stopGeneration: stopGeneration, sequenceNumber: nextSequenceNumber)
        nextSequenceNumber += 1
        utterancesWaitingToRender.append(QueuedUtterance(utterance: utterance, ticket: ticket))
        return startRenderingNextUtteranceIfIdle()
    }

    /// A rendered buffer of `frameCount` frames for the utterance `ticket`
    /// names. A zero-length buffer carries no audio and doesn't mark the end
    /// (see the rules above), so it changes nothing.
    public mutating func receiveRenderedBuffer(_ buffer: Buffer, frameCount: Int, format: BufferFormat, for ticket: UtteranceTicket) -> [Command] {
        guard let renderingUtterance, ticket == renderingUtterance.ticket, frameCount > 0 else { return [] }
        var commands = markSpeakingStartedIfNeeded()
        buffersWaitingToBeScheduled.append(BufferWaitingToBeScheduled(buffer: buffer, format: format, queuedUtterance: renderingUtterance))
        commands += scheduleWaitingBuffersThatCanPlayNow()
        commands += reportPlaybackStartOfUtteranceBeingHeardIfNew()
        return commands
    }

    /// The synthesizer finished (or cancelled) rendering the utterance. Starts
    /// the next utterance rendering. Ignored for any ticket but the one
    /// rendering, so a repeated or late end signal is harmless. An utterance
    /// that rendered no audio still counts as speech starting and ending, so
    /// observers always see both.
    public mutating func finishRendering(_ ticket: UtteranceTicket) -> [Command] {
        guard ticket == renderingUtterance?.ticket else { return [] }
        var commands = markSpeakingStartedIfNeeded()
        renderingUtterance = nil
        commands += startRenderingNextUtteranceIfIdle()
        commands += emptyQueueIfFinished()
        return commands
    }

    /// The player finished playing one buffer scheduled with this ticket.
    /// When that was the utterance's last scheduled buffer, the next utterance
    /// already scheduled starts playing.
    public mutating func bufferPlayedBack(for ticket: UtteranceTicket) -> [Command] {
        guard ticket.stopGeneration == stopGeneration,
              let awaitingPlaybackIndex = utterancesAwaitingPlayback.firstIndex(where: { $0.queuedUtterance.ticket == ticket })
        else { return [] }
        utterancesAwaitingPlayback[awaitingPlaybackIndex].scheduledBufferCountAwaitingPlayback -= 1
        guard utterancesAwaitingPlayback[awaitingPlaybackIndex].scheduledBufferCountAwaitingPlayback == 0 else { return [] }
        utterancesAwaitingPlayback.remove(at: awaitingPlaybackIndex)

        var commands: [Command] = []
        if utterancesAwaitingPlayback.isEmpty {
            formatBeingPlayed = nil
            commands += scheduleWaitingBuffersThatCanPlayNow()
        }
        commands += reportPlaybackStartOfUtteranceBeingHeardIfNew()
        commands += emptyQueueIfFinished()
        return commands
    }

    /// Drops everything queued, rendering or playing: the user stopped speech,
    /// or the audio output stopped by itself. Every event about what was dropped
    /// is ignored from here on. Returns `queueEmptied` if anything was queued.
    /// The app also stops the synthesizer and the player; the player's stop
    /// reports its dropped buffers, which are ignored.
    public mutating func stopAll() -> [Command] {
        let hadQueuedSpeech = hasQueuedSpeech
        stopGeneration += 1
        utterancesWaitingToRender.removeAll()
        renderingUtterance = nil
        buffersWaitingToBeScheduled.removeAll()
        utterancesAwaitingPlayback.removeAll()
        ticketOfLastUtteranceThatStartedPlaying = nil
        formatBeingPlayed = nil
        isSpeaking = false
        return hadQueuedSpeech ? [.queueEmptied] : []
    }

    // MARK: - Internals

    private mutating func startRenderingNextUtteranceIfIdle() -> [Command] {
        guard renderingUtterance == nil, !utterancesWaitingToRender.isEmpty else { return [] }
        let nextUtterance = utterancesWaitingToRender.removeFirst()
        renderingUtterance = nextUtterance
        return [.startRendering(nextUtterance.utterance, nextUtterance.ticket)]
    }

    private mutating func markSpeakingStartedIfNeeded() -> [Command] {
        guard !isSpeaking else { return [] }
        isSpeaking = true
        return [.speakingStarted]
    }

    /// Schedules waiting buffers in order for as long as each one either matches
    /// the format being played or nothing is playing. Stops at the first one of
    /// another format while audio is still playing; `bufferPlayedBack` resumes
    /// once that drains.
    private mutating func scheduleWaitingBuffersThatCanPlayNow() -> [Command] {
        var commands: [Command] = []
        while let nextBuffer = buffersWaitingToBeScheduled.first {
            if let formatBeingPlayed, formatBeingPlayed != nextBuffer.format {
                break
            }
            buffersWaitingToBeScheduled.removeFirst()
            formatBeingPlayed = nextBuffer.format
            let ticket = nextBuffer.queuedUtterance.ticket
            if let lastIndex = utterancesAwaitingPlayback.indices.last,
               utterancesAwaitingPlayback[lastIndex].queuedUtterance.ticket == ticket {
                utterancesAwaitingPlayback[lastIndex].scheduledBufferCountAwaitingPlayback += 1
            } else {
                utterancesAwaitingPlayback.append(UtteranceAwaitingPlayback(
                    queuedUtterance: nextBuffer.queuedUtterance,
                    scheduledBufferCountAwaitingPlayback: 1
                ))
            }
            commands.append(.schedule(nextBuffer.buffer, nextBuffer.format, ticket))
        }
        return commands
    }

    /// Reports `utterancePlaybackStarted` for the utterance the player is
    /// playing (the first one awaiting playback) unless it was already
    /// reported. Called after anything that schedules buffers or finishes
    /// an utterance's playback.
    private mutating func reportPlaybackStartOfUtteranceBeingHeardIfNew() -> [Command] {
        guard let utteranceBeingHeard = utterancesAwaitingPlayback.first?.queuedUtterance,
              utteranceBeingHeard.ticket != ticketOfLastUtteranceThatStartedPlaying
        else { return [] }
        ticketOfLastUtteranceThatStartedPlaying = utteranceBeingHeard.ticket
        return [.utterancePlaybackStarted(utteranceBeingHeard.utterance)]
    }

    private mutating func emptyQueueIfFinished() -> [Command] {
        guard !hasQueuedSpeech, isSpeaking else { return [] }
        isSpeaking = false
        return [.queueEmptied]
    }
}

extension SpeechPlaybackQueue.Command: Equatable where Utterance: Equatable, Buffer: Equatable {}
