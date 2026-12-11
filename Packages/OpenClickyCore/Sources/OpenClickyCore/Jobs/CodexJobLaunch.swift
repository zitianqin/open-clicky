import Foundation

// What a Codex job turn is started with, and the check of the thread Codex started.
// Each turn runs in a new ephemeral thread on a new `codex app-server` (plan §2.3), so
// everything the thread knows of the job comes from here: the instructions, and a turn
// text built from the record (`turnText(of:jobRecord:)`).
enum CodexJobLaunch {
    // MARK: - Instructions

    // Codex's lines of `JobInstructions`: its commands run in Codex's sandbox, which
    // writes only to the job folder and has no network (FINDINGS §34), and it plans with
    // `update_plan`, which the card shows (FINDINGS §7).
    static let instructionLines = JobInstructions.AgentSpecificLines(
        workingFolderLine: "Your working folder is this job's own folder. Your commands run in a sandbox: they can write only inside this folder and have no network. "
            + "You can read files outside it that the brief names. Anything that needs more is refused, so don't ask for it.",
        planningLine: "For work with several steps, plan it with update_plan and keep each step's status current."
    )

    static func developerInstructions(for jobRecord: JobRecord) -> String {
        JobInstructions.instructions(agentSpecificLines: instructionLines, attachedSkills: jobRecord.attachedSkills)
    }

    // MARK: - Turn text

    // How much of an earlier turn's details goes into a later turn's text: the summary
    // and the start of the details say what was done; memory.md, which the job keeps
    // itself, has the rest.
    static let maximumEarlierTurnDetailsCharacterCount = 2_000

    // The whole input of a turn's new thread: the brief, then what earlier turns asked
    // for and ended with (`JobRecord.answeredTurns`), then what this turn asks, if it
    // isn't the brief.
    static func turnText(of turn: JobTurn, jobRecord: JobRecord) -> String {
        var sections = [jobRecord.brief]
        if !jobRecord.answeredTurns.isEmpty {
            let earlierTurnLines = jobRecord.answeredTurns.map { answeredTurn in
                let details = answeredTurn.finalMessage.details
                let shownDetails = details.count > maximumEarlierTurnDetailsCharacterCount
                    ? String(details.prefix(maximumEarlierTurnDetailsCharacterCount)) + "…"
                    : details
                return """
                    - Asked: \(answeredTurn.turn.laterTurnText ?? "the brief above")
                      You answered: \(answeredTurn.finalMessage.spokenSummary)
                      Details: \(shownDetails)
                    """
            }
            sections.append((["Earlier turns of this job, oldest first (memory.md has your own notes):"] + earlierTurnLines).joined(separator: "\n"))
        }
        if let laterTurnText = turn.laterTurnText {
            sections.append(jobRecord.answeredTurns.isEmpty ? laterTurnText : "Now: \(laterTurnText)")
        }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - Before the spawn

    // A `.codex` folder in the job folder would be read as project configuration by every
    // later turn (FINDINGS §36), so a job holding one is refused before Codex starts.
    // Codex's sandbox refuses to create it (`codex-job-dotcodex-write-refused`), so one
    // there came from outside the job.
    static let projectConfigurationFolderName = ".codex"

    // Why the job folder can't be used, or nil. Reads the folder entry only (`lstat`): a
    // link named `.codex` counts too.
    static func jobFolderProblem(_ workspace: JobWorkspace) -> String? {
        var fileStatus = stat()
        let projectConfigurationPath = workspace.folderURL.appending(path: projectConfigurationFolderName).path
        guard lstat(projectConfigurationPath, &fileStatus) != 0 else {
            return "The job folder holds a \(projectConfigurationFolderName) folder, which Codex would read as its settings. Remove it from the job folder, then Resume"
        }
        return nil
    }

    // MARK: - Start check

    // The thread Codex started must be the one asked for before any turn is sent: the
    // job's folder and approvals (`CodexJobThreadSettings`, the rule every settings
    // report is held to as well), plus what only `thread/start` answers. Returns why
    // not, or nil.
    static func threadStartProblem(_ threadStartResult: CodexJobThreadStartResult, codexHome: String?, jobFolderPath: String) -> String? {
        let jobThreadSettings = CodexJobThreadSettings(jobFolderPath: jobFolderPath)
        if let folderAndApprovalsProblem = jobThreadSettings.folderAndApprovalsProblem(
            cwd: threadStartResult.cwd,
            approvalPolicy: threadStartResult.approvalPolicy,
            approvalsReviewer: threadStartResult.approvalsReviewer,
            activePermissionProfile: threadStartResult.activePermissionProfile
        ) {
            return folderAndApprovalsProblem
        }
        // The thread's own sandbox, from the `workspace-write` mode. Not held to
        // `isConfined(within:)`: Codex reports this mode without the /tmp exclusions
        // (measured on 0.167.0), which each turn's `sandboxPolicy` then adds and the
        // settings report confirms. Here only what no turn changes back is checked:
        // workspace-write, no network, nothing writable but the job folder.
        let sandbox = threadStartResult.sandbox
        guard sandbox.type == CodexSandboxPolicy.workspaceWriteType,
              !sandbox.networkAccess,
              sandbox.writableRoots.allSatisfy(jobThreadSettings.isJobFolder) else {
            return "Codex started the job with a looser sandbox"
        }
        // Instructions only from Codex's own home (its global AGENTS.md;
        // `project_doc_max_bytes=0` keeps the folder's out). Without Codex's home nothing
        // can be told apart, so any source fails.
        let resolvedCodexHome = codexHome.map(CodexJobThreadSettings.pathWithLinksResolved)
        for instructionSource in threadStartResult.instructionSources {
            let sourceFolder = (instructionSource as NSString).deletingLastPathComponent
            guard let resolvedCodexHome, CodexJobThreadSettings.pathWithLinksResolved(sourceFolder) == resolvedCodexHome else {
                return "Codex read instructions from outside its own settings folder"
            }
        }
        return nil
    }
}

// A job's `thread/start` answer, as far as `CodexJobLaunch.threadStartProblem` checks it.
struct CodexJobThreadStartResult: Sendable, Equatable, Decodable {
    struct Thread: Sendable, Equatable, Decodable {
        let id: String
    }

    let thread: Thread
    let cwd: String
    let approvalPolicy: String
    let approvalsReviewer: String?
    let sandbox: CodexSandboxPolicy
    // JSON null decodes as nil.
    let activePermissionProfile: JobJSONValue?
    // The instruction files Codex read for the thread (its global AGENTS.md, if any).
    let instructionSources: [String]
}
