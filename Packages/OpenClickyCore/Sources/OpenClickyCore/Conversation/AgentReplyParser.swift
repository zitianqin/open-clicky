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
    // `[JOB:start:<title>]` or `[JOB:start:<title>|apps=<group>,…]` then the brief, which
    // runs to the end of the reply. `requestedMacAppGroups` is the apps field, in
    // `MacToolGroup.allCases` order: empty when the tag has none, and then the job never
    // gets the built-in Mac apps connector.
    case start(title: String, brief: String, requestedMacAppGroups: [MacToolGroup] = [])
    // `[JOB:continue:<shortID>]` then the follow-up text for that job's own session.
    case continueJob(JobShortID, followUpText: String)
    // `[JOB:cancel:<shortID>]`.
    case cancel(JobShortID)
    // `[JOB:routine:<schedule>|<title>]` then the brief each run starts with, to the end
    // of the reply. The schedule is already read (`RoutineSchedule(directiveText:)`); the
    // routine is saved awaiting the user's Turn on (`RoutineChange.createFromChat`).
    case createRoutine(title: String, schedule: RoutineSchedule, brief: String)
    // `[JOB:pauseroutine:<routineShortID>]`.
    case pauseRoutine(RoutineShortID)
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
    // A start tag's `apps=` field names an unknown or repeated group, or none. The whole
    // directive is refused rather than starting the job with a guess at its apps.
    case invalidMacAppsField(String)
    // A routine tag without both its schedule and title fields, or not closed on its line.
    case malformedRoutineTag
    case missingRoutineTitle
    case missingRoutineBrief
    // The schedule isn't one of `RoutineSchedule`'s directive forms (`daily HH:MM`,
    // `weekdays HH:MM`, `every Nh`). Never guessed at: nothing is created.
    case invalidRoutineSchedule(String)
    case invalidRoutineID(String)
    // As `jobNotInRecallBlock`, for routines: only a routine this turn's recall block
    // listed can be paused.
    case routineNotInRecallBlock(RoutineShortID)

    // Whether the tag was about routines, so a refusal can say "routine" rather than
    // "job", and routines being off can be said first.
    public var isAboutRoutines: Bool {
        switch self {
        case .malformedRoutineTag, .missingRoutineTitle, .missingRoutineBrief, .invalidRoutineSchedule, .invalidRoutineID, .routineNotInRecallBlock:
            return true
        case .malformedTag, .unknownAction, .missingTitle, .missingBrief, .invalidJobID, .jobNotInRecallBlock, .missingFollowUpText, .invalidMacAppsField:
            return false
        }
    }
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
// Both remove the same tags the same way (a test holds the shown text equal to
// `answerText(ofReplyText:)`), so what is shown never holds a tag or a brief.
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
//   `[JOB:start:<title>|apps=calendar,files]` also asks for the built-in Mac apps
//   connector's groups (plan Revision 1 item 8): the apps field is the last unescaped-"|"
//   field of the tag and starts with `apps=` (`MacAppsDirectiveField`). It sits inside the
//   tag, so the brief, which only begins after the tag's "]", can never set it. A tag
//   without the field (every tag written before it) is read as before: any unescaped "|"
//   that doesn't begin an apps field stays part of the title. A title wanting a literal
//   "|apps=" writes "\|".
// - `[JOB:continue:<shortID>]` followed by the follow-up text.
// - `[JOB:cancel:<shortID>]`; any text after it is ignored.
// - `[JOB:routine:<schedule>|<title>]` followed by the brief each run starts with. The
//   schedule comes first in `RoutineSchedule`'s directive text (`daily 08:00`,
//   `weekdays 07:30`, `every 3h`), then "|", then the title, escaped as a start title is
//   (so a "|" in it is written "\|"). "|" rather than ":" separates them because
//   the schedule's own time holds a ":"; it is the separator NEXT items already use, read
//   by the same escaped reader. Kept inside the JOB tag rather than a tag of its own, so
//   the rules every `[JOB:` already has hold for it unchanged: never spoken or shown
//   (the display filter holds back any `[J…`), the brief never remembered.
// - `[JOB:pauseroutine:<routineShortID>]`; any text after it is ignored. One word, like
//   the other actions, which end at the first ":".
// The action and the id are case-insensitive. Continue and cancel only accept ids in
// `jobShortIDsInRecallBlock`, and pause only ids in `routineShortIDsInRecallBlock`.
public struct AgentReplyStreamParser: Sendable {
    static let jobTagOpening = "[JOB:"
    static let nextTagOpening = "[NEXT:"
    static let pointTagOpening = "[POINT:"
    static let tagClosing: Character = "]"
    static let tagFieldSeparator: Character = ":"
    static let titleEscapeCharacter: Character = "\\"
    // Between a routine tag's schedule and its title (see the grammar above).
    static let routineFieldSeparator: Character = "|"
    // Separates a start tag's title from its apps field, the same "|" routine tags and
    // NEXT items use.
    static let startFieldSeparator: Character = "|"

