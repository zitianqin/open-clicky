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

// What is left to say and do once the reply has finished streaming.
public struct AgentReplyEnding: Hashable, Sendable {
    // Sentences not yet returned by `appendStreamedText`; speak them in order.
    public let remainingSentences: [String]
    public let pointTarget: AgentPointTarget?
    // Nil when the reply has no `[JOB:` tag.
    public let jobDirective: Result<JobDirective, JobDirectiveRejection>?
}

// Splits a streamed chat reply into what is spoken and the directives at its end:
//
//   <spoken answer> [POINT:…] [JOB:start:<title>] <brief…>
//
// Speaking reuses `SpokenSentenceChunker`, which already holds back everything from the
// first "[" until the stream ends, because a tag can arrive split across deltas. This
// parser owns that end-of-stream flush instead of the chunker, so:
// - nothing from the first `[JOB:` onward (case-insensitive) is ever spoken, even when
//   the tag is malformed: whatever follows it may be a brief;
// - the `[POINT:…]` tag directly before it (or at the very end, with no JOB tag) is the
//   pointing target, as before; POINT tags are never spoken;
// - ordinary bracketed text before the directives is still spoken.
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
    static let heldBackTextStart: Character = "["
    static let jobTagOpening = "[JOB:"
    static let tagClosing: Character = "]"
    static let tagFieldSeparator: Character = ":"
    static let titleEscapeCharacter: Character = "\\"

    private let jobShortIDsInRecallBlock: Set<JobShortID>
    private var spokenSentenceChunker = SpokenSentenceChunker()
    private var fullReplyText = ""

    public init(jobShortIDsInRecallBlock: Set<JobShortID>) {
        self.jobShortIDsInRecallBlock = jobShortIDsInRecallBlock
    }

    // Adds the next streamed delta and returns any sentences that can be spoken now.
    public mutating func appendStreamedText(_ textDelta: String) -> [String] {
        fullReplyText.append(textDelta)
        return spokenSentenceChunker.appendStreamedText(textDelta)
    }

    public mutating func finishStream() -> AgentReplyEnding {
        guard let heldBackTextStartIndex = fullReplyText.firstIndex(of: Self.heldBackTextStart) else {
            return AgentReplyEnding(remainingSentences: spokenSentenceChunker.finishStream(), pointTarget: nil, jobDirective: nil)
        }
        // The chunker spoke everything before the first "[" when it arrived and has held
        // the rest back since, so its own flush (which would speak a brief) is not used.
        let heldBackText = fullReplyText[heldBackTextStartIndex...]
        let jobTagRange = heldBackText.range(of: Self.jobTagOpening, options: .caseInsensitive)
        let textBeforeJobTag = jobTagRange.map { heldBackText[..<$0.lowerBound] } ?? heldBackText

        var remainingTextChunker = SpokenSentenceChunker()
        let spokenRemainder = SpokenSentenceChunker.removingPointTags(from: String(textBeforeJobTag))
        let remainingSentences = remainingTextChunker.appendStreamedText(spokenRemainder) + remainingTextChunker.finishStream()

        return AgentReplyEnding(
            remainingSentences: remainingSentences,
            pointTarget: Self.trailingPointTarget(in: textBeforeJobTag),
            jobDirective: jobTagRange.map { jobTagRange in
                Result { () throws(JobDirectiveRejection) -> JobDirective in
                    try parseJobDirective(heldBackText[jobTagRange.upperBound...])
                }
            }
        )
    }

    // The `[POINT:…]` tag that ends `text` (trailing whitespace allowed), as the app has
    // always read it. `[POINT:none]` and coordinates too large to be pixels give nil.
    static func trailingPointTarget(in text: Substring) -> AgentPointTarget? {
        let trailingPointTagPattern = /\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]\s*$/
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
        var title = ""
        var characterIndex = textAfterAction.startIndex
        var isEscapingNextCharacter = false
        while characterIndex < textAfterAction.endIndex {
            let character = textAfterAction[characterIndex]
            if character.isNewline {
                throw .malformedTag
            }
            if isEscapingNextCharacter {
                title.append(character)
                isEscapingNextCharacter = false
            } else if character == titleEscapeCharacter {
                isEscapingNextCharacter = true
            } else if character == tagClosing {
                let textAfterTag = textAfterAction[textAfterAction.index(after: characterIndex)...]
                return (title.trimmingCharacters(in: .whitespaces), textAfterTag.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                title.append(character)
            }
            characterIndex = textAfterAction.index(after: characterIndex)
        }
        throw .malformedTag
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
