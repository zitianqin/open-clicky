import Foundation
import Testing
@testable import OpenClickyCore

struct ConversationTranscriptTests {
    private func replyEnding(displayableRemainder: String = "", suggestedNextSteps: [String] = []) -> AgentReplyEnding {
        AgentReplyEnding(
            remainingSentences: [],
            displayableRemainder: displayableRemainder,
            pointTarget: nil,
            suggestedNextSteps: suggestedNextSteps,
            jobDirective: nil
        )
    }

    @Test func anAnswerStreamsThenFinishesWithItsSuggestions() throws {
        var transcript = ConversationTranscript()
        let entryID = transcript.userSent("where's save?", origin: .typed)
        transcript.answerTextAppended("top left,\n", to: entryID)
        transcript.answerTextAppended("under File. ", to: entryID)
        #expect(transcript.entries.first?.state == .streaming)

        transcript.finished(entryID, with: replyEnding(displayableRemainder: "\n", suggestedNextSteps: ["and export?"]))
        let finishedEntry = try #require(transcript.entries.first)
        #expect(finishedEntry.origin == .typed)
        #expect(finishedEntry.userText == "where's save?")
        // Line breaks inside the answer stay; whitespace left before the removed tags goes.
        #expect(finishedEntry.answerText == "top left,\nunder File.")
        #expect(finishedEntry.suggestedNextSteps == ["and export?"])
        #expect(finishedEntry.state == .answered)
    }

    // A cancelled turn keeps what streamed, and a late ending can't give it suggestions.
    @Test func aStoppedAnswerTakesNoSuggestionsOrLateText() throws {
        var transcript = ConversationTranscript()
        let entryID = transcript.userSent("tell me a story", origin: .voice)
        transcript.answerTextAppended("once upon", to: entryID)
        transcript.stopped(entryID)
        transcript.answerTextAppended(" a time", to: entryID)
        transcript.finished(entryID, with: replyEnding(suggestedNextSteps: ["go on"]))
        transcript.failed(entryID, message: "too late")

        let stoppedEntry = try #require(transcript.entries.first)
        #expect(stoppedEntry.state == .stopped)
        #expect(stoppedEntry.answerText == "once upon")
        #expect(stoppedEntry.suggestedNextSteps == [])
    }

    @Test func aFailedAnswerSaysWhy() throws {
        var transcript = ConversationTranscript()
        let entryID = transcript.userSent("hi", origin: .voice)
        transcript.failed(entryID, message: "Codex usage limit reached")
        #expect(try #require(transcript.entries.first).state == .failed(message: "Codex usage limit reached"))
    }

    // One turn runs at a time: a new message stops the one in flight, and suggestions
    // only belong to the latest answer.
    @Test func aNewMessageStopsTheStreamingOneAndClearsOldSuggestions() {
        var transcript = ConversationTranscript()
        let answeredEntryID = transcript.userSent("first", origin: .voice)
        transcript.finished(answeredEntryID, with: replyEnding(suggestedNextSteps: ["second"]))
        let interruptedEntryID = transcript.userSent("second", origin: .suggestion)
        let latestEntryID = transcript.userSent("third", origin: .typed)

        #expect(transcript.entries.map(\.id) == [answeredEntryID, interruptedEntryID, latestEntryID])
        #expect(transcript.entries.map(\.state) == [.answered, .stopped, .streaming])
        #expect(transcript.entries.allSatisfy { $0.suggestedNextSteps.isEmpty })
    }

    // The screen never shows more than the agent remembers.
    @Test func theOldestEntriesGoPastTheCap() {
        var transcript = ConversationTranscript()
        let entryCount = ConversationTranscript.maximumShownEntryCount + 2
        for messageNumber in 1...entryCount {
            let entryID = transcript.userSent("message \(messageNumber)", origin: .voice)
            transcript.finished(entryID, with: replyEnding())
        }
        #expect(ConversationTranscript.maximumShownEntryCount == AgentHarnessLimits.maximumRememberedExchanges)
        #expect(transcript.entries.count == ConversationTranscript.maximumShownEntryCount)
        #expect(transcript.entries.first?.userText == "message 3")
        #expect(transcript.entries.last?.userText == "message \(entryCount)")
    }

