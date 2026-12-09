// Builds the system prompt for a new agent session. When a session is replaced (to
// shed accumulated screenshots, or to switch model), the new one is told what was said
// recently so the conversation carries on; screenshots are left out on purpose.
enum AgentSessionSystemPrompt {
    static func compose(baseSystemPrompt: String, recentExchanges: [AgentConversationExchange]) -> String {
        guard !recentExchanges.isEmpty else {
            return baseSystemPrompt
        }
        let transcript = recentExchanges
            .map { exchange in "User: \(exchange.userText)\nYou: \(exchange.assistantText)" }
            .joined(separator: "\n\n")
        return """
        \(baseSystemPrompt)

        Earlier in this conversation (text only; the screenshots from those turns are no longer available):

        \(transcript)
        """
    }
}
