import Foundation

// The built-in "Mac apps" connector (plan D3, D11): the `openclicky-mac-tools` helper that
// ships in OpenClicky's `Contents/MacOS`, run through the ordinary connector path (fd-3
// configuration, init check, server naming, approval cards, log cleanup, process-group
// end). It differs from a user's connector in three ways, all decided here:
// - a reserved id, so Settings can't save, edit or remove a connector with it, and no
//   user connector can take its name;
// - its definition is made at each lookup from the switches in Settings and the helper's
//   path in the running app (`Bundle.main.url(forAuxiliaryExecutable:)`), never saved;
// - no environment variables and so no secrets.
public enum MacAppsConnector {
    // Fixed for every install, so a job created with the connector finds it again at each
    // turn (`JobConnectorLookup` looks connectors up by id) and its MCP server name
    // (derived from the id) never changes. Chosen once, at random.
    public static let connectorID = JobConnectorID(uuid: UUID(uuid: (0x6F, 0x8A, 0x3C, 0x51, 0x2E, 0xB4, 0x4D, 0x07, 0x9A, 0x13, 0x5C, 0xE2, 0x71, 0x0B, 0xD8, 0x46)))
    // What Settings, the approval card and the chat's abilities block call it.
    public static let displayName = "Mac apps"
    // The helper's file name in `Contents/MacOS`: the Xcode target's product name.
    public static let helperExecutableName = "openclicky-mac-tools"
    // The server name the helper reports in `initialize`.
    public static let serverInfoName = "openclicky-mac-apps"

    public static func isReserved(_ connectorID: JobConnectorID) -> Bool {
        connectorID == self.connectorID
    }

    // The connector as a turn starts it: the helper at `helperExecutablePath`, told the
    // enabled groups and the consent folders the user has allowed. Nil when no group is
    // enabled, so it isn't offered at all. The job folder is added per turn
    // (`MacAppsHelperArguments.addingJobFolder`), since one definition serves every job.
    public static func definition(helperExecutablePath: String, enabledGroups: Set<MacToolGroup>, grantedConsentFolderPaths: [String]) -> JobConnector? {
        guard !enabledGroups.isEmpty else { return nil }
        let helperArguments = MacAppsHelperArguments(enabledGroups: enabledGroups, jobFolderPath: nil, grantedConsentFolderPaths: grantedConsentFolderPaths)
        return JobConnector(
            id: connectorID,
            displayName: displayName,
            executablePath: helperExecutablePath,
            arguments: helperArguments.commandLineArguments,
            environmentVariables: [])
    }

    // The definition cut down to the groups a job asked for (`JobRecord.requestedMacAppGroups`):
    // only groups both asked for and switched on in `definition` stay. Nil, so the job
    // gets no helper at all, when none are left, when `definition` isn't the built-in
    // connector, or when its arguments don't parse (the caller logs it). Used when a job is
    // created and again at every turn, so a group switched off since, or never asked
    // for, is never offered.
    public static func narrowed(_ definition: JobConnector, toRequestedGroups requestedGroups: some Sequence<MacToolGroup>) -> JobConnector? {
        guard isReserved(definition.id), definition.environmentVariables.isEmpty,
              let switchedOnArguments = try? MacAppsHelperArguments.parse(definition.arguments, requiresJobFolder: false),
              switchedOnArguments.jobFolderPath == nil else {
            return nil
        }
        let narrowedGroups = switchedOnArguments.enabledGroups.intersection(requestedGroups)
        guard !narrowedGroups.isEmpty else { return nil }
        let narrowedArguments = MacAppsHelperArguments(enabledGroups: narrowedGroups, jobFolderPath: nil, grantedConsentFolderPaths: switchedOnArguments.grantedConsentFolderPaths)
        return JobConnector(
            id: definition.id,
            displayName: definition.displayName,
            executablePath: definition.executablePath,
            arguments: narrowedArguments.commandLineArguments,
            environmentVariables: [])
    }

