import Darwin
import Foundation

public enum ClaudeJobMCPConfigurationError: Error, Hashable, Sendable, CustomStringConvertible {
    // The connector itself breaks a rule (an edited record, or settings saved before a rule).
    case connectorInvalid(displayName: String, problem: JobConnectorProblem)
    case secretUnreadable(displayName: String, variableName: String, readError: JobConnectorSecretReadError)
    case secretUnusable(displayName: String, variableName: String, problem: JobConnectorProblem)

    public var description: String {
        switch self {
        case .connectorInvalid(let displayName, let problem):
            return "The connector \(displayName) can't be used: \(problem.description) Fix it in Settings › Connectors, then Resume."
        case .secretUnreadable(let displayName, let variableName, let readError):
            return "Couldn't read the secret \(variableName) of the connector \(displayName): \(readError.description). Save it again in Settings › Connectors, then Resume."
        case .secretUnusable(let displayName, let variableName, let problem):
            return "The secret \(variableName) of the connector \(displayName) can't be used: \(problem.description) Save it again in Settings › Connectors, then Resume."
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

    // The `--mcp-config` JSON for `connectors`, with each secret read from
    // `secretReader` now. Throws on the first connector or secret that can't be used: a
    // job never starts without a connector the user attached.
    static func configurationData(for connectors: [JobConnector], secretReader: any JobConnectorSecretReading) async throws(ClaudeJobMCPConfigurationError) -> Data {
        var serversByName: [String: JobJSONValue] = [:]
        for connector in connectors {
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
            serversByName[connector.serverName] = .object([
                "type": .string(localServerTransportType),
                "command": .string(connector.executablePath),
                "args": .array(connector.arguments.map(JobJSONValue.string)),
                "env": .object(environmentValues),
            ])
        }
        let configuration = JobJSONValue.object(["mcpServers": .object(serversByName)])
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
        }
    }
}

// Removes what a job's MCP servers wrote to stderr, which the CLI saves under
// `~/Library/Caches/claude-cli-nodejs/<job folder path>/mcp-logs-<server>/` (mode 0644) and
// keeps even with its own switch for it set (FINDINGS M2 §17): a server that prints its
// token on start would leave it there. Run after every turn of a job with connectors.
//
// Only that job's folder is touched, and nothing is followed: every folder on the way is
// opened with `O_NOFOLLOW` from the one before, a link found inside is removed as a link,
// and only entries named `mcp-logs-openclicky-…` (servers OpenClicky configured) go.
enum ClaudeJobMCPLogCleanup {
    // Where the CLI keeps its cache under the home folder (env-paths' macOS cache folder
    // for "claude-cli"), measured in FINDINGS M2 §17.
    static let cacheFolderPathComponents = ["Library", "Caches", "claude-cli-nodejs"]
    static let logFolderNamePrefix = "mcp-logs-" + JobConnector.serverNamePrefix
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

    // Removes the job's `mcp-logs-openclicky-*` folders; returns their names. No cache
    // folder for the job (no server ever wrote) removes nothing.
    @discardableResult
    static func removeLogFolders(ofWorkingDirectoryPath workingDirectoryPath: String, homeFolderPath: String) throws(ClaudeJobMCPLogCleanupError) -> [String] {
        // The home folder is the user's own and is trusted as it is, links included.
        var currentFolderDescriptor = open(homeFolderPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFolderDescriptor >= 0 else {
            throw .couldNotOpen(path: homeFolderPath, errorNumber: errno)
        }
        var currentFolderPath = homeFolderPath
        defer { close(currentFolderDescriptor) }
        for folderName in cacheFolderPathComponents + [cacheFolderName(forWorkingDirectoryPath: workingDirectoryPath)] {
            currentFolderPath += "/" + folderName
            let childFolderDescriptor = openat(currentFolderDescriptor, folderName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard childFolderDescriptor >= 0 else {
                let openErrorNumber = errno
                if openErrorNumber == ENOENT { return [] }
                // With O_DIRECTORY, O_NOFOLLOW on a link fails with ENOTDIR on macOS.
                if openErrorNumber == ENOTDIR || openErrorNumber == ELOOP {
                    throw .notAFolder(path: currentFolderPath)
                }
                throw .couldNotOpen(path: currentFolderPath, errorNumber: openErrorNumber)
            }
            close(currentFolderDescriptor)
            currentFolderDescriptor = childFolderDescriptor
        }
        let logFolderNames = try entryNames(inFolder: currentFolderDescriptor, path: currentFolderPath).filter { $0.hasPrefix(logFolderNamePrefix) }
        for logFolderName in logFolderNames {
            try removeItem(named: logFolderName, inFolder: currentFolderDescriptor, folderPath: currentFolderPath, remainingDepth: maximumRemovedFolderDepth)
        }
        return logFolderNames
    }

    // Removes a file, a link (never what it points to) or a folder with everything in it.
    private static func removeItem(named itemName: String, inFolder folderDescriptor: Int32, folderPath: String, remainingDepth: Int) throws(ClaudeJobMCPLogCleanupError) {
        let itemPath = folderPath + "/" + itemName
        var itemStatus = stat()
        guard fstatat(folderDescriptor, itemName, &itemStatus, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw .couldNotOpen(path: itemPath, errorNumber: errno)
        }
        guard (itemStatus.st_mode & S_IFMT) == S_IFDIR else {
            guard unlinkat(folderDescriptor, itemName, 0) == 0 else {
                throw .couldNotRemove(path: itemPath, errorNumber: errno)
            }
            return
        }
        guard remainingDepth > 0 else { throw .unexpectedlyDeep(path: itemPath) }
        let itemFolderDescriptor = openat(folderDescriptor, itemName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard itemFolderDescriptor >= 0 else {
            throw .couldNotOpen(path: itemPath, errorNumber: errno)
        }
        defer { close(itemFolderDescriptor) }
        for childName in try entryNames(inFolder: itemFolderDescriptor, path: itemPath) {
            try removeItem(named: childName, inFolder: itemFolderDescriptor, folderPath: itemPath, remainingDepth: remainingDepth - 1)
        }
        guard unlinkat(folderDescriptor, itemName, AT_REMOVEDIR) == 0 else {
            throw .couldNotRemove(path: itemPath, errorNumber: errno)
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
