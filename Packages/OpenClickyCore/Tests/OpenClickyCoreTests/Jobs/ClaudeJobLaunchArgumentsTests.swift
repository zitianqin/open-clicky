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
        createdAt: Date(timeIntervalSince1970: 1_800_000_000)
    )

    // The value that follows `flag`, or nil if the flag is absent.
    private func value(of flag: String, in arguments: [String]) -> String? {
        guard let flagIndex = arguments.firstIndex(of: flag), arguments.indices.contains(flagIndex + 1) else { return nil }
        return arguments[flagIndex + 1]
    }

    private var establishedJobRecord: JobRecord {
        var establishedJobRecord = jobRecord
        establishedJobRecord.claudeSessionEstablished = true
        return establishedJobRecord
    }

    @Test func firstTurnCreatesTheSessionUnderTheJobsOwnID() {
        let arguments = ClaudeJobLaunchArguments.arguments(for: jobRecord)
        #expect(value(of: "--session-id", in: arguments) == "6f9619ff-8b86-d011-b42d-00c04fc964ff")
        #expect(!arguments.contains("--resume"))
        #expect(value(of: "--model", in: arguments) == "haiku")
    }

    @Test func establishedSessionIsResumedWithTheSchemaAgain() {
        let arguments = ClaudeJobLaunchArguments.arguments(for: establishedJobRecord)
        #expect(value(of: "--resume", in: arguments) == jobRecord.claudeSessionID)
        #expect(!arguments.contains("--session-id"))
        #expect(value(of: "--json-schema", in: arguments) == ClaudeJobLaunchArguments.finalMessageSchemaJSON)
    }

    // The measured lockdown: restricted file tools, named tools only (never `default`,
    // never Bash), in-folder edits allowed, approvals over stdio.
    @Test func lockdownFlagsAreTheMeasuredOnes() {
        let arguments = ClaudeJobLaunchArguments.arguments(for: jobRecord)
        #expect(Array(arguments.prefix(ClaudeLockdownArguments.arguments.count)) == ClaudeLockdownArguments.arguments)
        #expect(value(of: "--tools", in: arguments) == "Read,Write,Edit,Glob,Grep,WebFetch,WebSearch,TaskCreate,TaskUpdate,TaskList")
        #expect(value(of: "--permission-mode", in: arguments) == "acceptEdits")
        #expect(value(of: "--permission-prompt-tool", in: arguments) == "stdio")
        #expect(value(of: "--append-system-prompt", in: arguments) == ClaudeJobLaunchArguments.jobInstructions)
        #expect(!arguments.contains("--include-partial-messages"))
        // Nothing is pre-allowed: WebFetch and WebSearch ask every time.
        #expect(!arguments.contains("--allowedTools"))
    }

    @Test func sharedLockdownFlagsKeepTheUsersSetupOut() {
        #expect(ClaudeLockdownArguments.arguments == [
            "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--safe-mode", "--restricted", "--strict-mcp-config", "--disable-slash-commands",
        ])
    }

    @Test func emptyModelLeavesTheChoiceToTheCLI() {
        let defaultModelRecord = JobRecord(id: jobRecord.id, title: "t", brief: "b", agentKind: .claudeCode, modelIdentifier: "", createdAt: .now)
        #expect(!ClaudeJobLaunchArguments.arguments(for: defaultModelRecord).contains("--model"))
    }

    // A follow-up to a conversation the CLI never saved carries the brief, since the
    // model never saw it.
    @Test func turnTextIsTheBriefFirstAndTheMessageAfter() {
        #expect(ClaudeJobLaunchArguments.turnText(for: .initialBrief, of: jobRecord) == jobRecord.brief)
        #expect(ClaudeJobLaunchArguments.turnText(for: .followUp(message: "More."), of: establishedJobRecord) == "More.")
        #expect(ClaudeJobLaunchArguments.turnText(for: .followUp(message: "More."), of: jobRecord) == jobRecord.brief + "\n\nMore.")
    }

    // Nothing from the user's shell beyond the allowlist reaches a job; its TMPDIR is the
    // job's own tmp/.
    @Test func environmentIsMinimal() throws {
        let workspace = JobWorkspace(folderURL: URL(fileURLWithPath: "/tmp/agent/trip-abcdefgh", isDirectory: true))
        let jobEnvironment = try ClaudeJobLaunchArguments.environment(
            inheritingFrom: ["PATH": "/usr/bin", "HOME": "/Users/someone", "USER": "someone", "LANG": "en_AU.UTF-8", "GITHUB_TOKEN": "secret", "TMPDIR": "/var/folders/x"],
            workspace: workspace
        )
        #expect(jobEnvironment == ["PATH": "/usr/bin", "HOME": "/Users/someone", "USER": "someone", "LANG": "en_AU.UTF-8", "TMPDIR": workspace.temporaryFolderURL.path])
    }

    // Measured: without USER the CLI reports "Not logged in".
    @Test func missingUserFailsBeforeSpawning() {
        #expect(throws: ClaudeJobLaunchError.missingEnvironmentVariable(name: "USER")) {
            try ClaudeJobLaunchArguments.environment(inheritingFrom: ["PATH": "/usr/bin", "HOME": "/Users/someone"], workspace: JobWorkspace(folderURL: URL(fileURLWithPath: "/tmp/job")))
        }
    }

    // The schema names exactly `JobFinalMessage`'s fields, all required, so whatever the
    // CLI returns decodes as the final message.
    @Test func schemaMatchesTheFinalMessageType() throws {
        let schema = try JSONDecoder().decode(JobJSONValue.self, from: Data(ClaudeJobLaunchArguments.finalMessageSchemaJSON.utf8))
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
}
