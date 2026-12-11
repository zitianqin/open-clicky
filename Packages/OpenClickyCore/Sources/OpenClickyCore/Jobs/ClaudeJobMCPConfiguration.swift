import Darwin
import Foundation
import os

public enum ClaudeJobMCPConfigurationError: Error, Hashable, Sendable, CustomStringConvertible {
    // The connector itself breaks a rule (an edited record, or settings saved before a rule).
    case connectorInvalid(displayName: String, problem: JobConnectorProblem)
    case secretUnreadable(displayName: String, variableName: String, readError: JobConnectorSecretReadError)
    case secretUnusable(displayName: String, variableName: String, problem: JobConnectorProblem)
    // The built-in Mac apps connector's definition isn't one `MacAppsConnector` makes
    // (arguments it can't read, a job folder already in them, environment variables).
    case macAppsDefinitionInvalid(detail: String)

    public var description: String {
        switch self {
        case .connectorInvalid(let displayName, let problem):
            return "The connector \(displayName) can't be used: \(problem.description) Fix it in Settings › Connectors, then Resume."
        case .secretUnreadable(let displayName, let variableName, let readError):
            return "Couldn't read the secret \(variableName) of the connector \(displayName): \(readError.description). Save it again in Settings › Connectors, then Resume."
        case .secretUnusable(let displayName, let variableName, let problem):
            return "The secret \(variableName) of the connector \(displayName) can't be used: \(problem.description) Save it again in Settings › Connectors, then Resume."
        case .macAppsDefinitionInvalid(let detail):
            return "The Mac apps connector can't be started: \(detail). Turn its switches off and on again in Settings › Connectors, then Resume."
        }
    }
}

// How a job's connectors reach its Claude Code (FINDINGS M2 §13–§23): a `--mcp-config`
// read from fd 3, one end of a Unix socket pair, written once per turn (`--resume`
// included) with each secret as a literal value in its own server's `env`. Never through
// argv, a file or the CLI's environment: every server inherits the CLI's environment, so
// a secret there would reach every connector, and `ps` shows argv to any process.
enum ClaudeJobMCPConfiguration {
    // fd 3: the first descriptor after stdin, stdout and stderr.
    static let configurationFileDescriptor: Int32 = 3
    // The CLI opens the path read-write, so a pipe gives EACCES; a socket works (FINDINGS
    // M2 §14).
    static let configurationPath = "/dev/fd/3"

    // Read MCP resources without asking anyone (FINDINGS M2 §16), so they are disallowed by
    // name (`--tools` doesn't filter MCP tools; `--disallowedTools` does), and a session
    // that lists either fails the lockdown check.
    static let resourceToolNames = ["ListMcpResourcesTool", "ReadMcpResourceTool"]

    // How long the CLI waits for a server to answer `initialize` before marking it failed.
    // Without it a server that never answers holds the job's start for about 27 s
    // (FINDINGS M2 §22); 5 s let a hanging server fail in 3.5 s while a working local one
    // connects well within it.
    static let serverStartupTimeoutEnvironmentVariableName = "MCP_TIMEOUT"
    static let serverStartupTimeoutMilliseconds = 5000

    // The only transport: a program on this Mac speaking MCP over its stdin and stdout.
    static let localServerTransportType = "stdio"

    // The `--mcp-config` JSON for the turn's connectors, each server named from the record
    // and started from the current definition, with each secret read from `secretReader`
    // now. Throws on the first connector or secret that can't be used: the turn fails
    // resumably and its card says what to fix in Settings, which the next turn reads again.
    // The built-in Mac apps connector is also given `jobFolderPath`, the folder its
    // `copy_file_into_job` copies into (`macAppsArguments`).
    static func configurationData(for turnConnectors: [JobTurnConnector], jobFolderPath: String, secretReader: any JobConnectorSecretReading) async throws(ClaudeJobMCPConfigurationError) -> Data {
        var serversByName: [String: JobJSONValue] = [:]
        for turnConnector in turnConnectors {
            let connector = turnConnector.definition
            do throws(JobConnectorProblem) {
                try connector.validate()
            } catch {
                throw .connectorInvalid(displayName: connector.displayName, problem: error)
            }
            var environmentValues: [String: JobJSONValue] = [:]
            for environmentVariable in connector.environmentVariables {
                switch environmentVariable.value {
                case .plain(let plainValue):
                    environmentValues[environmentVariable.name] = .string(plainValue)
                case .keychainSecret:
                    let secretValue: String
                    do throws(JobConnectorSecretReadError) {
                        secretValue = try await secretReader.secretValue(ofVariableNamed: environmentVariable.name, inConnector: connector.id)
                    } catch {
                        throw .secretUnreadable(displayName: connector.displayName, variableName: environmentVariable.name, readError: error)
                    }
                    do throws(JobConnectorProblem) {
                        try JobConnector.validateValue(secretValue)
                    } catch {
                        throw .secretUnusable(displayName: connector.displayName, variableName: environmentVariable.name, problem: error)
                    }
                    environmentValues[environmentVariable.name] = .string(secretValue)
                }
            }
            let serverArguments = MacAppsConnector.isReserved(connector.id)
                ? try macAppsArguments(of: connector, jobFolderPath: jobFolderPath)
                : connector.arguments
            serversByName[turnConnector.attachment.serverName] = .object([
                "type": .string(localServerTransportType),
                "command": .string(connector.executablePath),
                "args": .array(serverArguments.map(JobJSONValue.string)),
                "env": .object(environmentValues),
            ])
        }
        let configuration = JobJSONValue.object(["mcpServers": .object(serversByName)])
        return encoded(configuration)
    }

