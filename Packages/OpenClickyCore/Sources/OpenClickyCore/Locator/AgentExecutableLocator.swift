import Foundation
import os

// The agent CLIs OpenClicky can drive.
public enum AgentCommandLineTool: Sendable, Equatable, CaseIterable {
    case claudeCode
    case codex

    public var executableName: String {
        switch self {
        case .claudeCode:
            return "claude"
        case .codex:
            return "codex"
        }
    }
}

public enum AgentExecutableResolution: Sendable, Equatable {
    // `environment` is what the CLI should be launched with: the user's login-shell
    // environment, with the executable's own directory on PATH (Codex is a Node
    // script and needs the `node` that sits next to it).
    case found(executableURL: URL, environment: [String: String])
    case notInstalled
}

// Finds an agent CLI the way the user's Terminal would, then in a short list of
// well-known install locations. Call `resolve` again whenever the answer might have
// changed (for example after the user installs the CLI); nothing is cached.
public struct AgentExecutableLocator: Sendable {
    private static let logger = Logger(subsystem: "com.openclicky.core", category: "AgentExecutableLocator")

    public init() {}

    public func resolve(_ commandLineTool: AgentCommandLineTool) async -> AgentExecutableResolution {
        let environment: [String: String]
        // Without the login shell we still have the app's own environment and the
        // well-known directories below, which find most installs.
        do {
            environment = try await LoginShellEnvironment.capture()
        } catch LoginShellEnvironmentError.markerMissingFromShellOutput(let exitStatus, let standardError) {
            // The shell's stderr is whatever the user's rc files print, so it is logged privately.
            Self.logger.error("The login shell \(exitStatus.description, privacy: .public) without printing its environment, using the app's own; stderr: \(standardError, privacy: .private)")
            environment = ProcessInfo.processInfo.environment
        } catch {
            Self.logger.error("Couldn't capture the login shell environment, using the app's own: \(String(describing: error), privacy: .public)")
            environment = ProcessInfo.processInfo.environment
        }
        return Self.resolve(
            executableName: commandLineTool.executableName,
            environment: environment,
            homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser
        )
    }

    static func resolve(
        executableName: String,
        environment: [String: String],
        homeDirectoryURL: URL
    ) -> AgentExecutableResolution {
        let searchPathDirectories = (environment["PATH"] ?? "")
            .split(separator: ":", omittingEmptySubsequences: true)
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
        let candidateDirectories = searchPathDirectories + wellKnownInstallDirectories(
            homeDirectoryURL: homeDirectoryURL,
            nodeVersionManagerDirectoryPath: environment["NVM_DIR"]
        )

        for candidateDirectory in candidateDirectories {
            let candidateExecutableURL = candidateDirectory.appendingPathComponent(executableName)
            guard isExecutableFile(candidateExecutableURL) else { continue }
            return .found(
                executableURL: candidateExecutableURL,
                environment: environmentWithDirectoryOnSearchPath(environment, directory: candidateDirectory)
            )
        }
        return .notInstalled
    }

    // Where the official installers and the common package managers put CLIs, for when
    // the login shell's PATH doesn't include them (or the shell couldn't be run):
    // - ~/.local/bin: Claude Code's native installer
    // - /opt/homebrew/bin, /usr/local/bin: Homebrew on Apple silicon and Intel, and
    //   the default `npm -g` prefix for the system Node
    // - ~/.npm-global/bin: the prefix npm's docs recommend for global installs without sudo
    // - every ~/.nvm/versions/node/*/bin, newest Node first: `npm -g` under nvm
    static func wellKnownInstallDirectories(homeDirectoryURL: URL, nodeVersionManagerDirectoryPath: String?) -> [URL] {
        let nodeVersionManagerDirectoryURL = nodeVersionManagerDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? homeDirectoryURL.appendingPathComponent(".nvm", isDirectory: true)
        return [
            homeDirectoryURL.appendingPathComponent(".local/bin", isDirectory: true),
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            homeDirectoryURL.appendingPathComponent(".npm-global/bin", isDirectory: true),
        ] + nodeVersionManagerBinaryDirectories(nodeVersionManagerDirectoryURL: nodeVersionManagerDirectoryURL)
    }

    private static func nodeVersionManagerBinaryDirectories(nodeVersionManagerDirectoryURL: URL) -> [URL] {
        let installedNodeVersionsURL = nodeVersionManagerDirectoryURL.appendingPathComponent("versions/node", isDirectory: true)
        guard FileManager.default.fileExists(atPath: installedNodeVersionsURL.path) else {
            return []
        }
        let installedNodeVersionNames: [String]
        do {
            installedNodeVersionNames = try FileManager.default.contentsOfDirectory(atPath: installedNodeVersionsURL.path)
        } catch {
            logger.error("Couldn't list nvm's Node versions: \(error.localizedDescription, privacy: .public)")
            return []
        }
        return installedNodeVersionNames
            .sorted { firstVersionName, secondVersionName in
                // "v22.11.0" sorts above "v9.0.0": compare numerically, newest first.
                firstVersionName.compare(secondVersionName, options: .numeric) == .orderedDescending
            }
            .map { installedNodeVersionsURL.appendingPathComponent($0, isDirectory: true).appendingPathComponent("bin", isDirectory: true) }
    }

    private static func isExecutableFile(_ candidateURL: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: candidateURL.path)
    }

    private static func environmentWithDirectoryOnSearchPath(_ environment: [String: String], directory: URL) -> [String: String] {
        var updatedEnvironment = environment
        let existingSearchPathDirectories = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        if !existingSearchPathDirectories.contains(directory.path) {
            updatedEnvironment["PATH"] = ([directory.path] + existingSearchPathDirectories).joined(separator: ":")
        }
        return updatedEnvironment
    }
}
