import Darwin
import Foundation

// The captured result of a command that ran to completion.
struct OneShotCommandOutput: Sendable {
    let exitStatus: ChildProcessExitStatus
    let standardOutput: Data
    let standardError: Data

    var standardErrorText: String {
        String(decoding: standardError, as: UTF8.self)
    }
}

enum OneShotCommandError: Error, Sendable, Equatable, CustomStringConvertible {
    case timedOut(executablePath: String, timeout: Duration)

    var description: String {
        switch self {
        case .timedOut(let executablePath, let timeout):
            return "\(executablePath) didn't finish within \(timeout) and was stopped"
        }
    }
}

// Runs a short-lived command (a login shell, `claude auth status`) with stdin on
// `/dev/null`, collects its output, and enforces a deadline. `workingDirectoryURL`
// matters only to commands that read project config from it; nil keeps the app's.
//
// When the deadline passes, the command's whole process group is killed. That also
// takes down anything the command started in the background (a login shell's rc files
// may start helpers that inherit its stdout), which would otherwise keep the output
// pipe open and stop us from ever seeing end-of-file.
enum OneShotCommandRunner {
    static func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        workingDirectoryURL: URL? = nil,
        timeout: Duration
    ) async throws -> OneShotCommandOutput {
        let spawnedChildProcess = try SpawnedChildProcess.spawn(
            executableURL: executableURL,
            arguments: arguments,
            environment: environment,
            workingDirectoryURL: workingDirectoryURL,
            standardInputSource: .nullDevice
        )

        let deadlineWatchdog = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                // Cancelled because the command finished in time.
                return false
            }
            let commandWasStillRunning = !spawnedChildProcess.hasExited
            spawnedChildProcess.signalProcessGroup(SIGKILL)
            return commandWasStillRunning
        }
        defer { deadlineWatchdog.cancel() }

        async let standardOutput = readUntilEndOfFile(spawnedChildProcess.standardOutputReader)
        async let standardError = readUntilEndOfFile(spawnedChildProcess.standardErrorReader)
        let collectedStandardOutput = try await standardOutput
        let collectedStandardError = try await standardError
        let exitStatus = await spawnedChildProcess.waitForExit()

        deadlineWatchdog.cancel()
        if await deadlineWatchdog.value {
            throw OneShotCommandError.timedOut(executablePath: executableURL.path, timeout: timeout)
        }

        return OneShotCommandOutput(
            exitStatus: exitStatus,
            standardOutput: collectedStandardOutput,
            standardError: collectedStandardError
        )
    }

    private static func readUntilEndOfFile(_ fileHandle: FileHandle) async throws -> Data {
        var collectedBytes = Data()
        for try await chunk in PipeChunks.chunks(from: fileHandle) {
            collectedBytes.append(chunk)
        }
        return collectedBytes
    }
}