    // After a new chat, events for the old entries change nothing.
    @Test func aNewConversationClearsIt() {
        var transcript = ConversationTranscript()
        let entryID = transcript.userSent("hi", origin: .voice)
        transcript.startedNewConversation(withAgentNamed: "Codex")
        transcript.answerTextAppended("hello", to: entryID)
        transcript.finished(entryID, with: replyEnding(suggestedNextSteps: ["and?"]))
        #expect(transcript.entries.isEmpty)
        #expect(transcript.newConversationAgentDisplayName == "Codex")
    }

    // The divider isn't an entry: it doesn't take a place under the cap, and it stays
    // above the entries of the conversation it started.
    @Test func theNewChatDividerIsNotAnEntry() {
        var transcript = ConversationTranscript()
        #expect(transcript.newConversationAgentDisplayName == nil)
        transcript.startedNewConversation(withAgentNamed: "Claude Code")
        for messageNumber in 1...ConversationTranscript.maximumShownEntryCount {
            let entryID = transcript.userSent("message \(messageNumber)", origin: .typed)
            transcript.finished(entryID, with: replyEnding())
        }
        #expect(transcript.entries.count == ConversationTranscript.maximumShownEntryCount)
        #expect(transcript.entries.first?.userText == "message 1")
        #expect(transcript.newConversationAgentDisplayName == "Claude Code")
    }

    // Voice answers are spoken and typed ones aren't; a suggestion follows the answer
    // it was offered under.
    @Test func aSuggestionIsSpokenOnlyIfTheAnswerItCameFromWas() {
        var transcript = ConversationTranscript()
        transcript.userSent("from a suggestion with nothing before it", origin: .suggestion)
        transcript.userSent("typed", origin: .typed)
        transcript.userSent("suggested under a typed answer", origin: .suggestion)
        transcript.userSent("spoken", origin: .voice)
        transcript.userSent("suggested under a spoken answer", origin: .suggestion)
        #expect(transcript.entries.map(\.isAnswerSpoken) == [true, false, false, true, true])
    }

    // A silent answer shows what became of its JOB directive, once it's answered.
    @Test func aJobDirectiveOutcomeIsAddedToAnAnsweredEntry() throws {
        var transcript = ConversationTranscript()
        let entryID = transcript.userSent("start a report", origin: .typed)
        transcript.jobDirectiveOutcomeAdded("too early", to: entryID)
        #expect(try #require(transcript.entries.first).jobDirectiveOutcomeLine == nil)
        transcript.finished(entryID, with: replyEnding())
        transcript.jobDirectiveOutcomeAdded("Jobs aren't available with Codex", to: entryID)
        #expect(try #require(transcript.entries.first).jobDirectiveOutcomeLine == "Jobs aren't available with Codex")
    }
}

struct MessageComposerRulesTests {
    @Test func onlyADraftWithTextIsSentTrimmedWithItsInnerLineBreaks() {
        #expect(MessageComposerRules.messageToSend(fromDraft: "") == nil)
        #expect(MessageComposerRules.messageToSend(fromDraft: " \n\t ") == nil)
        #expect(MessageComposerRules.messageToSend(fromDraft: "  where's save?\n") == "where's save?")
        #expect(MessageComposerRules.messageToSend(fromDraft: "line one\nline two") == "line one\nline two")
    }

    @Test func theButtonStopsWhileAnAnswerIsInFlight() {
        #expect(MessageComposerRules.primaryAction(isAnswerInFlight: true) == .stop)
        #expect(MessageComposerRules.primaryAction(isAnswerInFlight: false) == .send)
    }
}
