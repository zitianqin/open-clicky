import Foundation
import Testing
@testable import OpenClickyCore

// The turn context (the "your jobs" block) travels with one turn, between the
// screenshots and the user's words, and never reaches a later session's history.
struct AgentTurnContextTests {
    private let turnInputWithContext = AgentTurnInput(
        userText: "how's the report going?",
        images: [AgentTurnImage(label: "Screen 1:", base64EncodedJPEG: "AAAA")],
        turnContext: "<openclicky_jobs>report: working</openclicky_jobs>"
    )

    // The text of each content block or input item, in order ("<image>" for an image).
    private func blockTexts(_ blocks: [Any]) throws -> [String] {
        try blocks.map { block in
            let blockObject = try #require(block as? [String: Any])
            if blockObject["type"] as? String == "image" {
                return "<image>"
            }
            return try #require(blockObject["text"] as? String)
        }
    }

    private func jsonObject(_ line: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test func claudeSendsTheContextBetweenTheScreenshotsAndTheUsersWords() throws {
        let userMessageLine = try jsonObject(ClaudeStreamInputLine.userMessage(for: turnInputWithContext))
        let message = try #require(userMessageLine["message"] as? [String: Any])
        let contentBlocks = try #require(message["content"] as? [Any])
        #expect(try blockTexts(contentBlocks) == ["Screen 1:", "<image>", "<openclicky_jobs>report: working</openclicky_jobs>", "how's the report going?"])

        let withoutContextLine = try jsonObject(ClaudeStreamInputLine.userMessage(for: AgentTurnInput(userText: "hi", images: [], turnContext: "")))
        let withoutContextMessage = try #require(withoutContextLine["message"] as? [String: Any])
        #expect(try blockTexts(try #require(withoutContextMessage["content"] as? [Any])) == ["hi"])
    }

    @Test func codexSendsTheContextBetweenTheScreenshotsAndTheUsersWords() throws {
        let turnStartLine = try jsonObject(CodexClientLine.turnStartRequest(requestID: .number(3), threadID: "thread-1", turnInput: turnInputWithContext, reasoningEffort: nil))
        let parameters = try #require(turnStartLine["params"] as? [String: Any])
        let inputItems = try #require(parameters["input"] as? [Any])
        #expect(try blockTexts(inputItems) == ["Screen 1:", "<image>", "<openclicky_jobs>report: working</openclicky_jobs>", "how's the report going?"])
    }

    // A replacement session (here after a model change) is told the user's words and
    // the answer, never the turn's context.
    @Test(.timeLimit(.minutes(1)))
    func replacementSessionIsNotToldTheContext() async throws {
        // Answers each process's handshake with its own request id, then one turn.
        let fakeClaude = try FakeAgentExecutable(named: "claude", scriptBody: #"""
            read initialize_request
            request_id=$(printf '%s' "$initialize_request" | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
            echo "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$request_id\"}}"
            read turn_request
            echo '{"type":"result","subtype":"success","is_error":false,"result":"It is half done."}'
            exec cat > /dev/null
            """#)
        defer { fakeClaude.remove() }
        let claudeCodeHarness = ClaudeCodeHarness(configuration: ClaudeCodeHarness.Configuration(
            executableURL: fakeClaude.executableURL,
            environment: fakeClaude.environment,
            workingDirectoryURL: fakeClaude.workingDirectoryURL,
            modelValue: nil,
            baseSystemPrompt: "Answer briefly."
        ))
        let answerText = try await claudeCodeHarness.respond(to: turnInputWithContext, onTextDelta: { _ in })
        #expect(answerText == "It is half done.")

        await claudeCodeHarness.changeModel(to: "another-model")
        for await status in claudeCodeHarness.statusUpdates where status.state == .ready {
            if try fakeClaude.invocations(startingWith: "-p").count == 2 {
                break
            }
        }

        let invocationLog = try String(contentsOf: fakeClaude.invocationLogURL, encoding: .utf8)
        #expect(invocationLog.contains("how's the report going?"))
        #expect(invocationLog.contains("It is half done."))
        #expect(!invocationLog.contains("openclicky_jobs"))
        await claudeCodeHarness.shutDown()
    }
}
