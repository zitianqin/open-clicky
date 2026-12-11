import Darwin
import Foundation

public enum MacAppsHelperStartError: Error, Hashable, Sendable, CustomStringConvertible {
    case arguments(MacAppsHelperArgumentsError)
    // The job folder must be one job's folder, directly inside the jobs folder: the copy
    // tool writes there, and anywhere else would let a misconfigured turn write outside it.
    case jobFolderNotInJobsFolder(path: String)
    case toolbox(MacToolboxConfigurationError)

    public var description: String {
        switch self {
        case .arguments(let argumentsError): return "Bad arguments: \(argumentsError.description)"
        case .jobFolderNotInJobsFolder(let path): return "\(path) isn't a job's folder"
        case .toolbox(let configurationError): return configurationError.description
        }
    }
}

// What the `openclicky-mac-tools` executable does, kept here so it is built and tested with
// the package: read the arguments (`MacAppsHelperArguments`), make the enabled groups'
// backends and nothing else, and serve MCP on stdin and stdout until the CLI closes them.
// Every problem before serving is written to stderr (which the CLI keeps in its MCP log,
// deleted after the turn) and ends the process with `startFailureExitCode`, so the CLI
// marks the server failed and the card says it didn't start.
public enum MacAppsHelper {
    // EX_USAGE from sysexits(3): the command line was wrong.
    public static let startFailureExitCode: Int32 = 64
    // Reported in `initialize`. Not the app's version: the helper ships inside the app and
    // is replaced with it, so it only names the protocol subset this file speaks.
    static let serverVersion = "1"

    public static func run(commandLineArguments: [String]) async -> Int32 {
        let toolbox: MacToolbox
        do throws(MacAppsHelperStartError) {
            toolbox = try makeToolbox(
                commandLineArguments: commandLineArguments,
                jobsAgentFolderURL: JobWorkspaceLayout.defaultAgentFolderURL(homeDirectoryURL: FileManager.default.homeDirectoryForCurrentUser),
                timeZone: .current)
        } catch {
            writeToStandardError("openclicky-mac-tools: \(error.description)")
            return startFailureExitCode
        }
        let server = MCPStdioServer(serverName: MacAppsConnector.serverInfoName, serverVersion: serverVersion, toolProvider: toolbox) { discardedMessage in
            writeToStandardError("openclicky-mac-tools: \(discardedMessage)")
        }
        switch await MCPStdioTransport.serve(server, readingFrom: STDIN_FILENO, writingTo: STDOUT_FILENO) {
        case .inputEnded:
            return 0
        case .inputFailed(let errorNumber):
            writeToStandardError("openclicky-mac-tools: reading stdin failed: \(String(cString: strerror(errorNumber)))")
            return 1
        case .outputFailed(let errorNumber):
            // EPIPE is the CLI going away mid-answer; anything else is worth a line.
            if errorNumber != EPIPE {
                writeToStandardError("openclicky-mac-tools: writing stdout failed: \(String(cString: strerror(errorNumber)))")
            }
            return 1
        }
    }

    // The toolbox for these arguments, with real backends for the enabled groups only, so
    // a group that's off never has a framework object made. Making them touches no data
    // and asks nothing: each reads the permission status when a tool is called.
    static func makeToolbox(commandLineArguments: [String], jobsAgentFolderURL: URL, timeZone: TimeZone) throws(MacAppsHelperStartError) -> MacToolbox {
        let helperArguments: MacAppsHelperArguments
        do throws(MacAppsHelperArgumentsError) {
            helperArguments = try MacAppsHelperArguments.parse(commandLineArguments)
        } catch {
            throw .arguments(error)
        }
        guard let jobFolderPath = helperArguments.jobFolderPath else { throw .arguments(.jobFolderMissing) }
        let jobFolderURL = URL(filePath: jobFolderPath, directoryHint: .isDirectory)
        guard isDirectChild(jobFolderURL, of: jobsAgentFolderURL) else {
            throw .jobFolderNotInJobsFolder(path: jobFolderPath)
        }
        let enabledGroups = helperArguments.enabledGroups
        var backends = MacToolBackends()
        if enabledGroups.contains(.calendar) {
            backends.calendarReader = CalendarAgendaReader(eventSource: EventKitCalendarEventSource())
            backends.calendarWriter = EventKitCalendarEventWriter(timeZone: timeZone)
        }
        if enabledGroups.contains(.reminders) {
            backends.reminders = EventKitRemindersAccess(timeZone: timeZone)
        }
        if enabledGroups.contains(.contacts) {
            backends.contacts = ContactsFrameworkAccess()
        }
        if enabledGroups.contains(.files) {
            backends.fileSearch = SpotlightFileSearch()
            backends.attachmentCopy = JobAttachmentCopy.forCurrentUser(
                jobsStoreFolderURL: JobStore.defaultStoreFolderURL,
                jobsAgentFolderURL: jobsAgentFolderURL,
                consentGrantedFolderURLs: helperArguments.grantedConsentFolderPaths.map { URL(filePath: $0, directoryHint: .isDirectory) })
        }
        if enabledGroups.contains(.browserRead) {
            // Without a token (a turn the app gave none) every call is refused as not
            // connected; the other groups still work.
            backends.browser = BrowserBrokerConnection(turnToken: BrowserHelperTurnToken.fromEnvironment())
        }
        do throws(MacToolboxConfigurationError) {
            return try MacToolbox(enabledGroups: enabledGroups, backends: backends, jobFolderURL: jobFolderURL, timeZone: timeZone)
        } catch {
            throw .toolbox(error)
        }
    }

    // Exactly one level inside the jobs folder (links resolved, case ignored, as
    // `JobStore.isItem` compares), and not the jobs folder itself.
    static func isDirectChild(_ itemURL: URL, of folderURL: URL) -> Bool {
        let parentURL = itemURL.standardizedFileURL.deletingLastPathComponent()
        return JobStore.isItem(at: itemURL, insideFolder: folderURL)
            && JobStore.isItem(at: parentURL, insideFolder: folderURL)
            && JobStore.isItem(at: folderURL, insideFolder: parentURL)
            && !JobStore.isItem(at: folderURL, insideFolder: itemURL)
    }

    private static func writeToStandardError(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
