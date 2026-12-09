import Foundation

// A recorded conversation with the real CLI. The fixtures were captured from Claude
// Code 2.1.340 with `--model haiku`, then scrubbed of session ids, message ids, account
// details and local paths. Each line is one of:
//   sent <json>       a line we wrote to the CLI's stdin
//   received <json>   a line the CLI printed on stdout
//   signal SIGINT     we sent SIGINT to the CLI
//   end-of-output     the CLI closed stdout (it exited)
enum FixtureTranscriptEntry: Equatable {
    case sent(String)
    case received(String)
    case signal(String)
    case endOfOutput
}

enum FixtureTranscript {
    static func load(_ fixtureFileName: String) throws -> [FixtureTranscriptEntry] {
        let transcriptText = try String(contentsOf: fixtureURL(fixtureFileName), encoding: .utf8)
        return transcriptText.split(separator: "\n").map { transcriptLine in
            let parts = transcriptLine.split(separator: " ", maxSplits: 1).map(String.init)
            switch parts[0] {
            case "sent":
                return .sent(parts[1])
            case "received":
                return .received(parts[1])
            case "signal":
                return .signal(parts[1])
            case "end-of-output":
                return .endOfOutput
            default:
                preconditionFailure("Unknown transcript entry kind \(parts[0]) in \(fixtureFileName)")
            }
        }
    }

    static func fixtureURL(_ fixtureFileName: String) -> URL {
        Bundle.module.url(forResource: "Fixtures/\(fixtureFileName)", withExtension: nil)!
    }

    static let allClaudeTranscriptFileNames = [
        "claude-initialize-then-image-turn.transcript",
        "claude-interrupt-mid-stream.transcript",
        "claude-interrupt-after-result.transcript",
        "claude-interrupt-before-first-output.transcript",
        "claude-sigint-mid-stream.transcript",
        "claude-unknown-model-turn.transcript",
        "claude-unsupported-control-request.transcript",
    ]
}
