import Foundation
import Testing
@testable import OpenClickyCore

struct AgentProcessTests {
    // Regression: stdout read through `FileHandle.bytes` only arrived once the child's
    // stdin closed, so a streamed turn produced nothing until it timed out. A line the
    // child echoes must arrive while its stdin is still open.
    @Test(.timeLimit(.minutes(1)))
    func linesArriveWhileTheChildIsStillRunning() async throws {
        let echoProcess = try AgentProcess.launch(
            executableURL: URL(fileURLWithPath: "/bin/cat"),
            arguments: [],
            environment: [:],
            workingDirectoryURL: FileManager.default.temporaryDirectory,
            generation: 7
        )
        echoProcess.enqueueLineWrite("{\"text\":\"line\u{2028}separator stays inside the line\"}") { writeError in
            Issue.record("Writing to cat failed: \(writeError)")
        }

        var eventIterator = echoProcess.events.makeAsyncIterator()
        #expect(await eventIterator.next() == .standardOutputLine("{\"text\":\"line\u{2028}separator stays inside the line\"}"))

        // Closing stdin is how agent CLIs are told to exit.
        echoProcess.closeStandardInput()
        #expect(await eventIterator.next() == .exited(AgentProcessExitReport(generation: 7, exitStatus: .exited(exitCode: 0), recentStandardError: "")))
        #expect(await eventIterator.next() == nil)
    }
}