    private let jobShortIDsInRecallBlock: Set<JobShortID>
    private let routineShortIDsInRecallBlock: Set<RoutineShortID>
    private var spokenSentenceChunker = SpokenSentenceChunker()
    private var displayableReplyTextFilter = DisplayableReplyTextFilter()

    // With no routine ids (the default) no routine can be paused, which is safe: a turn
    // without a recall block offers none.
    public init(jobShortIDsInRecallBlock: Set<JobShortID>, routineShortIDsInRecallBlock: Set<RoutineShortID> = []) {
        self.jobShortIDsInRecallBlock = jobShortIDsInRecallBlock
        self.routineShortIDsInRecallBlock = routineShortIDsInRecallBlock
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
        let (textBeforeJobTag, jobTagRange) = Self.splittingAtJobTag(heldBackText[...])
        // Without its NEXT tags, so a POINT tag written before one still ends the text.
        let (textWithoutNextTags, writtenSuggestedNextSteps) = Self.removingTags([.next], from: textBeforeJobTag)

        // Only the text before the JOB tag is spoken: whatever follows it may be a brief.
        var remainingTextChunker = SpokenSentenceChunker()
        let spokenRemainder = Self.answerText(ofReplyText: heldBackText[...])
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

    // The answer as the end-of-reply reading defines it: `replyText` up to its first
    // `[JOB:` tag, without its NEXT and POINT tags. What is spoken at the end is read
    // from it, and a test holds the text `DisplayableReplyTextFilter` shows while the
    // reply streams equal to it for the whole reply.
    static func answerText(ofReplyText replyText: Substring) -> String {
        removingTags([.next, .point], from: splittingAtJobTag(replyText).textBeforeJobTag).textWithoutTags
    }

    // `text` up to its first `[JOB:` (any case), and where that tag opening is. Nothing
    // from it onward is spoken or shown, even when the tag is malformed or sits inside
    // another tag: whatever follows it may be a brief.
    static func splittingAtJobTag(_ text: Substring) -> (textBeforeJobTag: Substring, jobTagRange: Range<Substring.Index>?) {
        let jobTagRange = text.range(of: jobTagOpening, options: .caseInsensitive)
        return (jobTagRange.map { text[..<$0.lowerBound] } ?? text, jobTagRange)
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
            return try Self.parseJobStart(textAfterAction)
        case "continue":
            let (jobShortID, followUpText) = try splitJobShortID(from: textAfterAction)
            guard !followUpText.isEmpty else { throw .missingFollowUpText }
            return .continueJob(jobShortID, followUpText: followUpText)
        case "cancel":
            let (jobShortID, _) = try splitJobShortID(from: textAfterAction)
            return .cancel(jobShortID)
        case "routine":
            return try Self.parseRoutineCreation(textAfterAction)
        case "pauseroutine":
            return .pauseRoutine(try readRoutineShortID(from: textAfterAction))
        default:
            throw .unknownAction(action)
        }
    }