    // The turn's definition with the browser turn token in the helper's environment
    // (plan Revision 1 item 1): it reaches the helper only through the turn's
    // `--mcp-config` on fd 3, never argv, a file or a record. Settings' definition never
    // has it; `ClaudeJobSession` adds it per turn, after narrowing.
    static func addingBrowserTurnToken(_ turnToken: String, to definition: JobConnector) -> JobConnector {
        JobConnector(
            id: definition.id,
            displayName: definition.displayName,
            executablePath: definition.executablePath,
            arguments: definition.arguments,
            environmentVariables: [JobConnectorEnvironmentVariable(name: BrowserHelperTurnToken.environmentVariableName, value: .plain(turnToken))])
    }

    // The only environment the helper may be started with: none, or just the browser
    // turn token (`addingBrowserTurnToken`). Anything else is refused before the spawn.
    static func hasOnlyTurnEnvironment(_ definition: JobConnector) -> Bool {
        switch definition.environmentVariables.count {
        case 0:
            return true
        case 1:
            let environmentVariable = definition.environmentVariables[0]
            guard environmentVariable.name == BrowserHelperTurnToken.environmentVariableName,
                  case .plain(let turnToken) = environmentVariable.value else { return false }
            return BrowserHelperTurnToken.fromEnvironment([environmentVariable.name: turnToken]) != nil
        default:
            return false
        }
    }

    // The groups a definition offers, for the chat's abilities block; empty when it
    // isn't the built-in connector or doesn't parse.
    public static func offeredGroups(of definition: JobConnector) -> [MacToolGroup] {
        guard isReserved(definition.id),
              let switchedOnArguments = try? MacAppsHelperArguments.parse(definition.arguments, requiresJobFolder: false) else {
            return []
        }
        return MacToolGroup.allCases.filter(switchedOnArguments.enabledGroups.contains)
    }
}

// The `apps=` field of a `[JOB:start:<title>|apps=<group>,<group>]` tag: which Mac apps
// groups the job asks for. Read only from the tag, by `AgentReplyStreamParser`, never
// from the brief. Group names are `MacToolGroup` raw values, separated by commas,
// any case, spaces around them ignored. Strict: an unknown or repeated group, or none,
// refuses the whole directive rather than guessing what the agent meant.
enum MacAppsDirectiveField {
    static let fieldNamePrefix = "apps="
    static let groupSeparator: Character = ","

    // Whether a tag field is the apps field (it starts with `apps=`, any case, after
    // leading spaces). Anything else is part of the title.
    static func isAppsField(_ writtenField: String) -> Bool {
        writtenField.drop(while: { $0.isWhitespace }).lowercased().hasPrefix(fieldNamePrefix)
    }

    // The groups in `MacToolGroup.allCases` order, or nil when the field is invalid.
    static func requestedGroups(fromAppsField writtenField: String) -> [MacToolGroup]? {
        let fieldValue = writtenField.drop(while: { $0.isWhitespace }).dropFirst(fieldNamePrefix.count)
        var requestedGroups = Set<MacToolGroup>()
        for writtenGroupName in fieldValue.split(separator: groupSeparator, omittingEmptySubsequences: false) {
            let groupName = writtenGroupName.trimmingCharacters(in: .whitespaces).lowercased()
            guard let toolGroup = MacToolGroup(rawValue: groupName),
                  requestedGroups.insert(toolGroup).inserted else {
                return nil
            }
        }
        guard !requestedGroups.isEmpty else { return nil }
        return MacToolGroup.allCases.filter(requestedGroups.contains)
    }
}

public enum MacAppsHelperArgumentsError: Error, Hashable, Sendable, CustomStringConvertible {
    case unknownOption(String)
    case missingValue(option: String)
    case unknownGroup(String)
    case groupNamedTwice(String)
    case noGroupEnabled
    case jobFolderMissing
    case jobFolderGivenTwice
    case pathNotAbsolute(String)

    public var description: String {
        switch self {
        case .unknownOption(let option): return "unknown option \(option)"
        case .missingValue(let option): return "\(option) needs a value"
        case .unknownGroup(let groupName): return "unknown group \(groupName)"
        case .groupNamedTwice(let groupName): return "group \(groupName) named twice"
        case .noGroupEnabled: return "no group enabled"
        case .jobFolderMissing: return "no job folder given"
        case .jobFolderGivenTwice: return "job folder given twice"
        case .pathNotAbsolute(let path): return "\(path) isn't an absolute path"
        }
    }
}

