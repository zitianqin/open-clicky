import Foundation
@testable import OpenClickyCore

// A shell script standing in for an agent CLI, in a scratch directory of its own.
// Each invocation's arguments are appended to `invocationLogURL` (the script sees it
// as $INVOCATION_LOG_PATH), so a test can count launches and check their flags.
struct FakeAgentExecutable {
    // How long a test watches a failed harness for a relaunch. A relaunch would follow
    // the failure within milliseconds (one actor hop); checking that nothing happens
    // can only be done over a window.
    static let relaunchObservationWindow: Duration = .seconds(2)

    let scratchDirectoryURL: URL
    let executableURL: URL
    let invocationLogURL: URL

    // `scriptBody` runs after the invocation has been logged.
    init(named executableName: String, scriptBody: String) throws {
        scratchDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeAgentExecutable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratchDirectoryURL, withIntermediateDirectories: true)
        executableURL = scratchDirectoryURL.appendingPathComponent(executableName)
        invocationLogURL = scratchDirectoryURL.appendingPathComponent("invocations.log")
        let script = """
            #!/bin/sh
            echo "$*" >> "$INVOCATION_LOG_PATH"
            \(scriptBody)
            """
        try script.write(to: executableURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    var environment: [String: String] {
        ["INVOCATION_LOG_PATH": invocationLogURL.path]
    }

    var workingDirectoryURL: URL {
        scratchDirectoryURL.appendingPathComponent("workspace", isDirectory: true)
    }

    // The logged invocations whose arguments start with `firstArgument`.
    func invocations(startingWith firstArgument: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: invocationLogURL.path) else { return [] }
        return try String(contentsOf: invocationLogURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix(firstArgument) }
    }

    func remove() {
        try? FileManager.default.removeItem(at: scratchDirectoryURL)
    }
}

extension AgentHarness {
    // The first failure the harness reports, or nil if its status stream ends first.
    // Reads `statusUpdates`, which has a single consumer.
    nonisolated func firstReportedFailure() async -> AgentHarnessFailure? {
        for await status in statusUpdates {
            if case .failed(let failure) = status.state {
                return failure
            }
        }
        return nil
    }
}
