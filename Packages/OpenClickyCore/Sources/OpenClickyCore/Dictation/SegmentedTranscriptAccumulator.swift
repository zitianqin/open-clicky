import Foundation

// Keeps the whole transcript of a long recording across the on-device recognizer's
// resets.
//
// Apple's on-device `SFSpeechRecognizer` starts its result over about every 60 s of
// audio: the next partial holds only the words since then, and the final result holds
// only the last such segment (measured on macOS 27.2, M4 spike 1: a 319 s recording's
// partials shrank from 1021 to 6, 942 to 3, 947 to 6, 954 to 1 and 942 to 3 characters
// at 61, 121, 181, 241 and 301 s of audio, the same when fed faster than real time,
// and the final text held only the last 18 s). Without this, any push to talk or
// dictation longer than about a minute loses its start.
//
// Feed it every recognized text in order, partials and the final alike; `transcript`
// is the committed segments plus the current one. A reset is told apart from the
// recognizer revising its guess by how much text went away (see `isReset`).
//
// `SFTranscription.segments` timestamps might show the reset too, but they weren't
// measured, so only the formatted text is used.
public struct SegmentedTranscriptAccumulator: Equatable, Sendable {
    // A reset leaves less than this share of the previous text. Every measured reset left
    // under 1% (at most 6 of 942 characters); a revision rewrites a few words at the end
    // of a text that keeps growing, so it never halves it.
    static let maximumRemainingFractionAfterReset = 0.5

    // A revision never took away more characters than this. The spike logged every
    // partial that shrank by more than 20 characters, and across both 319 s runs (about
    // 2,300 partials) the only ones were the ten resets, each dropping over 900.
    static let maximumCharactersRemovedByRevision = 20

    // Segments the recognizer finished before a reset, oldest first.
    public private(set) var committedSegments: [String] = []
    // The latest text of the segment being recognized now.
    public private(set) var currentSegmentText = ""

    public init() {}

    // Takes the recognizer's latest text (a partial or the final) and returns the whole
    // transcript so far.
    public mutating func transcript(afterReceiving recognizedText: String) -> String {
        if Self.isReset(from: currentSegmentText, to: recognizedText) {
            committedSegments.append(currentSegmentText)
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
    // rather than revising its guess. It must have lost more than half its length; then
    // either the new text doesn't continue the old one, or more went away than a revision
    // ever removes. The second covers a new segment whose first word happens to be the
    // old one's ("I" after "I think…"). A short text revised down ("Hello there" to
    // "Hello") stays one segment.
    static func isReset(from previousText: String, to newText: String) -> Bool {
        let previousCharacterCount = previousText.count
        let newCharacterCount = newText.count
        guard Double(newCharacterCount) < Double(previousCharacterCount) * maximumRemainingFractionAfterReset else {
            return false
        }
        let removedCharacterCount = previousCharacterCount - newCharacterCount
        return removedCharacterCount > maximumCharactersRemovedByRevision
            || !wordsOf(previousText).starts(with: wordsOf(newText))
    }

    // Lowercased words without their punctuation, so a revision that only adds a
    // capital or a comma still counts as continuing.
    private static func wordsOf(_ text: String) -> [String] {
        text.lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map { word in word.filter { character in character.isLetter || character.isNumber } }
            .filter { word in !word.isEmpty }
    }
}