// The helper's command line: which groups' tools it offers, the job folder it copies
// attachments into, and the consent-protected folders (Desktop, Documents, Downloads)
// OpenClicky has been allowed to read. Written by the app (`commandLineArguments`) and
// read by the helper (`parse`), the one description of the format, so the two can't
// disagree.
//
//   --group <calendar|reminders|contacts|files>   once per enabled group
//   --granted-folder <absolute path>               once per allowed consent folder
//   --job-folder <absolute path>                   exactly once (added per turn)
//
// The parser is strict: an unknown option or group, a repeated group or job folder, a
// relative path or no group at all is refused, and the helper exits without serving.
public struct MacAppsHelperArguments: Hashable, Sendable {
    static let groupOption = "--group"
    static let grantedFolderOption = "--granted-folder"
    static let jobFolderOption = "--job-folder"

    public let enabledGroups: Set<MacToolGroup>
    // Nil in the saved-free definition; a turn adds it, and the helper requires it.
    public let jobFolderPath: String?
    public let grantedConsentFolderPaths: [String]

    public init(enabledGroups: Set<MacToolGroup>, jobFolderPath: String?, grantedConsentFolderPaths: [String]) {
        self.enabledGroups = enabledGroups
        self.jobFolderPath = jobFolderPath
        self.grantedConsentFolderPaths = grantedConsentFolderPaths
    }

    // Groups in `MacToolGroup.allCases` order, so the same switches give the same argv.
    public var commandLineArguments: [String] {
        var commandLineArguments: [String] = []
        for toolGroup in MacToolGroup.allCases where enabledGroups.contains(toolGroup) {
            commandLineArguments += [Self.groupOption, toolGroup.rawValue]
        }
        for grantedConsentFolderPath in grantedConsentFolderPaths {
            commandLineArguments += [Self.grantedFolderOption, grantedConsentFolderPath]
        }
        if let jobFolderPath {
            commandLineArguments += [Self.jobFolderOption, jobFolderPath]
        }
        return commandLineArguments
    }

    // The definition's arguments with this turn's job folder added.
    public static func addingJobFolder(_ jobFolderPath: String, to definitionArguments: [String]) -> [String] {
        definitionArguments + [jobFolderOption, jobFolderPath]
    }

    // Reads arguments written by `commandLineArguments`. `requiresJobFolder` is false only
    // when checking a definition before a turn adds its folder.
    public static func parse(_ commandLineArguments: [String], requiresJobFolder: Bool = true) throws(MacAppsHelperArgumentsError) -> MacAppsHelperArguments {
        var enabledGroups = Set<MacToolGroup>()
        var grantedConsentFolderPaths: [String] = []
        var jobFolderPath: String?
        var remainingArguments = commandLineArguments[...]
        while let option = remainingArguments.popFirst() {
            guard let value = remainingArguments.popFirst() else {
                throw [groupOption, grantedFolderOption, jobFolderOption].contains(option) ? .missingValue(option: option) : .unknownOption(option)
            }
            switch option {
            case groupOption:
                guard let toolGroup = MacToolGroup(rawValue: value) else { throw .unknownGroup(value) }
                guard enabledGroups.insert(toolGroup).inserted else { throw .groupNamedTwice(value) }
            case grantedFolderOption:
                guard value.hasPrefix("/") else { throw .pathNotAbsolute(value) }
                grantedConsentFolderPaths.append(value)
            case jobFolderOption:
                guard jobFolderPath == nil else { throw .jobFolderGivenTwice }
                guard value.hasPrefix("/") else { throw .pathNotAbsolute(value) }
                jobFolderPath = value
            default:
                throw .unknownOption(option)
            }
        }
        guard !enabledGroups.isEmpty else { throw .noGroupEnabled }
        if requiresJobFolder && jobFolderPath == nil { throw .jobFolderMissing }
        return MacAppsHelperArguments(enabledGroups: enabledGroups, jobFolderPath: jobFolderPath, grantedConsentFolderPaths: grantedConsentFolderPaths)
    }

    // The `mcp__…` tool names a turn may list for this server: only the enabled groups'
    // (plan: the init check fails a job whose Mac apps server lists any other).
    public var allowedToolNames: Set<String> {
        Set(MacToolName.allCases.filter { enabledGroups.contains($0.group) }.map(\.rawValue))
    }
}
