import Foundation
import Testing
@testable import OpenClickyCore

// New chat: `startNewConversation()` forgets the conversation, so the next session is
// told no earlier exchanges. Each fake CLI answers turns by replaying a recorded fixture
// turn (Claude Code: `claude-initialize-then-image-turn`, Codex: `codex-image-turn`),
// and logs what each new session was told.
struct StartNewConversationTests {
    private let firstUserText = "first question about the screen"
    private let secondUserText = "second question about the screen"

    // A fake CLI, the fixture reply it replays, and a named pipe that holds back the
    // first turn's reply until the test writes to it (only when `holdsBackFirstTurn`).
    private struct ReplayingFakeCLI {
        let fakeExecutable: FakeAgentExecutable
        let turnReleasePipeURL: URL

        var environment: [String: String] {
            fakeExecutable.environment.merging([
                "TURN_REPLY_PATH": fakeExecutable.scratchDirectoryURL.appendingPathComponent("turn-reply.jsonl").path,
                "TURN_RELEASE_PIPE_PATH": turnReleasePipeURL.path,
            ]) { _, replayValue in replayValue }
        }

        init(named executableName: String, scriptBody: String, turnReplyLines: [String], holdsBackFirstTurn: Bool) throws {
            fakeExecutable = try FakeAgentExecutable(named: executableName, scriptBody: scriptBody)
            turnReleasePipeURL = fakeExecutable.scratchDirectoryURL.appendingPathComponent("turn-release")
            try (turnReplyLines.joined(separator: "\n") + "\n").write(
                to: fakeExecutable.scratchDirectoryURL.appendingPathComponent("turn-reply.jsonl"),
                atomically: true,
                encoding: .utf8
            )
            if holdsBackFirstTurn {
                #expect(mkfifo(turnReleasePipeURL.path, 0o600) == 0)
            }
        }

        // Opening a named pipe for writing waits for its reader, so it runs off the
        // test's task.
        func releaseFirstTurn() {
            let turnReleasePipePath = turnReleasePipeURL.path
            DispatchQueue.global().async {
                guard let turnReleasePipe = FileHandle(forWritingAtPath: turnReleasePipePath) else { return }
                turnReleasePipe.write(Data("release\n".utf8))
                try? turnReleasePipe.close()
            }
        }
    }

