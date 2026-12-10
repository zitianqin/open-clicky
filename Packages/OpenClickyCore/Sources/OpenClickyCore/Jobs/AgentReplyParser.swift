import Foundation

// Where the chat agent asked the cursor to point: `[POINT:x,y:label:screenN]`, with
// pixel coordinates in that screen's screenshot. The label and screen are optional;
// no screen means the screen the cursor is on.
public struct AgentPointTarget: Hashable, Sendable {
    public let pixelX: Int
    public let pixelY: Int
    public let elementLabel: String?
    // 1-based, matching the screenshot labels.
    public let screenNumber: Int?
}

// What the chat agent asked to happen with background jobs.
public enum JobDirective: Hashable, Sendable {
    // `[JOB:start:<title>]` then the brief, which runs to the end of the reply.
    case start(title: String, brief: String)
    // `[JOB:continue:<shortID>]` then the follow-up text for that job's own session.
    case continueJob(JobShortID, followUpText: String)
    // `[JOB:cancel:<shortID>]`.
    case cancel(JobShortID)
}

// Why a `[JOB:` tag in a reply was not acted on. The app logs it; nothing from the tag
// onward is spoken either way.
public enum JobDirectiveRejection: Error, Hashable, Sendable {
    // The tag doesn't follow the grammar: no field after the action, or no closing "]"
    // on the tag's line.
    case malformedTag
    case unknownAction(String)
    case missingTitle
    case missingBrief
    case invalidJobID(String)
    // The id is well-formed but wasn't offered in this turn's recall block. Only jobs
    // the agent was shown can be continued or cancelled, so text the agent quotes (a web
    // page in a brief, a job's own details) can't steer it at some other job.
    case jobNotInRecallBlock(JobShortID)
    case missingFollowUpText
}

// What one streamed delta adds: the sentences that can be spoken now, and the text
// that can be shown now (line breaks kept, directive tags never included).
public struct AgentReplyStreamUpdate: Hashable, Sendable {
    public let spokenSentences: [String]
    public let displayableTextDelta: String
}

// What is left to say, show and do once the reply has finished streaming.
public struct AgentReplyEnding: Hashable, Sendable {
    // Sentences not yet returned by `appendStreamedText`; speak them in order.
    public let remainingSentences: [String]
    // Text not yet returned as a `displayableTextDelta`; show it after them. Only text
    // that could have become a directive tag is ever held back, so this is short.
    public let displayableRemainder: String
    public let pointTarget: AgentPointTarget?
    // From the reply's first `[NEXT:…]` tag, cleaned by `SuggestedNextSteps.cleaned`;
    // empty when there is none. Never spoken or shown as part of the answer.
    public let suggestedNextSteps: [String]
    // Nil when the reply has no `[JOB:` tag.
    public let jobDirective: Result<JobDirective, JobDirectiveRejection>?
}

// Splits a streamed chat reply into what is spoken, what is shown and the directives at
// its end:
//
//   <spoken answer> [POINT:…] [NEXT:first|second|third] [JOB:start:<title>] <brief…>
//
// Speaking reuses `SpokenSentenceChunker`, which already holds back everything from the
// first "[" until the stream ends, because a tag can arrive split across deltas. This
// parser takes that held-back text from the chunker at the end instead of letting the
// chunker speak it, so:
// - nothing from the first `[JOB:` onward (case-insensitive) is ever spoken, even when
//   the tag is malformed: whatever follows it may be a brief;
// - `[NEXT:…]` tags before it are removed wherever they are (the first one gives the
//   suggestions), then the `[POINT:…]` tag that ends what is left (or ends the reply,
//   with no JOB tag) is the pointing target, as before; so POINT and NEXT may come in
//   either order. POINT and NEXT tags (in any case) are never spoken;
// - ordinary bracketed text before the directives is still spoken.
//
// Showing uses `DisplayableReplyTextFilter`, which holds back only text that could
// still become a directive tag, so a typed answer streams on screen as it arrives.
// Both read the same tags the same way, so what is shown never holds a tag or a brief.
//
// Grammar of the NEXT tag (`SuggestedNextSteps`): `[NEXT:<item>|<item>|<item>]`, items
// separated by "|", escaped like a JOB title ("\|", "\]", "\\"). It must close on its
// own line; one cut off by the end of its line (or by a JOB tag) gives no suggestions
// and is removed up to there.
//
// Grammar of the JOB tag (one per reply, always last):
// - `[JOB:start:<title>]`: in the title, "\" makes the next character literal, so a
//   title writes "]" as "\]" and may write ":" as "\:" ("\\" is a backslash). The tag
//   must close on its own line. The brief is the rest of the reply, trimmed.
// - `[JOB:continue:<shortID>]` followed by the follow-up text.
// - `[JOB:cancel:<shortID>]`; any text after it is ignored.
// The action and the id are case-insensitive. Continue and cancel only accept ids in
// `jobShortIDsInRecallBlock`.
public struct AgentReplyStreamParser: Sendable {
    static let jobTagOpening = "[JOB:"
    static let nextTagOpening = "[NEXT:"
    static let pointTagOpening = "[POINT:"
    static let tagClosing: Character = "]"
    static let tagFieldSeparator: Character = ":"
    static let titleEscapeCharacter: Character = "\\"

