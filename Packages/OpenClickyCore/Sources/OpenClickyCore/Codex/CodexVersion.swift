import Foundation

public enum CodexVersionError: Error, Sendable, Equatable, CustomStringConvertible {
    case unreadableOutput(exitStatus: ChildProcessExitStatus, standardOutput: String, standardError: String)

    public var description: String {
        switch self {
        case .unreadableOutput(let exitStatus, let standardOutput, let standardError):
            return "`codex --version` \(exitStatus) with unrecognised output \"\(standardOutput)\": \(standardError)"
        }
    }
}

// The installed Codex version, from `codex --version` ("codex-cli 0.167.0").
//
// The app-server protocol isn't frozen: its schema is generated per version and
// methods can be removed. The panel asks the user to update when the installed CLI is
// older than `minimumTestedVersion`, the version this package's fixtures were
// recorded with and its protocol types were checked against.
public struct CodexVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    public static let minimumTestedVersion = CodexVersion(numericComponents: [0, 167, 0])

    // `codex` is a Node script; a cold Node start on a busy machine takes a few seconds.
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

    // Takes the first whitespace-separated token that is a dotted number, so the
    // program name in front ("codex-cli") doesn't matter.
    static func parse(versionOutput: String) -> CodexVersion? {
        for versionToken in versionOutput.split(whereSeparator: \.isWhitespace) {
            let numericComponents = versionToken.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
            if !numericComponents.isEmpty, numericComponents.allSatisfy({ $0 != nil }) {
                return CodexVersion(numericComponents: numericComponents.compactMap { $0 })
            }
        }
        return nil
    }

    public static func query(executableURL: URL, environment: [String: String]) async throws -> CodexVersion {
        let commandOutput = try await OneShotCommandRunner.run(
            executableURL: executableURL,
            arguments: ["--version"],
            environment: environment,
            timeout: commandTimeout
        )
        let standardOutputText = String(decoding: commandOutput.standardOutput, as: UTF8.self)
        guard let version = parse(versionOutput: standardOutputText) else {
            throw CodexVersionError.unreadableOutput(
                exitStatus: commandOutput.exitStatus,
                standardOutput: standardOutputText,
                standardError: commandOutput.standardErrorText
            )
        }
        return version
    }

    // Missing trailing components count as zero, so "0.167" equals "0.167.0".
    public static func == (lhs: CodexVersion, rhs: CodexVersion) -> Bool {
        !(lhs < rhs) && !(rhs < lhs)
    }

    public static func < (lhs: CodexVersion, rhs: CodexVersion) -> Bool {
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