    // Shell lines that wait on the release pipe once, if the test made one.
    private static let waitForFirstTurnReleaseScript = #"""
        if [ -p "$TURN_RELEASE_PIPE_PATH" ]; then
            read release_line < "$TURN_RELEASE_PIPE_PATH"
            rm -f "$TURN_RELEASE_PIPE_PATH"
        fi
        """#

    // The received lines that follow the first sent line containing `sentLineMarker`.
    private static func receivedLines(afterSentLineContaining sentLineMarker: String, in fixtureFileName: String) throws -> [String] {
        let fixtureEntries = try FixtureTranscript.load(fixtureFileName)
        let sentLineIndex = try #require(fixtureEntries.firstIndex { entry in
            if case .sent(let line) = entry { return line.contains(sentLineMarker) }
            return false
        })
        return fixtureEntries[(sentLineIndex + 1)...].compactMap { entry in
            guard case .received(let line) = entry else { return nil }
            return line
        }
    }

    private static func receivedLine(withID responseID: Int, in fixtureFileName: String) throws -> String {
        try #require(try FixtureTranscript.load(fixtureFileName).lazy.compactMap { entry -> String? in
            guard case .received(let line) = entry, line.hasPrefix("{\"id\":\(responseID),") else { return nil }
            return line
        }.first)
    }

    // Waits for the harness to be ready with `launchCount` sessions started, as counted
    // by `countLaunches`. Each status change re-checks; nothing is polled.
    private func waitUntilReady(_ harness: some AgentHarness, launchCount: Int, countLaunches: () throws -> Int) async throws {
        for await status in harness.statusUpdates where status.state == .ready {
            if try countLaunches() == launchCount {
                return
            }
        }
    }

    // MARK: - Claude Code

    private func makeReplayingFakeClaude(holdsBackFirstTurn: Bool) throws -> ReplayingFakeCLI {
        try ReplayingFakeCLI(
            named: "claude",
            scriptBody: #"""
                read initialize_request
                request_id=$(printf '%s' "$initialize_request" | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
                echo "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$request_id\"}}"
                while IFS= read -r turn_request; do
                """# + "\n" + Self.waitForFirstTurnReleaseScript + "\n" + #"""
                    cat "$TURN_REPLY_PATH"
                done
                """#,
            turnReplyLines: try Self.receivedLines(afterSentLineContaining: #""type":"user""#, in: "claude-initialize-then-image-turn.transcript"),
            holdsBackFirstTurn: holdsBackFirstTurn
        )
    }

    private func makeClaudeCodeHarness(for replayingFakeClaude: ReplayingFakeCLI) -> ClaudeCodeHarness {
        ClaudeCodeHarness(configuration: ClaudeCodeHarness.Configuration(
            executableURL: replayingFakeClaude.fakeExecutable.executableURL,
            environment: replayingFakeClaude.environment,
            workingDirectoryURL: replayingFakeClaude.fakeExecutable.workingDirectoryURL,
            modelValue: nil,
            baseSystemPrompt: "Answer briefly."
        ))
    }

    private func claudeLaunchCount(_ replayingFakeClaude: ReplayingFakeCLI) throws -> Int {
        try replayingFakeClaude.fakeExecutable.invocations(startingWith: "-p").count
    }

    @Test(.timeLimit(.minutes(1)))
    func claudeNewChatWhenIdleStartsASessionThatRemembersNothing() async throws {
        let replayingFakeClaude = try makeReplayingFakeClaude(holdsBackFirstTurn: false)
        defer { replayingFakeClaude.fakeExecutable.remove() }
        let claudeCodeHarness = makeClaudeCodeHarness(for: replayingFakeClaude)

        #expect(try await claudeCodeHarness.respond(to: AgentTurnInput(userText: firstUserText, images: []), onTextDelta: { _ in }) == "Red and blue.")
        await claudeCodeHarness.startNewConversation()
        try await waitUntilReady(claudeCodeHarness, launchCount: 2) { try claudeLaunchCount(replayingFakeClaude) }

        // The new conversation is remembered as usual; a model change shows what the
        // next session is told.
        #expect(try await claudeCodeHarness.respond(to: AgentTurnInput(userText: secondUserText, images: []), onTextDelta: { _ in }) == "Red and blue.")
        await claudeCodeHarness.changeModel(to: "another-model")
        try await waitUntilReady(claudeCodeHarness, launchCount: 3) { try claudeLaunchCount(replayingFakeClaude) }
        await claudeCodeHarness.shutDown()

        let invocationLog = try String(contentsOf: replayingFakeClaude.fakeExecutable.invocationLogURL, encoding: .utf8)
        #expect(invocationLog.contains(secondUserText))
        #expect(!invocationLog.contains(firstUserText))
    }

    // A turn running when the user starts a new chat finishes in the old session, the
    // session is replaced only after it, and its exchange isn't remembered.
    @Test(.timeLimit(.minutes(1)))
    func claudeNewChatDuringATurnWaitsForItAndForgetsIt() async throws {
        let replayingFakeClaude = try makeReplayingFakeClaude(holdsBackFirstTurn: true)
        defer { replayingFakeClaude.fakeExecutable.remove() }
        let claudeCodeHarness = makeClaudeCodeHarness(for: replayingFakeClaude)
        await claudeCodeHarness.start()
        try await waitUntilReady(claudeCodeHarness, launchCount: 1) { try claudeLaunchCount(replayingFakeClaude) }

        let firstTurn = Task {
            try await claudeCodeHarness.respond(to: AgentTurnInput(userText: firstUserText, images: []), onTextDelta: { _ in })
        }
        for await status in claudeCodeHarness.statusUpdates where status.state == .busy {
            break
        }
        let processIdentifierDuringTurn = await claudeCodeHarness.currentProcessIdentifier
        await claudeCodeHarness.startNewConversation()
        #expect(await claudeCodeHarness.currentProcessIdentifier == processIdentifierDuringTurn)

        replayingFakeClaude.releaseFirstTurn()
        #expect(try await firstTurn.value == "Red and blue.")
        try await waitUntilReady(claudeCodeHarness, launchCount: 2) { try claudeLaunchCount(replayingFakeClaude) }

        #expect(try await claudeCodeHarness.respond(to: AgentTurnInput(userText: secondUserText, images: []), onTextDelta: { _ in }) == "Red and blue.")
        await claudeCodeHarness.changeModel(to: "another-model")
        try await waitUntilReady(claudeCodeHarness, launchCount: 3) { try claudeLaunchCount(replayingFakeClaude) }
        await claudeCodeHarness.shutDown()

        let invocationLog = try String(contentsOf: replayingFakeClaude.fakeExecutable.invocationLogURL, encoding: .utf8)
        #expect(invocationLog.contains(secondUserText))
        #expect(!invocationLog.contains(firstUserText))
    }

    // MARK: - Codex

    // Answers each request with the fixture's answer under the request's own id, logs
    // every `thread/start` (its base instructions are what the thread is told), and
    // answers `turn/start` with the fixture's turn.
    private func makeReplayingFakeCodex(holdsBackFirstTurn: Bool) throws -> ReplayingFakeCLI {
        let fixtureFileName = "codex-image-turn.transcript"
        let replayingFakeCodex = try ReplayingFakeCLI(
            named: "codex",
            scriptBody: #"""
                if [ "$1" = "app-server" ]; then
                    while IFS= read -r request; do
                        request_id=$(printf '%s' "$request" | grep -o '"id":[0-9]*' | head -n 1 | cut -d: -f2)
                        case "$request" in
                            *'"method":"initialize"'*)
                                sed "s/^{\"id\":[0-9]*,/{\"id\":$request_id,/" "$INITIALIZE_RESULT_PATH" ;;
                            *'"method":"thread/start"'*)
                                printf '%s\n' "$request" >> "$INVOCATION_LOG_PATH"
                                sed "s/^{\"id\":[0-9]*,/{\"id\":$request_id,/" "$THREAD_START_RESULT_PATH" ;;
                            *'"method":"model/list"'*)
                                echo "{\"id\":$request_id,\"result\":{\"data\":[],\"nextCursor\":null}}" ;;
                            *'"method":"turn/start"'*)
                """# + "\n" + Self.waitForFirstTurnReleaseScript + "\n" + #"""
                                sed "s/^{\"id\":[0-9]*,/{\"id\":$request_id,/" "$TURN_REPLY_PATH" ;;
                        esac
                    done
                    exit 0
                fi
                echo '[]'
                """#,
            turnReplyLines: try Self.receivedLines(afterSentLineContaining: #""method":"turn/start""#, in: fixtureFileName),
            holdsBackFirstTurn: holdsBackFirstTurn
        )
        try (Self.receivedLine(withID: 1, in: fixtureFileName) + "\n").write(
            to: replayingFakeCodex.fakeExecutable.scratchDirectoryURL.appendingPathComponent("initialize-result.json"),
            atomically: true,
            encoding: .utf8
        )
        try (Self.receivedLine(withID: 2, in: fixtureFileName) + "\n").write(
            to: replayingFakeCodex.fakeExecutable.scratchDirectoryURL.appendingPathComponent("thread-start-result.json"),
            atomically: true,
            encoding: .utf8
        )
        return replayingFakeCodex
    }

    private func makeCodexHarness(for replayingFakeCodex: ReplayingFakeCLI) -> CodexHarness {
        let scratchDirectoryURL = replayingFakeCodex.fakeExecutable.scratchDirectoryURL
        return CodexHarness(configuration: CodexHarness.Configuration(
            executableURL: replayingFakeCodex.fakeExecutable.executableURL,
            environment: replayingFakeCodex.environment.merging([
                "INITIALIZE_RESULT_PATH": scratchDirectoryURL.appendingPathComponent("initialize-result.json").path,
                "THREAD_START_RESULT_PATH": scratchDirectoryURL.appendingPathComponent("thread-start-result.json").path,
            ]) { _, fixtureValue in fixtureValue },
            workingDirectoryURL: replayingFakeCodex.fakeExecutable.workingDirectoryURL,
            model: nil,
            baseSystemPrompt: "Answer briefly.",
            clientVersion: "0.0.0-test"
        ))
    }

    // The logged `thread/start` requests: one per thread started.
    private func codexThreadStartRequests(_ replayingFakeCodex: ReplayingFakeCLI) throws -> [String] {
        try replayingFakeCodex.fakeExecutable.invocations(startingWith: "{").filter { $0.contains(#""method":"thread/start""#) }
    }

    @Test(.timeLimit(.minutes(1)))
    func codexNewChatWhenIdleStartsAThreadThatRemembersNothing() async throws {
        let replayingFakeCodex = try makeReplayingFakeCodex(holdsBackFirstTurn: false)
        defer { replayingFakeCodex.fakeExecutable.remove() }
        let codexHarness = makeCodexHarness(for: replayingFakeCodex)
        let fixtureAnswer = "The image contains red and blue."

        #expect(try await codexHarness.respond(to: AgentTurnInput(userText: firstUserText, images: []), onTextDelta: { _ in }) == fixtureAnswer)
        await codexHarness.startNewConversation()
        try await waitUntilReady(codexHarness, launchCount: 2) { try codexThreadStartRequests(replayingFakeCodex).count }

        #expect(try await codexHarness.respond(to: AgentTurnInput(userText: secondUserText, images: []), onTextDelta: { _ in }) == fixtureAnswer)
        await codexHarness.changeModel(to: "another-model")
        try await waitUntilReady(codexHarness, launchCount: 3) { try codexThreadStartRequests(replayingFakeCodex).count }
        await codexHarness.shutDown()

        let threadStartRequests = try codexThreadStartRequests(replayingFakeCodex)
        #expect(!threadStartRequests[1].contains(AgentSessionSystemPrompt.earlierConversationOpeningFence))
        #expect(threadStartRequests[2].contains(secondUserText))
        #expect(threadStartRequests.allSatisfy { !$0.contains(firstUserText) })
    }

    @Test(.timeLimit(.minutes(1)))
    func codexNewChatDuringATurnWaitsForItAndForgetsIt() async throws {
        let replayingFakeCodex = try makeReplayingFakeCodex(holdsBackFirstTurn: true)
        defer { replayingFakeCodex.fakeExecutable.remove() }
        let codexHarness = makeCodexHarness(for: replayingFakeCodex)
        let fixtureAnswer = "The image contains red and blue."
        await codexHarness.start()
        try await waitUntilReady(codexHarness, launchCount: 1) { try codexThreadStartRequests(replayingFakeCodex).count }

        let firstTurn = Task {
            try await codexHarness.respond(to: AgentTurnInput(userText: firstUserText, images: []), onTextDelta: { _ in })
        }
        for await status in codexHarness.statusUpdates where status.state == .busy {
            break
        }
        let processIdentifierDuringTurn = await codexHarness.currentProcessIdentifier
        await codexHarness.startNewConversation()
        #expect(await codexHarness.currentProcessIdentifier == processIdentifierDuringTurn)

        replayingFakeCodex.releaseFirstTurn()
        #expect(try await firstTurn.value == fixtureAnswer)
        try await waitUntilReady(codexHarness, launchCount: 2) { try codexThreadStartRequests(replayingFakeCodex).count }

        #expect(try await codexHarness.respond(to: AgentTurnInput(userText: secondUserText, images: []), onTextDelta: { _ in }) == fixtureAnswer)
        await codexHarness.changeModel(to: "another-model")
        try await waitUntilReady(codexHarness, launchCount: 3) { try codexThreadStartRequests(replayingFakeCodex).count }
        await codexHarness.shutDown()

        let threadStartRequests = try codexThreadStartRequests(replayingFakeCodex)
        #expect(threadStartRequests[2].contains(secondUserText))
        #expect(threadStartRequests.allSatisfy { !$0.contains(firstUserText) })
    }
}
