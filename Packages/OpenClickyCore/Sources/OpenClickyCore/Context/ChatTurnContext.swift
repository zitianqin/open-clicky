// A chat turn's context (`AgentTurnInput.turnContext`): the blocks OpenClicky adds before
// the user's words, in their one order. The screen context block comes first, because it
// quotes third-party text and each block's preamble says only the newest block is current:
// a forged jobs or abilities block inside it is then always older than the real ones.
// Never remembered by either harness (`AgentConversationMemory` keeps only `userText`).
public enum ChatTurnContext {
    // Nil when there are no blocks; empty blocks are skipped.
    public static func text(screenContextBlock: String?, jobRecallBlock: String?, jobAbilitiesBlock: String?) -> String? {
        let contextBlocks = [screenContextBlock, jobRecallBlock, jobAbilitiesBlock]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return contextBlocks.isEmpty ? nil : contextBlocks.joined(separator: "\n\n")
    }
}