    // The Mac apps helper's arguments for this turn: the definition's, checked to be what
    // `MacAppsConnector.definition` writes (groups and granted folders, no job folder yet,
    // no variables but the turn's browser token), plus the job folder.
    static func macAppsArguments(of connector: JobConnector, jobFolderPath: String) throws(ClaudeJobMCPConfigurationError) -> [String] {
        guard MacAppsConnector.hasOnlyTurnEnvironment(connector) else {
            throw .macAppsDefinitionInvalid(detail: "it has environment variables")
        }
        let definitionArguments: MacAppsHelperArguments
        do throws(MacAppsHelperArgumentsError) {
            definitionArguments = try MacAppsHelperArguments.parse(connector.arguments, requiresJobFolder: false)
        } catch {
            throw .macAppsDefinitionInvalid(detail: error.description)
        }
        guard definitionArguments.jobFolderPath == nil else {
            throw .macAppsDefinitionInvalid(detail: "it already names a job folder")
        }
        do throws(JobConnectorProblem) {
            try JobConnector.validateValue(jobFolderPath)
        } catch {
            throw .macAppsDefinitionInvalid(detail: "the job folder's path can't be passed: \(error.description)")
        }
        return MacAppsHelperArguments.addingJobFolder(jobFolderPath, to: connector.arguments)
    }

    private static func encoded(_ configuration: JobJSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            return try encoder.encode(configuration)
        } catch {
            // Only non-finite numbers fail to encode, and the configuration holds strings.
            preconditionFailure("Encoding the MCP configuration failed: \(error)")
        }
    }
}

public enum ClaudeJobMCPLogCleanupError: Error, Hashable, Sendable, CustomStringConvertible {
    // A link (or a file) stands where a folder on the way should be: nothing is followed.
    case notAFolder(path: String)
    case couldNotOpen(path: String, errorNumber: Int32)
    case couldNotRemove(path: String, errorNumber: Int32)
    // Deeper than the CLI ever writes its logs: refused rather than walked.
    case unexpectedlyDeep(path: String)
    // The job folder has no real path (it's gone), so its cache folder can't be named.
    case jobFolderUnresolvable(path: String, errorNumber: Int32)

    public var description: String {
        switch self {
        case .notAFolder(let path):
            return "\(path) isn't a folder"
        case .couldNotOpen(let path, let errorNumber):
            return "Couldn't open \(path): \(String(cString: strerror(errorNumber)))"
        case .couldNotRemove(let path, let errorNumber):
            return "Couldn't remove \(path): \(String(cString: strerror(errorNumber)))"
        case .unexpectedlyDeep(let path):
            return "\(path) is nested deeper than MCP logs are"
        case .jobFolderUnresolvable(let path, let errorNumber):
            return "Couldn't resolve the job folder \(path): \(String(cString: strerror(errorNumber)))"
        }
    }
}

// Removes what a job's MCP servers wrote to stderr, which the CLI saves under
// `~/Library/Caches/claude-cli-nodejs/<job folder path>/mcp-logs-<server>/` (mode 0644) and
// keeps even with its own switch for it set (FINDINGS M2 §17): a server that prints its
// token on start would leave it there (measured, §30).
//
// Only that job's folder is touched, and nothing is followed: every folder on the way is
// opened with `O_NOFOLLOW` from the one before, a link found inside is removed as a link,
// and only entries named `mcp-logs-openclicky-…` (servers OpenClicky configured) go.
enum ClaudeJobMCPLogCleanup {
    // Where the CLI keeps its cache under the home folder (env-paths' macOS cache folder
    // for "claude-cli"), measured in FINDINGS M2 §17.
    static let cacheFolderPathComponents = ["Library", "Caches", "claude-cli-nodejs"]
    static let logFolderNamePrefix = "mcp-logs-" + JobAttachedConnector.serverNamePrefix
    // `mcp-logs-<server>/<time>.jsonl` is all the CLI writes; a little room for a change.
    static let maximumRemovedFolderDepth = 4

