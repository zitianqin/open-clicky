import Foundation

// What the shelf's message composer does with its draft and its one Send/Stop button.
//
// There is no length cap. What the user typed or pasted is theirs to send: cutting it
// short would send something they didn't write, and refusing it would leave them
// guessing at a limit. The agent's CLI enforces its own context limit and reports going
// over it as an error, which the transcript shows. Memory stays bounded by count
// (`AgentHarnessLimits.maximumRememberedExchanges`), as it is for long voice messages.
public enum MessageComposerRules {
    // What the composer's button does.
    // - send: sends the draft (shown while no answer is in flight)
    // - stop: ends the answer in flight (Return with new text still sends, replacing it)
    public enum PrimaryAction: Equatable, Sendable {
        case send
        case stop
    }

    // The message a draft sends: the draft without leading and trailing whitespace and
    // line breaks (line breaks inside it are kept), or nil when nothing is left.
    public static func messageToSend(fromDraft draftText: String) -> String? {
        let trimmedDraftText = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedDraftText.isEmpty ? nil : trimmedDraftText
    }

    // Stop while an answer is in flight (thinking, speaking or shown silently), so the
    // button always ends what is going on; Send otherwise.
    public static func primaryAction(isAnswerInFlight: Bool) -> PrimaryAction {
        isAnswerInFlight ? .stop : .send
    }
}
