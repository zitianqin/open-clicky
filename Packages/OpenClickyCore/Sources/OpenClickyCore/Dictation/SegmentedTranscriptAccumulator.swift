import Foundation

// Keeps the whole transcript of a long recording across the on-device recognizer's
// resets.
//
// Apple's on-device `SFSpeechRecognizer` starts its result over about every 60 s of
// audio: the next partial holds only the words since then, and the final result holds
// only the last such segment (measured on macOS 27.2, M4 spike 1: a 319 s recording's
// partials shrank from 1021 to 6, 942 to 3, 947 to 6, 954 to 1 and 942 to 3 characters
// at 61, 121, 181, 241 and 301 s of fed audio, the same when fed faster than real time,
// and the final text held only the last 18 s). Without this, any push to talk or
// dictation longer than about a minute loses its start.
//
// Feed it every recognized text in order, partials and the final alike, with how much
// audio the recognizer had been given by then; `transcript` is the committed segments
// plus the current one. See `isReset` for how a reset is told apart from the recognizer
// revising its guess.
//
// `SFTranscription.segments` timestamps might show the reset too, but they weren't
// measured, so only the formatted text and the audio fed are used.
public struct SegmentedTranscriptAccumulator: Equatable, Sendable {
    // The least audio, in seconds, between the start of a segment and a reset. The
    // measured resets came every ~60 s of fed audio, never sooner, so before this much a
    // shrink is always the recognizer revising its guess ("Um, so, uh, what I mean is" to
    // "What I mean is"), however much it drops. Well under 60 s, so a reset arriving a
    // little early, or detected a little late, is still caught.
    static let minimumAudioSecondsBetweenResets: TimeInterval = 45

    // The least share of the old text a revision keeps unchanged at the start, counted
    // in letters and digits (see `comparableCharacters`). A revision rewrites the last few
    // words ("marker three" to "marker 3.", 我们去市场了 to 我们去市场), so it keeps nearly
    // all of it; a reset keeps none, or by chance its first word ("The" after "The
    // weather…"), which a plain prefix check would read as continuing. Characters rather
    // than words, because Chinese, Japanese and Thai put no spaces between words.
    static let minimumShareOfTextKeptByRevision = 0.5

    // A reset of a long segment leaves almost nothing: the measured ones went from about
    // 800-1000 letters and digits to 1-6. A revision keeps roughly the same length, even
    // one that changes an early word ("I scream so loud…" to "Ice cream so loud…", or the
    // final, re-decoded in full), which breaks the shared start. So a long segment only
    // resets when the new text has at most this share of the old one's length, far above
    // the measured 6 of 800 and far below any revision.
    static let maximumShareOfLengthLeftByReset = 0.25

    // Below this many letters and digits the old text is a short segment ("Okay.", "Let
    // me see"), and the first partial after a reset can be as long as it or longer, so
    // the length test can't apply. Wrongly calling a revision of such a text a reset types
    // at most these few words twice; missing a reset loses them.
    static let minimumLengthOfSegmentThatMustShrinkToReset = 40

    // Segments the recognizer finished before a reset, oldest first.
    public private(set) var committedSegments: [String] = []
    // The latest text of the segment being recognized now.
    public private(set) var currentSegmentText = ""
    // How much audio had been fed when the current segment began.
    private var audioSecondsFedAtCurrentSegmentStart: TimeInterval = 0

    public init() {}

    // Takes the recognizer's latest text (a partial or the final) and the total audio
    // fed to the recognizer so far, in seconds of audio (not wall-clock time, since audio
    // can be fed faster than real time), and returns the whole transcript so far.
    public mutating func transcript(afterReceiving recognizedText: String, audioSecondsFed: TimeInterval) -> String {
        let audioSecondsInCurrentSegment = audioSecondsFed - audioSecondsFedAtCurrentSegmentStart
        if Self.isReset(from: currentSegmentText, to: recognizedText, audioSecondsInCurrentSegment: audioSecondsInCurrentSegment) {
            committedSegments.append(currentSegmentText)
            audioSecondsFedAtCurrentSegmentStart = audioSecondsFed
        }
        currentSegmentText = recognizedText
        return transcript
    }

    // The committed segments and the current one, joined by one space, or by nothing
    // where either side of the join is in a script written without spaces (Chinese,
    // Japanese, Thai and the like; see `DictationInsertionText.isWrittenWithoutSpaces`).
    // The recognizer may end a segment with a full stop where the reset cut a sentence;
    // that is left as it is, since it can't be told apart from a sentence that really ended.
    public var transcript: String {
        let trimmedSegments = (committedSegments + [currentSegmentText])
            .map { segment in segment.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { segment in !segment.isEmpty }
        var joinedTranscript = ""
        for segment in trimmedSegments {
            if let lastCharacterSoFar = joinedTranscript.last,
               let firstCharacterOfSegment = segment.first,
               !DictationInsertionText.isWrittenWithoutSpaces(lastCharacterSoFar),
               !DictationInsertionText.isWrittenWithoutSpaces(firstCharacterOfSegment) {
                joinedTranscript += " "
            }
            joinedTranscript += segment
        }
        return joinedTranscript
    }

    // Whether going from `previousText` to `newText` is the recognizer starting over
    // rather than revising its guess. Before `minimumAudioSecondsBetweenResets` of the
    // segment it never is. After it, a text that doesn't continue the old one is, if it
    // also shrank to at most `maximumShareOfLengthLeftByReset` of the old length, or the
    // old text was shorter than `minimumLengthOfSegmentThatMustShrinkToReset` ("Okay.",
    // then "Alright"), so a short segment is kept too. Continuing means the two start
    // with the same letters and digits, at least `minimumShareOfTextKeptByRevision` of
    // the old ones; a partial that grows the old text keeps all of them. An empty text
    // doesn't continue anything: losing a segment is worse than keeping a word the
    // recognizer meant to drop. An old text with no letters or digits has nothing to lose.
    static func isReset(from previousText: String, to newText: String, audioSecondsInCurrentSegment: TimeInterval) -> Bool {
        guard audioSecondsInCurrentSegment >= minimumAudioSecondsBetweenResets else { return false }
        let previousCharacters = comparableCharacters(of: previousText)
        guard !previousCharacters.isEmpty else { return false }
        let newCharacters = comparableCharacters(of: newText)
        let sharedLeadingCharacterCount = zip(previousCharacters, newCharacters)
            .prefix { previousCharacter, newCharacter in previousCharacter == newCharacter }
            .count
        let continuesPreviousText = sharedLeadingCharacterCount > 0
            && Double(sharedLeadingCharacterCount) >= Double(previousCharacters.count) * minimumShareOfTextKeptByRevision
        if continuesPreviousText { return false }
        let isShortSegment = previousCharacters.count < minimumLengthOfSegmentThatMustShrinkToReset
        let shrankLikeAReset = Double(newCharacters.count) <= Double(previousCharacters.count) * maximumShareOfLengthLeftByReset
        return isShortSegment || shrankLikeAReset
    }

    // The text's letters and digits, lowercased, with spaces and punctuation dropped, so
    // a revision that only adds a capital, a comma or a space still counts as continuing,
    // in scripts with or without spaces between words.
    private static func comparableCharacters(of text: String) -> [Character] {
        Array(text.lowercased().filter { character in character.isLetter || character.isNumber })
    }
}
