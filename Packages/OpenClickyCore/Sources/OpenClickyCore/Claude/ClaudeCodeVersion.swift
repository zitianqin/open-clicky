import Foundation

public enum ClaudeCodeVersionError: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadableOutput(exitStatus: ChildProcessExitStatus, standardOutput: String, standardError: String)

    public var description: String {
        switch self {
        case .unreadableOutput(let exitStatus, let standardOutput, let standardError):
            return "`claude --version` \(exitStatus) with unrecognised output \"\(standardOutput)\": \(standardError)"
        }
    }
}

// The installed Claude Code version, from `claude --version` ("2.1.340 (Claude Code)").
// The panel asks the user to update when it is older than `minimumTestedVersion`, the
// oldest version whose stream-json behaviour (handshake, interrupt, flags) was recorded
// in this package's fixtures.
public struct ClaudeCodeVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    public static let minimumTestedVersion = ClaudeCodeVersion(numericComponents: [2, 1, 340])

    static let commandTimeout: Duration = .seconds(10)

    public let numericComponents: [Int]

    public init(numericComponents: [Int]) {
        self.numericComponents = numericComponents
    }

    public var description: String {
        numericComponents.map(String.init).joined(separator: ".")
    }

    public var isAtLeastMinimumTestedVersion: Bool {
        self >= Self.minimumTestedVersion
    }

    // Parses the leading dotted number, for example "2.1.340" from "2.1.340 (Claude Code)".
    static func parse(versionOutput: String) -> ClaudeCodeVersion? {
        guard let versionToken = versionOutput.split(whereSeparator: \.isWhitespace).first else { return nil }
        let numericComponents = versionToken.split(separator: ".").map { Int($0) }
        guard !numericComponents.isEmpty, numericComponents.allSatisfy({ $0 != nil }) else { return nil }
        return ClaudeCodeVersion(numericComponents: numericComponents.compactMap { $0 })
    }

    public static func query(executableURL: URL, environment: [String: String]) async throws -> ClaudeCodeVersion {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: ["--version"],
            environment: environment,
            timeout: commandTimeout
        )
        let standardOutputText = String(decoding: commandOutput.standardOutput, as: UTF8.self)
        guard let version = parse(versionOutput: standardOutputText) else {
            throw ClaudeCodeVersionError.unreadableOutput(
                exitStatus: commandOutput.exitStatus,
                standardOutput: standardOutputText,
                standardError: commandOutput.standardErrorText
            )
        }
        return version
    }

    // Missing trailing components count as zero, so "2.1" equals "2.1.0".
    public static func == (lhs: ClaudeCodeVersion, rhs: ClaudeCodeVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    public static func < (lhs: ClaudeCodeVersion, rhs: ClaudeCodeVersion) -> Bool {
        let componentCount = max(lhs.numericComponents.count, rhs.numericComponents.count)
        for componentIndex in 0..<componentCount {
            let lhsComponent = componentIndex < lhs.numericComponents.count ? lhs.numericComponents[componentIndex] : 0
            let rhsComponent = componentIndex < rhs.numericComponents.count ? rhs.numericComponents[componentIndex] : 0
            if lhsComponent != rhsComponent {
                return lhsComponent < rhsComponent
            }
        }
        return false
    }
}