    private let jobShortIDsInRecallBlock: Set<JobShortID>
    private var spokenSentenceChunker = SpokenSentenceChunker()
    private var displayableReplyTextFilter = DisplayableReplyTextFilter()

    public init(jobShortIDsInRecallBlock: Set<JobShortID>) {
        self.jobShortIDsInRecallBlock = jobShortIDsInRecallBlock
    }

    // Adds the next streamed delta and returns the sentences that can be spoken now and
    // the text that can be shown now.
    public mutating func appendStreamedText(_ textDelta: String) -> AgentReplyStreamUpdate {
        AgentReplyStreamUpdate(
            spokenSentences: spokenSentenceChunker.appendStreamedText(textDelta),
            displayableTextDelta: displayableReplyTextFilter.appendStreamedText(textDelta)
        )
    }

    public mutating func finishStream() -> AgentReplyEnding {
        let displayableRemainder = displayableReplyTextFilter.finishStream()
        let (sentencesBeforeHeldBackText, heldBackText) = spokenSentenceChunker.finishStreamReturningHeldBackText()
        guard let heldBackText else {
            return AgentReplyEnding(
                remainingSentences: sentencesBeforeHeldBackText,
                displayableRemainder: displayableRemainder,
                pointTarget: nil,
                suggestedNextSteps: [],
                jobDirective: nil
            )
        }
        let jobTagRange = heldBackText.range(of: Self.jobTagOpening, options: .caseInsensitive)
        let textBeforeJobTag = jobTagRange.map { heldBackText[..<$0.lowerBound] } ?? heldBackText[...]
        // NEXT comes out first, so a POINT tag written before it still ends the text.
        let (textWithoutNextTags, writtenSuggestedNextSteps) = SuggestedNextSteps.removingNextTags(from: textBeforeJobTag)

        // Only the text before the JOB tag is spoken: whatever follows it may be a brief.
        var remainingTextChunker = SpokenSentenceChunker()
        let spokenRemainder = SpokenSentenceChunker.removingPointTags(from: textWithoutNextTags)
        let remainingSentences = remainingTextChunker.appendStreamedText(spokenRemainder) + remainingTextChunker.finishStream()

        return AgentReplyEnding(
            remainingSentences: sentencesBeforeHeldBackText + remainingSentences,
            displayableRemainder: displayableRemainder,
            pointTarget: Self.trailingPointTarget(in: textWithoutNextTags[...]),
            suggestedNextSteps: SuggestedNextSteps.cleaned(writtenSuggestedNextSteps),
            jobDirective: jobTagRange.map { jobTagRange in
                Result { () throws(JobDirectiveRejection) -> JobDirective in
                    try parseJobDirective(heldBackText[jobTagRange.upperBound...])
                }
            }
        )
    }

