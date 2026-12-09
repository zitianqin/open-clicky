import Foundation
import Testing
@testable import OpenClickyCore

struct AgentExecutableDiscoveryTests {
    private let marker = "OPENCLICKY_ENVIRONMENT_FOLLOWS_TEST"

    @Test func parsesEnvironmentAfterTheMarkerOnly() throws {
        // rc files print banners (with "=" signs) before our command runs.
        var shellOutput = Data("Welcome! PATH=not-this\n\(marker)".utf8)
        for entry in ["PATH=/opt/homebrew/bin:/usr/bin", "MULTILINE=first line\nsecond=line", "EMPTY=", "EQUALS=a=b=c"] {
            shellOutput.append(Data(entry.utf8))
            shellOutput.append(0)
        }

        let environment = try #require(LoginShellEnvironment.parseEnvironment(fromShellStandardOutput: shellOutput, marker: marker))
        #expect(environment == [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "MULTILINE": "first line\nsecond=line",
            "EMPTY": "",
            "EQUALS": "a=b=c",
        ])
    }

    @Test func missingMarkerMeansTheShellNeverRanOurCommand() {
        #expect(LoginShellEnvironment.parseEnvironment(fromShellStandardOutput: Data("zsh: command not found\n".utf8), marker: marker) == nil)
    }

    // Unique names, so real installs in the fixed fallback directories (Homebrew,
    // /usr/local/bin) can't satisfy the lookup.
    private let onPathToolName = "openclicky-test-tool-on-path"
    private let nvmOnlyToolName = "openclicky-test-tool-under-nvm"

    @Test func searchesPathBeforeWellKnownDirectories() throws {
        let temporaryDirectoryURL = FileManager.default.temporaryDirectory.appendingPathComponent("openclicky-locator-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryDirectoryURL) }
        let searchPathDirectoryURL = temporaryDirectoryURL.appendingPathComponent("search-path-bin", isDirectory: true)
        let homeDirectoryURL = temporaryDirectoryURL.appendingPathComponent("home", isDirectory: true)
        let nvmBinaryDirectoryURL = homeDirectoryURL.appendingPathComponent(".nvm/versions/node/v22.11.0/bin", isDirectory: true)
        for directoryURL in [searchPathDirectoryURL, nvmBinaryDirectoryURL] {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        for executableURL in [searchPathDirectoryURL.appendingPathComponent(onPathToolName), nvmBinaryDirectoryURL.appendingPathComponent(nvmOnlyToolName)] {
            FileManager.default.createFile(atPath: executableURL.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        let environment = ["PATH": searchPathDirectoryURL.path]

        #expect(AgentExecutableLocator.resolve(executableName: onPathToolName, environment: environment, homeDirectoryURL: homeDirectoryURL)
            == .found(executableURL: searchPathDirectoryURL.appendingPathComponent(onPathToolName), environment: environment))
        // Found through the nvm fallback: its directory goes on PATH so `node` resolves.
        #expect(AgentExecutableLocator.resolve(executableName: nvmOnlyToolName, environment: environment, homeDirectoryURL: homeDirectoryURL)
            == .found(executableURL: nvmBinaryDirectoryURL.appendingPathComponent(nvmOnlyToolName), environment: ["PATH": "\(nvmBinaryDirectoryURL.path):\(searchPathDirectoryURL.path)"]))
    }
}
