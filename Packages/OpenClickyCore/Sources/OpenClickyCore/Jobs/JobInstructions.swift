import Foundation

// The instructions every background job gets, whichever agent runs it: who it works
// for, its folder's layout, memory.md, the final message and the skills copied into its
// folder. Each agent fills in its own lines about what its tools can reach and how it
// keeps its plan (`ClaudeJobLaunchArguments.claudeInstructionLines`).
enum JobInstructions {
    // The lines that differ between agents, each placed where it belongs among the shared ones.
    struct AgentSpecificLines: Sendable {
        // What the job's tools can reach outside its folder.
        let workingFolderLine: String
        // Which tool keeps the plan the card shows.
        let planningLine: String
    }

    // The base instructions with the agent's lines, then the job's skills, if any. Sent
    // on every turn, the skills from the record, so every turn lists the same ones.
    static func instructions(agentSpecificLines: AgentSpecificLines, attachedSkills: [JobAttachedSkill]) -> String {
        let baseInstructions = baseInstructions(agentSpecificLines: agentSpecificLines)
        guard !attachedSkills.isEmpty else { return baseInstructions }
        let skillIndexLines = attachedSkills.map { attachedSkill in
            "- \(attachedSkill.name) (\(attachedSkill.skillFileRelativePath)): \(attachedSkill.description)"
        }
        return ([baseInstructions, skillsInstructions] + skillIndexLines).joined(separator: "\n")
    }

    // How a job uses the skills copied into its folder (`JobSkillSnapshot`). They aren't
    // the agent's own skills (nothing loaded, nothing pre-allowed): the job reads one like
    // any file. Skills written for other agents name tools a job doesn't have.
    static let skillsInstructions = """
        Skills: the user enabled these instructions for jobs, and a copy of each is in \(JobWorkspace.skillsFolderName)/ in your folder. \
        When one fits the job, Read its SKILL.md first and follow it. \
        A skill may name tools or other skills you don't have: use the tools you have, and say which steps you skipped.
        """

    private static func baseInstructions(agentSpecificLines: AgentSpecificLines) -> String {
        """
        You are working on a background job for the user of OpenClicky, a voice assistant. \
        Nobody is watching you work and you can't ask questions: make reasonable assumptions and say what they were.
        - \(agentSpecificLines.workingFolderLine)
        - Put everything you make for the user in \(JobWorkspace.outputFolderName)/. Use \(JobWorkspace.temporaryFolderName)/ for scratch files.
        - Read \(JobWorkspace.memoryFileName) before you start. Before you finish, update it with what you did, what you learned and what is left, so a later turn can carry on.
        - \(agentSpecificLines.planningLine)
        - End every turn with the structured final message: spokenSummary is read aloud, so keep it short and plain.
        """
    }
}