    // The `[POINT:…]` tag that ends `text` (trailing whitespace allowed), as the app has
    // always read it, in any case. `[POINT:none]` and coordinates too large to be pixels
    // give nil.
    static func trailingPointTarget(in text: Substring) -> AgentPointTarget? {
        let trailingPointTagPattern = /\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]\s*$/.ignoresCase()
        guard let pointTagMatch = text.firstMatch(of: trailingPointTagPattern),
              let pixelXText = pointTagMatch.output.1,
              let pixelYText = pointTagMatch.output.2,
              let pixelX = Int(pixelXText),
              let pixelY = Int(pixelYText) else {
            return nil
        }
        return AgentPointTarget(
            pixelX: pixelX,
            pixelY: pixelY,
            elementLabel: pointTagMatch.output.3.map { $0.trimmingCharacters(in: .whitespaces) },
            screenNumber: pointTagMatch.output.4.flatMap { Int($0) }
        )
    }

    // `textAfterTagOpening` is everything after "[JOB:".
    private func parseJobDirective(_ textAfterTagOpening: Substring) throws(JobDirectiveRejection) -> JobDirective {
        guard let actionEndIndex = textAfterTagOpening.firstIndex(where: { $0 == Self.tagFieldSeparator || $0 == Self.tagClosing || $0.isNewline }),
              textAfterTagOpening[actionEndIndex] == Self.tagFieldSeparator else {
            throw .malformedTag
        }
        let action = textAfterTagOpening[..<actionEndIndex].lowercased()
        let textAfterAction = textAfterTagOpening[textAfterTagOpening.index(after: actionEndIndex)...]

        switch action {
        case "start":
            let (title, brief) = try Self.splitEscapedTitle(from: textAfterAction)
            guard !title.isEmpty else { throw .missingTitle }
            guard !brief.isEmpty else { throw .missingBrief }
            return .start(title: title, brief: brief)
        case "continue":
            let (jobShortID, followUpText) = try splitJobShortID(from: textAfterAction)
            guard !followUpText.isEmpty else { throw .missingFollowUpText }
            return .continueJob(jobShortID, followUpText: followUpText)
        case "cancel":
            let (jobShortID, _) = try splitJobShortID(from: textAfterAction)
            return .cancel(jobShortID)
        default:
            throw .unknownAction(action)
        }
    }

    // Reads an escaped title up to its unescaped closing "]". Returns the trimmed title
    // and the trimmed text after the tag.
    private static func splitEscapedTitle(from textAfterAction: Substring) throws(JobDirectiveRejection) -> (title: String, textAfterTag: String) {
        guard let escapedTagBody = readEscapedTagBody(from: textAfterAction, fieldSeparator: nil),
              let title = escapedTagBody.fields.first else {
            throw .malformedTag
        }
        let textAfterTag = textAfterAction[textAfterAction.index(after: escapedTagBody.tagClosingIndex)...]
        return (title.trimmingCharacters(in: .whitespaces), textAfterTag.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // Reads a tag body in which "\" makes the next character literal, up to its first
    // unescaped "]", for JOB titles and NEXT items alike. With a `fieldSeparator`, the
    // body is split at each unescaped one. Returns the fields as written (untrimmed)
    // and where the "]" is, or nil when the line or the text ends first.
    static func readEscapedTagBody(from textAfterTagOpening: Substring, fieldSeparator: Character?) -> (fields: [String], tagClosingIndex: Substring.Index)? {
        var fields: [String] = []
        var currentField = ""
        var characterIndex = textAfterTagOpening.startIndex
        var isEscapingNextCharacter = false
        while characterIndex < textAfterTagOpening.endIndex {
            let character = textAfterTagOpening[characterIndex]
            if character.isNewline {
                return nil
            }
            if isEscapingNextCharacter {
                currentField.append(character)
                isEscapingNextCharacter = false
            } else if character == titleEscapeCharacter {
                isEscapingNextCharacter = true
            } else if character == tagClosing {
                fields.append(currentField)
                return (fields, characterIndex)
            } else if let fieldSeparator, character == fieldSeparator {
                fields.append(currentField)
                currentField = ""
            } else {
                currentField.append(character)
            }
            characterIndex = textAfterTagOpening.index(after: characterIndex)
        }
        return nil
    }

    // Reads a short id up to the closing "]" and checks it was offered in the recall block.
    private func splitJobShortID(from textAfterAction: Substring) throws(JobDirectiveRejection) -> (jobShortID: JobShortID, textAfterTag: String) {
        guard let tagClosingIndex = textAfterAction.firstIndex(where: { $0 == Self.tagClosing || $0.isNewline }),
              textAfterAction[tagClosingIndex] == Self.tagClosing else {
            throw .malformedTag
        }
        let writtenJobShortID = textAfterAction[..<tagClosingIndex].trimmingCharacters(in: .whitespaces)
        guard let jobShortID = JobShortID(parsing: writtenJobShortID) else {
            throw .invalidJobID(writtenJobShortID)
        }
        guard jobShortIDsInRecallBlock.contains(jobShortID) else {
            throw .jobNotInRecallBlock(jobShortID)
        }
        let textAfterTag = textAfterAction[textAfterAction.index(after: tagClosingIndex)...]
        return (jobShortID, textAfterTag.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