    // The CLI's name for a working folder's cache folder: every UTF-16 code unit that isn't
    // an ASCII letter or digit becomes a dash (measured: `/Users/x/.bc-loop` →
    // `-Users-x--bc-loop`; a space and accented letters measured in the M2 S3 fixture).
    static func cacheFolderName(forWorkingDirectoryPath workingDirectoryPath: String) -> String {
        String(workingDirectoryPath.utf16.map { codeUnit -> Character in
            let isASCIILetterOrDigit = (0x30...0x39).contains(codeUnit) || (0x41...0x5A).contains(codeUnit) || (0x61...0x7A).contains(codeUnit)
            return isASCIILetterOrDigit ? Character(Unicode.Scalar(UInt8(codeUnit))) : "-"
        })
    }

    // What one cleanup did: the log folders it removed, whether the job had a cache folder
    // at all, and every item it couldn't remove (it carries on past each).
    struct Outcome: Equatable {
        var removedLogFolderNames: [String] = []
        var isCacheFolderPresent = false
        var failures: [ClaudeJobMCPLogCleanupError] = []
    }

    // Removes the job's `mcp-logs-openclicky-*` folders. Run after each connector turn, at
    // launch (a turn a crash or quit cut short), and before the job is deleted or pruned.
    // `jobFolderURL` is resolved with `realpath(3)`, the kernel's path a process in it gets
    // from `getcwd()` (`/private/tmp/…`), which is what the CLI names the cache folder from;
    // Foundation's link resolution drops `/private` (measured, FINDINGS M2 §30). A job folder
    // that's gone can't be resolved and is reported as a failure.
    static func removeLogFolders(ofJobFolderAt jobFolderURL: URL, homeFolderPath: String) -> Outcome {
        guard let realJobFolderPath = realPath(of: jobFolderURL) else {
            return Outcome(failures: [.jobFolderUnresolvable(path: jobFolderURL.path, errorNumber: errno)])
        }
        return removeLogFolders(ofWorkingDirectoryPath: realJobFolderPath, homeFolderPath: homeFolderPath)
    }

