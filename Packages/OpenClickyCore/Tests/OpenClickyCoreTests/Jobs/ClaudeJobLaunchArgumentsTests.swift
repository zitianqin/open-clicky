import Foundation
import Testing
@testable import OpenClickyCore

struct ClaudeJobLaunchArgumentsTests {
    private let jobRecord = JobRecord(
        id: JobID(uuid: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!),
        title: "Trip plan",
        brief: "Plan three days in Kyoto.",
        agentKind: .claudeCode,
        modelIdentifier: "haiku",
        autonomyLevel: .askEachTime,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000)
    )

    // The value that follows `flag`, or nil if the flag is absent.
    private func value(of flag: String, in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: flag), arguments.indices.contains(flagIndex + 1) else { return nil }
        return arguments[flagIndex + 1]
    }

    private let establishedClaudeSessionID = "0a1b2c3d-0000-4000-8000-000000000001"

    private var establishedJobRecord: JobRecord {
        var establishedJobRecord = jobRecord
        establishedJobRecord.establishedClaudeSessionID = establishedClaudeSessionID
        return establishedJobRecord
    }

    // Every spawn without an established session gets a new id of its own: one whose
    // turn ended before the model answered can't be created again (FINDINGS §11).
    @Test func turnsWithoutAnEstablishedSessionStartANewOneEachTime() {
        let firstSessionChoice = ClaudeJobSessionChoice.forNextTurn(of: jobRecord)
        let secondSessionChoice = ClaudeJobSessionChoice.forNextTurn(of: jobRecord)
        guard case .startNewSession(let firstSessionID) = firstSessionChoice,
              case .startNewSession(let secondSessionID) = secondSessionChoice else {
            Issue.record("Expected new sessions, got \(firstSessionChoice) and \(secondSessionChoice)")
            return
        }
        #expect(firstSessionID != secondSessionID)
        #expect(firstSessionID == firstSessionID.lowercased())

        let arguments = ClaudeJobLaunchArguments.arguments(for: jobRecord, sessionChoice: firstSessionChoice, turnConnectors: [])
        #expect(value(of: "--session-id", in: arguments) == firstSessionID)
        #expect(!arguments.contains("--resume"))
        #expect(value(of: "--model", in: arguments) == "haiku")
    }

    @Test func establishedSessionIsResumedWithTheSchemaAgain() {
        let sessionChoice = ClaudeJobSessionChoice.forNextTurn(of: establishedJobRecord)
        #expect(sessionChoice == .resumeEstablishedSession(sessionID: establishedClaudeSessionID))
        let arguments = ClaudeJobLaunchArguments.arguments(for: establishedJobRecord, sessionChoice: sessionChoice, turnConnectors: [])
        #expect(value(of: "--resume", in: arguments) == establishedClaudeSessionID)
        #expect(!arguments.contains("--session-id"))
        #expect(value(of: "--json-schema", in: arguments) == JobFinalMessageSchema.json)
    }

    // What a Claude job with no skills or connectors is told, written out so a change to
    // the shared instructions can't change it unnoticed.
    let expectedBaseInstructions = """
        You are working on a background job for the user of OpenClicky, a voice assistant. \
        Nobody is watching you work and you can't ask questions: make reasonable assumptions and say what they were.
        - Your working folder is this job's own folder. Your file tools can't reach outside it, so don't try.
        - Put everything you make for the user in output/. Use tmp/ for scratch files.
        - Read memory.md before you start. Before you finish, update it with what you did, what you learned and what is left, so a later turn can carry on.
        - For work with several steps, plan it with TaskCreate and keep each task's status current with TaskUpdate.
        - End every turn with the structured final message: spokenSummary is read aloud, so keep it short and plain.
        """

    // The measured lockdown: restricted file tools, named tools only (never `default`,
    // never Bash), in-folder edits allowed, approvals over stdio.
    @Test func lockdownFlagsAreTheMeasuredOnes() {
        let arguments = ClaudeJobLaunchArguments.arguments(for: jobRecord, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: [])
        #expect(Array(arguments.prefix(ClaudeLockdownArguments.arguments.count)) == ClaudeLockdownArguments.arguments)
        #expect(value(of: "--tools", in: arguments) == "Read,Write,Edit,Glob,Grep,WebFetch,WebSearch,TaskCreate,TaskUpdate,TaskList")
        #expect(value(of: "--permission-mode", in: arguments) == "acceptEdits")
        #expect(value(of: "--permission-prompt-tool", in: arguments) == "stdio")
        #expect(value(of: "--append-system-prompt", in: arguments) == expectedBaseInstructions)
        #expect(!arguments.contains("--include-partial-messages"))
        // Nothing is pre-allowed: WebFetch and WebSearch ask every time.
        #expect(!arguments.contains("--allowedTools"))
    }

    // A job with skills is told where each copy is, on every turn and in the same words,
    // from its record; one without gets the base instructions alone.
    @Test func attachedSkillsAreListedAfterTheBaseInstructions() {
        let jobRecordWithSkills = JobRecord(
            id: jobRecord.id, title: jobRecord.title, brief: jobRecord.brief, agentKind: .claudeCode, modelIdentifier: "haiku",
            autonomyLevel: .askEachTime, createdAt: jobRecord.createdAt,
            attachedSkills: [
                JobAttachedSkill(name: "humanizer", description: "Humanize text: strip AI-isms and add real voice."),
                JobAttachedSkill(name: "meeting-action-items", description: "Turn meeting notes into cited decisions, owners, tickets."),
            ]
        )
        let newSessionInstructions = value(of: "--append-system-prompt", in: ClaudeJobLaunchArguments.arguments(for: jobRecordWithSkills, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: []))
        let resumedInstructions = value(of: "--append-system-prompt", in: ClaudeJobLaunchArguments.arguments(for: jobRecordWithSkills, sessionChoice: .resumeEstablishedSession(sessionID: "s"), turnConnectors: []))
        #expect(newSessionInstructions == resumedInstructions)
        #expect(newSessionInstructions == [
            expectedBaseInstructions,
            JobInstructions.skillsInstructions,
            "- humanizer (skills/humanizer/SKILL.md): Humanize text: strip AI-isms and add real voice.",
            "- meeting-action-items (skills/meeting-action-items/SKILL.md): Turn meeting notes into cited decisions, owners, tickets.",
        ].joined(separator: "\n"))
    }

    @Test func sharedLockdownFlagsKeepTheUsersSetupOut() {
        #expect(ClaudeLockdownArguments.arguments == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--safe-mode", "--restricted", "--strict-mcp-config", "--disable-slash-commands",
        ])
    }

    @Test func emptyModelLeavesTheChoiceToTheCLI() {
        let defaultModelRecord = JobRecord(id: jobRecord.id, title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "", autonomyLevel: .askEachTime, createdAt: .now)
        #expect(!ClaudeJobLaunchArguments.arguments(for: defaultModelRecord, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: []).contains("--model"))
    }

    // A follow-up in a new session carries the brief, since that conversation never saw it.
    @Test func turnTextIsTheBriefFirstAndTheMessageAfter() {
        let newSession = ClaudeJobSessionChoice.startNewSession(sessionID: "new")
        let establishedSession = ClaudeJobSessionChoice.resumeEstablishedSession(sessionID: establishedClaudeSessionID)
        #expect(ClaudeJobLaunchArguments.turnText(for: .initialBrief, of: jobRecord, sessionChoice: newSession) == jobRecord.brief)
        #expect(ClaudeJobLaunchArguments.turnText(for: .followUp(message: "More."), of: establishedJobRecord, sessionChoice: establishedSession) == "More.")
        #expect(ClaudeJobLaunchArguments.turnText(for: .followUp(message: "More."), of: jobRecord, sessionChoice: newSession) == jobRecord.brief + "\n\nMore.")
        let carryOnTurnText = JobTurn.continueWhereItStoppedText
        #expect(ClaudeJobLaunchArguments.turnText(for: .continueWhereItStopped, of: establishedJobRecord, sessionChoice: establishedSession) == carryOnTurnText)
        #expect(ClaudeJobLaunchArguments.turnText(for: .continueWhereItStopped, of: jobRecord, sessionChoice: newSession) == jobRecord.brief + "\n\n" + carryOnTurnText)
    }

    // Nothing from the user's shell beyond the allowlist reaches a job; its TMPDIR is the
    // job's own tmp/.
    @Test func environmentIsMinimal() throws {
        let workspace = JobWorkspace(folderURL: URL(fileURLWithPath: "/tmp/agent/trip-abcdefgh", isDirectory: true))
        let jobEnvironment = try ClaudeJobLaunchArguments.environment(
            inheritingFrom: ["PATH": "/usr/bin", "HOME": "/Users/someone", "USER": "someone", "LANG": "en_AU.UTF-8", "GITHUB_TOKEN": "secret", "TMPDIR": "/var/folders/x"],
            workspace: workspace,
            hasConnectors: false
        )
        #expect(jobEnvironment == ["PATH": "/usr/bin", "HOME": "/Users/someone", "USER": "someone", "LANG": "en_AU.UTF-8", "TMPDIR": workspace.temporaryFolderURL.path])
    }

    // Measured: without USER the CLI reports "Not logged in".
    @Test func missingUserFailsBeforeSpawning() {
        #expect(throws: JobProcessEnvironmentError.missingEnvironmentVariable(name: "USER", agentKind: .claudeCode)) {
            try ClaudeJobLaunchArguments.environment(inheritingFrom: ["PATH": "/usr/bin", "HOME": "/Users/someone"], workspace: JobWorkspace(folderURL: URL(fileURLWithPath: "/tmp/job")), hasConnectors: false)
        }
    }

    // The schema names exactly `JobFinalMessage`'s fields, all required, so whatever the
    // CLI returns decodes as the final message.
    @Test func schemaMatchesTheFinalMessageType() throws {
        let schema = try JSONDecoder().decode(JobJSONValue.self, from: Data(JobFinalMessageSchema.json.utf8))
        let encodedFinalMessage = try JSONDecoder().decode(
            JobJSONValue.self,
            from: JSONEncoder().encode(JobFinalMessage(spokenSummary: "s", details: "d", outputFiles: []))
        )
        guard case .object(let finalMessageFields) = encodedFinalMessage,
              case .object(let schemaProperties)? = schema["properties"],
              case .array(let requiredFieldNames)? = schema["required"] else {
            Issue.record("The schema or the encoded message isn't an object")
            return
        }
        #expect(Set(schemaProperties.keys) == Set(finalMessageFields.keys))
        #expect(Set(requiredFieldNames.compactMap(\.stringValue)) == Set(finalMessageFields.keys))
        #expect(schema["additionalProperties"] == .bool(false))
    }

    // The two autonomy levels differ only in how requests are answered and in the web
    // tools, which deny and carry on leaves out: the same mode, lockdown and prompt
    // otherwise, so neither starts with more allowed than the other, and neither ever
    // bypasses permissions.
    @Test func autonomyLevelsDifferOnlyInWhoAnswersRequestsAndTheWebTools() {
        let denyingJobRecord = JobRecord(id: jobRecord.id, title: jobRecord.title, brief: jobRecord.brief, agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: .denyAndCarryOn, createdAt: jobRecord.createdAt)
        let askingArguments = ClaudeJobLaunchArguments.arguments(for: jobRecord, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: [])
        let denyingArguments = ClaudeJobLaunchArguments.arguments(for: denyingJobRecord, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: [])

        #expect(value(of: "--permission-prompt-tool", in: askingArguments) == "stdio")
        #expect(!askingArguments.contains("--permission-prompts"))
        #expect(value(of: "--permission-prompts", in: denyingArguments) == "none")
        #expect(!denyingArguments.contains("--permission-prompt-tool"))

        #expect(value(of: "--tools", in: denyingArguments) == "Read,Write,Edit,Glob,Grep,TaskCreate,TaskUpdate,TaskList")

        let askingToolList = value(of: "--tools", in: askingArguments)
        let askingArgumentsWithoutPromptFlags = askingArguments.filter { !["--permission-prompt-tool", "stdio", askingToolList].contains($0) }
        let denyingToolList = value(of: "--tools", in: denyingArguments)
        let denyingArgumentsWithoutPromptFlags = denyingArguments.filter { !["--permission-prompts", "none", denyingToolList].contains($0) }
        #expect(askingArgumentsWithoutPromptFlags == denyingArgumentsWithoutPromptFlags)
        for arguments in [askingArguments, denyingArguments] {
            #expect(value(of: "--permission-mode", in: arguments) == "acceptEdits")
            #expect(!arguments.contains { $0.localizedCaseInsensitiveContains("bypass") || $0.localizedCaseInsensitiveContains("dangerously") })
        }
    }

    // The deny-and-carry-on fixture (FINDINGS §13) was recorded with the web tools still
    // named, to measure what `--permission-prompts none` does with them. Today's command
    // line is that one, apart from the executable's path and the web tools left out of
    // `--tools`.
    @Test func denyAndCarryOnArgumentsAreTheRecordedOnesWithoutTheWebTools() throws {
        let recordedArgumentsData = try Data(contentsOf: FixtureTranscript.fixtureURL("Jobs/claude-job-deny-and-carry-on.argv.json"))
        let recordedArguments = try JSONDecoder().decode([String].self, from: recordedArgumentsData)
        let recordedSessionID = try #require(value(of: "--session-id", in: recordedArguments))
        let recordedToolList = try #require(value(of: "--tools", in: recordedArguments))
        let recordedToolListWithoutWebTools = recordedToolList.split(separator: ",")
            .filter { !["WebFetch", "WebSearch"].contains($0) }
            .joined(separator: ",")
        let expectedArguments = recordedArguments.dropFirst().map { $0 == recordedToolList ? recordedToolListWithoutWebTools : $0 }
        let denyingJobRecord = JobRecord(id: jobRecord.id, title: jobRecord.title, brief: jobRecord.brief, agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: .denyAndCarryOn, createdAt: jobRecord.createdAt)
        let arguments = ClaudeJobLaunchArguments.arguments(for: denyingJobRecord, sessionChoice: .startNewSession(sessionID: recordedSessionID), turnConnectors: [])
        #expect(arguments == expectedArguments)
    }

    // MARK: Search without asking

    private func record(at autonomyLevel: JobAutonomyLevel, routineRun: JobRoutineRun? = nil) -> JobRecord {
        JobRecord(id: jobRecord.id, title: jobRecord.title, brief: jobRecord.brief, agentKind: .claudeCode, modelIdentifier: "haiku", autonomyLevel: autonomyLevel, createdAt: jobRecord.createdAt, routineRun: routineRun)
    }

    // Each level's tools and approval flags. Search without asking adds only WebSearch to
    // deny and carry on's tools, pre-allows only it, and has no approval surface.
    @Test func eachLevelNamesItsToolsAndApprovalFlags() {
        let argumentsByLevel = Dictionary(uniqueKeysWithValues: JobAutonomyLevel.allCases.map { autonomyLevel in
            (autonomyLevel, ClaudeJobLaunchArguments.arguments(for: record(at: autonomyLevel), sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: []))
        })
        let askingArguments = argumentsByLevel[.askEachTime] ?? []
        let denyingArguments = argumentsByLevel[.denyAndCarryOn] ?? []
        let searchingArguments = argumentsByLevel[.searchWithoutAsking] ?? []

        #expect(value(of: "--tools", in: askingArguments) == "Read,Write,Edit,Glob,Grep,WebFetch,WebSearch,TaskCreate,TaskUpdate,TaskList")
        #expect(value(of: "--tools", in: denyingArguments) == "Read,Write,Edit,Glob,Grep,TaskCreate,TaskUpdate,TaskList")
        #expect(value(of: "--tools", in: searchingArguments) == "Read,Write,Edit,Glob,Grep,WebSearch,TaskCreate,TaskUpdate,TaskList")

        #expect(value(of: "--allowedTools", in: searchingArguments) == "WebSearch")
        #expect(value(of: "--permission-prompts", in: searchingArguments) == "none")
        #expect(!searchingArguments.contains("--permission-prompt-tool"))
        #expect(!askingArguments.contains("--allowedTools"))
        #expect(!denyingArguments.contains("--allowedTools"))
        for arguments in argumentsByLevel.values {
            #expect(value(of: "--permission-mode", in: arguments) == "acceptEdits")
            #expect(!arguments.contains { $0.localizedCaseInsensitiveContains("bypass") || $0.localizedCaseInsensitiveContains("dangerously") })
        }
    }

    // The search fixture (FINDINGS §28) was recorded with exactly today's command line for
    // a search-without-asking job, apart from the executable's path.
    @Test func searchWithoutAskingArgumentsAreTheRecordedOnes() throws {
        let recordedArgumentsData = try Data(contentsOf: FixtureTranscript.fixtureURL("Jobs/claude-job-search-without-asking.argv.json"))
        let recordedArguments = try JSONDecoder().decode([String].self, from: recordedArgumentsData)
        let recordedSessionID = try #require(value(of: "--session-id", in: recordedArguments))
        let arguments = ClaudeJobLaunchArguments.arguments(for: record(at: .searchWithoutAsking), sessionChoice: .startNewSession(sessionID: recordedSessionID), turnConnectors: [])
        #expect(arguments == Array(recordedArguments.dropFirst()))
    }

    // Only a routine run with a limit passes `--max-budget-usd`, with "." whatever the
    // locale; the user's own jobs and runs without a limit never do.
    @Test func spendLimitIsPassedOnlyForRoutineRunsThatHaveOne() throws {
        let maximumUSD = try #require(Decimal(string: "0.75", locale: Locale(identifier: "en_US_POSIX")))
        let spendLimit = try #require(JobSpendLimit(maximumUSD: maximumUSD))
        let routineID = RoutineID(uuid: UUID())
        let limitedRunArguments = ClaudeJobLaunchArguments.arguments(
            for: record(at: .searchWithoutAsking, routineRun: JobRoutineRun(routineID: routineID, occurrence: nil, spendLimit: spendLimit)),
            sessionChoice: .resumeEstablishedSession(sessionID: "s"),
            turnConnectors: []
        )
        #expect(value(of: "--max-budget-usd", in: limitedRunArguments) == "0.75")

        let unlimitedRunArguments = ClaudeJobLaunchArguments.arguments(for: record(at: .searchWithoutAsking, routineRun: JobRoutineRun(routineID: routineID, occurrence: nil)), sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: [])
        let ownJobArguments = ClaudeJobLaunchArguments.arguments(for: jobRecord, sessionChoice: .startNewSession(sessionID: "s"), turnConnectors: [])
        #expect(!unlimitedRunArguments.contains("--max-budget-usd"))
        #expect(!ownJobArguments.contains("--max-budget-usd"))
    }

    // A limit of zero or less would stop every run at its first request, so it can't be
    // made, and a routines file or job record holding one doesn't decode.
    @Test func spendLimitMustBeMoreThanZero() {
        #expect(JobSpendLimit(maximumUSD: 0) == nil)
        #expect(JobSpendLimit(maximumUSD: -1) == nil)
        #expect(JobSpendLimit(maximumUSD: .nan) == nil)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(JobSpendLimit.self, from: Data("0".utf8)) }
        let decodedSpendLimit = try? JSONDecoder().decode(JobSpendLimit.self, from: Data("1.5".utf8))
        #expect(decodedSpendLimit?.maximumUSD == Decimal(string: "1.5", locale: Locale(identifier: "en_US_POSIX")))
    }
}