    // `textAfterAction` is everything after "[JOB:start:": `<title>]` or
    // `<title>|apps=<groups>]`, then the brief.
    private static func parseJobStart(_ textAfterAction: Substring) throws(JobDirectiveRejection) -> JobDirective {
        guard let escapedTagBody = readEscapedTagBody(from: textAfterAction, fieldSeparator: startFieldSeparator),
              let lastField = escapedTagBody.fields.last else {
            throw .malformedTag
        }
        var titleFields = escapedTagBody.fields
        var requestedMacAppGroups: [MacToolGroup] = []
        if titleFields.count > 1, MacAppsDirectiveField.isAppsField(lastField) {
            guard let readGroups = MacAppsDirectiveField.requestedGroups(fromAppsField: lastField) else {
                throw .invalidMacAppsField(lastField.trimmingCharacters(in: .whitespaces))
            }
            requestedMacAppGroups = readGroups
            titleFields.removeLast()
        }
        // An unescaped "|" that didn't start the apps field was part of the title, as it
        // was before the field existed.
        let title = titleFields.joined(separator: String(startFieldSeparator)).trimmingCharacters(in: .whitespaces)
        let brief = textAfterAction[textAfterAction.index(after: escapedTagBody.tagClosingIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw .missingTitle }
        guard !brief.isEmpty else { throw .missingBrief }
        return .start(title: title, brief: brief, requestedMacAppGroups: requestedMacAppGroups)
    }

    // `textAfterAction` is everything after "[JOB:routine:": `<schedule>|<title>]` then
    // the brief. There must be exactly two fields, and the schedule must be one of
    // `RoutineSchedule`'s directive forms.
    private static func parseRoutineCreation(_ textAfterAction: Substring) throws(JobDirectiveRejection) -> JobDirective {
        guard let escapedTagBody = readEscapedTagBody(from: textAfterAction, fieldSeparator: routineFieldSeparator),
              escapedTagBody.fields.count == 2 else {
            throw .malformedRoutineTag
        }
        let writtenSchedule = escapedTagBody.fields[0].trimmingCharacters(in: .whitespaces)
        let title = escapedTagBody.fields[1].trimmingCharacters(in: .whitespaces)
        guard let schedule = RoutineSchedule(directiveText: writtenSchedule) else {
            throw .invalidRoutineSchedule(writtenSchedule)
        }
        guard !title.isEmpty else { throw .missingRoutineTitle }
        let brief = textAfterAction[textAfterAction.index(after: escapedTagBody.tagClosingIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brief.isEmpty else { throw .missingRoutineBrief }
        return .createRoutine(title: title, schedule: schedule, brief: brief)
    }

    // Reads a routine's short id up to the closing "]" and checks it was offered in the
    // recall block.
    private func readRoutineShortID(from textAfterAction: Substring) throws(JobDirectiveRejection) -> RoutineShortID {
        guard let tagClosingIndex = textAfterAction.firstIndex(where: { $0 == Self.tagClosing || $0.isNewline }),
              textAfterAction[tagClosingIndex] == Self.tagClosing else {
            throw .malformedRoutineTag
        }
        let writtenRoutineShortID = textAfterAction[..<tagClosingIndex].trimmingCharacters(in: .whitespaces)
        guard let routineShortID = RoutineShortID(parsing: writtenRoutineShortID) else {
            throw .invalidRoutineID(writtenRoutineShortID)
        }
        guard routineShortIDsInRecallBlock.contains(routineShortID) else {
            throw .routineNotInRecallBlock(routineShortID)
        }
        return routineShortID
    }

    // Reads a tag body in which "\" makes the next character literal, up to its first
    // unescaped "]", for JOB titles, routine tags and NEXT items alike. With a `fieldSeparator`, the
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

// Which tags `AgentReplyStreamParser.removingTags(_:from:)` takes out of reply text.
struct RemovedReplyTagKinds: OptionSet, Sendable {
    let rawValue: Int

    static let next = RemovedReplyTagKinds(rawValue: 1 << 0)
    static let point = RemovedReplyTagKinds(rawValue: 1 << 1)
}

// Removing NEXT and POINT tags from finished reply text, for the end-of-reply reading
// and for speech. `DisplayableReplyTextFilter` hides them the same way while the reply
// streams; a test holds the two equal.
extension AgentReplyStreamParser {
    // Takes the place of a removed NEXT or POINT tag when the text before it doesn't end
    // in whitespace. Without it the text on the tag's two sides could join into a new
    // tag: taking the NEXT tag out of "[PO[NEXT:x]INT:3,4]" would leave a live
    // "[POINT:3,4]", and "[JO[NEXT:x]B:start:…]" a JOB tag that is spoken and shown.
    // Every tag opening starts with "[" and holds no whitespace, so a space can't be
    // part of one.
    static let separatorReplacingRemovedTag = " "

    // What replaces a NEXT or POINT tag removed right after `characterBeforeTag` (nil at
    // the start of the text): `separatorReplacingRemovedTag`, unless that character is
    // whitespace or there is none, since then nothing can join. The one rule for every
    // place that removes these tags from a reply.
    static func textReplacingRemovedTag(after characterBeforeTag: Character?) -> String {
        guard let characterBeforeTag, !characterBeforeTag.isWhitespace else {
            return ""
        }
        return separatorReplacingRemovedTag
    }

    // Removes the `removedTagKinds` tags from `text` in one pass from the left, each
    // replaced as `textReplacingRemovedTag(after:)` says. Also returns the items of the
    // first NEXT tag that closes on its own line (nil if none does, or NEXT tags aren't
    // removed).
    // - `[NEXT:…]` (any case) runs to its first unescaped "]" ("\" escapes the next
    //   character); one cut off by the end of its line or of `text` is removed up to
    //   there, so it is never spoken or shown, and gives no suggestions. The line break
    //   stays: it is outside the tag.
    // - `[POINT:…]` (any case) runs to its first "]", or to the end of `text`. When NEXT
    //   tags are removed too, a NEXT tag inside it is read as a NEXT tag first, so that
    //   tag's "]" doesn't end the POINT tag.
    static func removingTags(_ removedTagKinds: RemovedReplyTagKinds, from text: Substring) -> (textWithoutTags: String, firstNextTagItems: [String]?) {
        var textWithoutTags = ""
        var firstNextTagItems: [String]?
        var remainingText = text
        while let (tagKind, tagOpeningRange) = firstTagOpening(of: removedTagKinds, in: remainingText) {
            textWithoutTags += remainingText[..<tagOpeningRange.lowerBound]
            textWithoutTags += textReplacingRemovedTag(after: textWithoutTags.last)
            let textAfterTagOpening = remainingText[tagOpeningRange.upperBound...]
            if tagKind == .next {
                let (textAfterTag, nextTagItems) = skippingNextTagBody(textAfterTagOpening)
                firstNextTagItems = firstNextTagItems ?? nextTagItems
                remainingText = textAfterTag
            } else {
                remainingText = skippingPointTagBody(
                    textAfterTagOpening,
                    readingNextTagsInside: removedTagKinds.contains(.next),
                    firstNextTagItems: &firstNextTagItems
                )
            }
        }
        textWithoutTags += remainingText
        return (textWithoutTags, firstNextTagItems)
    }

    // The earliest NEXT or POINT tag opening in `text`, of the kinds asked for.
    private static func firstTagOpening(of tagKinds: RemovedReplyTagKinds, in text: Substring) -> (RemovedReplyTagKinds, Range<Substring.Index>)? {
        var tagOpeningsFound: [(RemovedReplyTagKinds, Range<Substring.Index>)] = []
        if tagKinds.contains(.next), let nextTagRange = text.range(of: nextTagOpening, options: .caseInsensitive) {
            tagOpeningsFound.append((.next, nextTagRange))
        }
        if tagKinds.contains(.point), let pointTagRange = text.range(of: pointTagOpening, options: .caseInsensitive) {
            tagOpeningsFound.append((.point, pointTagRange))
        }
        return tagOpeningsFound.min { $0.1.lowerBound < $1.1.lowerBound }
    }

    // `textAfterTagOpening` is everything after "[NEXT:". Returns the text after the tag
    // (from the line break when the tag is cut off there) and its items when it closes.
    private static func skippingNextTagBody(_ textAfterTagOpening: Substring) -> (textAfterTag: Substring, nextTagItems: [String]?) {
        if let escapedTagBody = readEscapedTagBody(from: textAfterTagOpening, fieldSeparator: SuggestedNextSteps.itemSeparator) {
            return (textAfterTagOpening[textAfterTagOpening.index(after: escapedTagBody.tagClosingIndex)...], escapedTagBody.fields)
        }
        let lineEndIndex = textAfterTagOpening.firstIndex(where: \.isNewline) ?? textAfterTagOpening.endIndex
        return (textAfterTagOpening[lineEndIndex...], nil)
    }

    // `textAfterTagOpening` is everything after "[POINT:". Returns the text after the tag.
    private static func skippingPointTagBody(
        _ textAfterTagOpening: Substring,
        readingNextTagsInside: Bool,
        firstNextTagItems: inout [String]?
    ) -> Substring {
        var remainingTagText = textAfterTagOpening
        while true {
            let tagClosingIndex = remainingTagText.firstIndex(of: tagClosing)
            if readingNextTagsInside,
               let nextTagRange = remainingTagText.range(of: nextTagOpening, options: .caseInsensitive),
               tagClosingIndex.map({ nextTagRange.lowerBound < $0 }) ?? true {
                // A NEXT tag cut off by its line leaves the line break, still inside this tag.
                let (textAfterNextTag, nextTagItems) = skippingNextTagBody(remainingTagText[nextTagRange.upperBound...])
                firstNextTagItems = firstNextTagItems ?? nextTagItems
                remainingTagText = textAfterNextTag
                continue
            }
            guard let tagClosingIndex else {
                return remainingTagText[remainingTagText.endIndex...]
            }
            return remainingTagText[remainingTagText.index(after: tagClosingIndex)...]
        }
    }
}