    static func removeLogFolders(ofWorkingDirectoryPath workingDirectoryPath: String, homeFolderPath: String) -> Outcome {
        var outcome = Outcome()
        // The home folder is the user's own and is trusted as it is, links included.
        var currentFolderDescriptor = open(homeFolderPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFolderDescriptor >= 0 else {
            outcome.failures.append(.couldNotOpen(path: homeFolderPath, errorNumber: errno))
            return outcome
        }
        var currentFolderPath = homeFolderPath
        defer { close(currentFolderDescriptor) }
        for folderName in cacheFolderPathComponents + [cacheFolderName(forWorkingDirectoryPath: workingDirectoryPath)] {
            currentFolderPath += "/" + folderName
            let childFolderDescriptor = openat(currentFolderDescriptor, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFolderDescriptor >= 0 else {
                let openErrorNumber = errno
                if openErrorNumber == ENOENT { return outcome }
                // With O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR on macOS.
                if openErrorNumber == ENOTDIR || openErrorNumber == ELOOP {
                    outcome.failures.append(.notAFolder(path: currentFolderPath))
                } else {
                    outcome.failures.append(.couldNotOpen(path: currentFolderPath, errorNumber: openErrorNumber))
                }
                return outcome
            }
            close(currentFolderDescriptor)
            currentFolderDescriptor = childFolderDescriptor
        }
        outcome.isCacheFolderPresent = true
        let logFolderNames: [String]
        do throws(ClaudeJobMCPLogCleanupError) {
            logFolderNames = try entryNames(inFolder: currentFolderDescriptor, path: currentFolderPath).filter { $0.hasPrefix(logFolderNamePrefix) }
        } catch {
            outcome.failures.append(error)
            return outcome
        }
        for logFolderName in logFolderNames {
            let failureCountBefore = outcome.failures.count
            removeItem(named: logFolderName, inFolder: currentFolderDescriptor, folderPath: currentFolderPath, remainingDepth: maximumRemovedFolderDepth, failures: &outcome.failures)
            if outcome.failures.count == failureCountBefore {
                outcome.removedLogFolderNames.append(logFolderName)
            }
        }
        return outcome
    }

    private static let logger = Logger(subsystem: "com.openclicky.core", category: "ClaudeJobMCPLogCleanup")

    // Removes the job's log folders and logs what happened: each failure at error level
    // (paths privately), and, when `expectsCacheFolder` (right after a turn whose servers
    // were started), a missing cache folder at error level too, since then the CLI wrote
    // somewhere this cleanup doesn't look. Nothing is thrown: the turn's outcome, the
    // launch or the delete goes on, and the next cleanup of the job tries again.
    static func removeLogFoldersAndLog(ofJobFolderAt jobFolderURL: URL, homeFolderPath: String, jobID: JobID, expectsCacheFolder: Bool) {
        let outcome = removeLogFolders(ofJobFolderAt: jobFolderURL, homeFolderPath: homeFolderPath)
        let jobShortID = jobID.shortID.rawValue
        for failure in outcome.failures {
            logger.error("Removing the connector logs of job \(jobShortID, privacy: .public) failed: \(failure.description, privacy: .private)")
        }
        if expectsCacheFolder, !outcome.isCacheFolderPresent, outcome.failures.isEmpty {
            logger.error("Job \(jobShortID, privacy: .public) ran connectors but has no Claude Code cache folder where its logs are expected; they may be kept elsewhere")
        }
        if !outcome.removedLogFolderNames.isEmpty {
            logger.notice("Removed \(outcome.removedLogFolderNames.count, privacy: .public) connector log folders of job \(jobShortID, privacy: .public)")
        }
    }

    // The kernel's path for the folder, as `getcwd()` gives it to a process running in it.
    static func realPath(of folderURL: URL) -> String? {
        folderURL.withUnsafeFileSystemRepresentation { fileSystemPath -> String? in
            guard let fileSystemPath, let resolvedPath = realpath(fileSystemPath, nil) else { return nil }
            defer { free(resolvedPath) }
            return String(cString: resolvedPath)
        }
    }

    // Removes a file, a link (never what it points to) or a folder with everything in it,
    // going on past anything it can't remove and adding each to `failures`.
    private static func removeItem(named itemName: String, inFolder folderDescriptor: Int32, folderPath: String, remainingDepth: Int, failures: inout [ClaudeJobMCPLogCleanupError]) {
        let itemPath = folderPath + "/" + itemName
        var itemStatus = stat()
        guard fstatat(folderDescriptor, itemName, &itemStatus, AT_SYMLINK_NOFOLLOW) == 0 else {
            failures.append(.couldNotOpen(path: itemPath, errorNumber: errno))
            return
        }
        guard (itemStatus.st_mode & S_IFMT) == S_IFDIR else {
            if unlinkat(folderDescriptor, itemName, 0) != 0 {
                failures.append(.couldNotRemove(path: itemPath, errorNumber: errno))
            }
            return
        }
        guard remainingDepth > 0 else {
            failures.append(.unexpectedlyDeep(path: itemPath))
            return
        }
        let itemFolderDescriptor = openat(folderDescriptor, itemName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard itemFolderDescriptor >= 0 else {
            failures.append(.couldNotOpen(path: itemPath, errorNumber: errno))
            return
        }
        defer { close(itemFolderDescriptor) }
        let childNames: [String]
        do throws(ClaudeJobMCPLogCleanupError) {
            childNames = try entryNames(inFolder: itemFolderDescriptor, path: itemPath)
        } catch {
            failures.append(error)
            return
        }
        for childName in childNames {
            removeItem(named: childName, inFolder: itemFolderDescriptor, folderPath: itemPath, remainingDepth: remainingDepth - 1, failures: &failures)
        }
        if unlinkat(folderDescriptor, itemName, AT_REMOVEDIR) != 0 {
            failures.append(.couldNotRemove(path: itemPath, errorNumber: errno))
        }
    }

    // The folder's entries but `.` and `..`, read through a duplicate of the descriptor
    // (closing the listing closes the descriptor it was given).
    private static func entryNames(inFolder folderDescriptor: Int32, path: String) throws(ClaudeJobMCPLogCleanupError) -> [String] {
        let listingDescriptor = dup(folderDescriptor)
        guard listingDescriptor >= 0, let folderListing = fdopendir(listingDescriptor) else {
            let listingErrorNumber = errno
            if listingDescriptor >= 0 { close(listingDescriptor) }
            throw .couldNotOpen(path: path, errorNumber: listingErrorNumber)
        }
        defer { closedir(folderListing) }
        // The duplicate shares the read offset, which an earlier listing may have moved.
        rewinddir(folderListing)
        var names: [String] = []
        while let entry = readdir(folderListing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { nameBytes in
                String(decoding: nameBytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." {
                names.append(name)
            }
        }
        return names
    }
}
