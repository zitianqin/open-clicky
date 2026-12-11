import Foundation

// What one turn of a job sends its agent. Agent-neutral: a Claude job and a Codex job
// run the same kinds of turn.
public enum JobTurn: Codable, Sendable, Hashable {
    // The job's first turn: the brief.
    case initialBrief
    // A later turn in the job's existing conversation: the user's follow-up.
    case followUp(message: String)
    // Resume of a job whose last turn the agent had answered (it was cancelled,
    // interrupted or failed partway): there is no message of the user's to send, so the
    // agent is told to carry on. A follow-up queued with it replaces it.
    case continueWhereItStopped

    // What a Resume with no message of the user's tells the agent.
    static let continueWhereItStoppedText = "You were stopped before you finished. Carry on with the job from where you stopped; what you did so far is in the job folder."

    // The text the turn sends: the brief on the first turn, the user's message (or the
    // carry-on line) after. A later turn in a new conversation (`isNewConversation`: no
    // earlier turn's model answered, or the agent lost the conversation) carries the
    // brief too, since this conversation has never seen it.
    func text(of jobRecord: JobRecord, isNewConversation: Bool) -> String {
        let laterTurnText: String
        switch self {
        case .initialBrief:
            return jobRecord.brief
        case .followUp(let message):
            laterTurnText = message
        case .continueWhereItStopped:
            laterTurnText = Self.continueWhereItStoppedText
        }
        return isNewConversation ? jobRecord.brief + "\n\n" + laterTurnText : laterTurnText
    }
}
