import Foundation

// Identifies one connector for its whole life: its Keychain items and its MCP server name
// are derived from it, so renaming a connector changes neither. Encoded as the bare UUID.
public struct JobConnectorID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let uuid: UUID

    public init(uuid: UUID) {
        self.uuid = uuid
    }

    public var description: String {
        uuid.uuidString
    }

    public init(from decoder: Decoder) throws {
        uuid = try decoder.singleValueContainer().decode(UUID.self)
    }

    public func encode(to encoder: Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        try singleValueContainer.encode(uuid)
    }
}

// One variable in a connector program's environment. A secret's value is never kept here:
// it lives in the Keychain (the app's `JobConnectorSecretReading`) and is read only when a
// job's turn starts, straight into that turn's MCP configuration.
public struct JobConnectorEnvironmentVariable: Codable, Hashable, Sendable {
    public enum Value: Codable, Hashable, Sendable {
        // Kept as written, in the settings and on every job record that has the connector.
        case plain(String)
        // Kept in the Keychain under the connector's id and this variable's name.
        case keychainSecret
    }

    public let name: String
    public let value: Value

    public init(name: String, value: Value) {
        self.name = name
        self.value = value
    }
}

// A local MCP server the user added in Settings › Connectors: a program on this Mac that a
// background job's Claude Code starts over stdio. Only local programs: a remote server
// answering 401 makes the CLI run its own OAuth and write the user's Claude Keychain item,
// which nothing turns off (FINDINGS M2 §23). Holds no secret, so it can be saved in the
// settings; a job keeps only its id and name (`JobAttachedConnector`) and reads the rest at
// each turn (`JobConnectorLookup`), so a connector removed, turned off or fixed in Settings
// is removed, left out or fixed for the jobs that have it too.
public struct JobConnector: Codable, Hashable, Sendable, Identifiable {
    public let id: JobConnectorID
    // What the user calls it: the Settings list, the approval card and the chat's
    // abilities block show it.
    public let displayName: String
    // The program, by absolute path: a job's PATH is the login shell's, but a full path
    // is what the user saw and approved.
    public let executablePath: String
    public let arguments: [String]
    public let environmentVariables: [JobConnectorEnvironmentVariable]

    public init(id: JobConnectorID, displayName: String, executablePath: String, arguments: [String], environmentVariables: [JobConnectorEnvironmentVariable]) {
        self.id = id
        self.displayName = displayName
        self.executablePath = executablePath
        self.arguments = arguments
        self.environmentVariables = environmentVariables
    }

    // What a job keeps of this connector: its id and its name now. The job's MCP server
    // name and its card's wording come from that, so they don't change when the user
    // renames the connector later; everything else is looked up again at each turn.
    public var attachment: JobAttachedConnector {
        JobAttachedConnector(id: id, displayName: displayName)
    }

    // Which connectors a new job at `autonomyLevel` gets (`JobAutonomyLevel.canHaveConnectors`).
    public static func attachable(_ connectors: [JobConnector], toJobAt autonomyLevel: JobAutonomyLevel) -> [JobConnector] {
        autonomyLevel.canHaveConnectors ? connectors : []
    }
}

// A connector as a job record keeps it (`JobRecord.attachedConnectors`): its id and the name
// it had when the job was created. No command, argument or variable: each turn looks the
// connector up again (`JobConnectorLookup`), so the record never holds a stale copy.
public struct JobAttachedConnector: Codable, Hashable, Sendable {
    public let id: JobConnectorID
    // The connector's name when the job was created: the card and the job's instructions
    // name it so, and its MCP server name is made from it.
    public let displayName: String

    public init(id: JobConnectorID, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    // Every MCP server OpenClicky configures is named with this prefix, so the init check,
    // the approval card and the log cleanup can tell them from anything else.
    static let serverNamePrefix = "openclicky-"
    // Long enough to recognise the connector in a tool name, short enough that
    // `mcp__<server>__<tool>` stays well inside the CLI's tool-name length.
    static let maximumServerNameSlugCharacterCount = 20
    static let fallbackServerNameSlug = "connector"

    // The server's name in the job's MCP configuration, `openclicky-<slug>-<short id>`:
    // lowercase letters, digits and dashes only, so the CLI uses it unchanged in tool
    // names (`mcp__<server>__<tool>`). The short id makes it unique without any check, and
    // it is derived from what the record keeps, never stored, so it can't disagree with it
    // and stays the same for the job's whole life.
    public var serverName: String {
        Self.serverNamePrefix + Self.serverNameSlug(fromDisplayName: displayName) + "-" + JobShortID(derivedFrom: id.uuid).rawValue
    }

    static func serverNameSlug(fromDisplayName displayName: String) -> String {
        var slug = ""
        for unicodeScalar in displayName.lowercased().unicodeScalars {
            let isASCIILetterOrDigit = unicodeScalar.isASCII && (("a"..."z").contains(unicodeScalar) || ("0"..."9").contains(unicodeScalar))
            if isASCIILetterOrDigit {
                slug.unicodeScalars.append(unicodeScalar)
            } else if !slug.isEmpty, !slug.hasSuffix("-") {
                slug += "-"
            }
        }
        slug = String(slug.prefix(maximumServerNameSlugCharacterCount))
        while slug.hasSuffix("-") {
            slug.removeLast()
        }
        return slug.isEmpty ? fallbackServerNameSlug : slug
    }

    // The tool-name prefix the CLI gives this connector's tools (FINDINGS M2 §15).
    var toolNamePrefix: String {
        Self.mcpToolNamePrefix + serverName + Self.mcpToolNameSeparator
    }

    static let mcpToolNamePrefix = "mcp__"
    static let mcpToolNameSeparator = "__"
}

extension JobAutonomyLevel {
    // Every MCP call asks the user (FINDINGS M2 §16), so a job that can't ask
    // (`denyAndCarryOn`, `searchWithoutAsking`) could only have every call refused: it gets
    // no connectors, and the chat is told so (no connectors in its block).
    public var canHaveConnectors: Bool {
        switch self {
        case .askEachTime:
            return true
        case .denyAndCarryOn, .searchWithoutAsking:
            return false
        }
    }
}

// What the card says about one of the job's connectors after a turn. The names are the
// record's; the card shows them with hidden characters escaped (`JobApprovalCardText`).
public enum JobConnectorTurnNotice: Codable, Hashable, Sendable {
    // Removed or switched off in Settings › Connectors since the job was created: the turn
    // ran without it.
    case leftOut(connectorName: String)
    // Given to Claude Code but not connected when the session started (the program failed,
    // didn't answer within `MCP_TIMEOUT`, or the CLI dropped it): the turn ran without its
    // tools. `reason` is the CLI's status, or why there is none.
    case didNotStart(connectorName: String, reason: String)

    public var line: String {
        switch self {
        case .leftOut(let connectorName):
            return "\(connectorName) was removed or turned off in Settings, so this turn ran without it."
        case .didNotStart(let connectorName, let reason):
            return "\(connectorName) didn't start: \(reason). Check its command in Settings › Connectors, then Resume."
        }
    }
}

// One connector in one turn: what the record keeps, and its definition as Settings has it
// now. The server is named from the record; the program, arguments and variables are the
// definition's.
struct JobTurnConnector: Hashable, Sendable {
    let attachment: JobAttachedConnector
    let definition: JobConnector
}

// Where a job's turn finds its connectors' current definitions. The app implements it with
// Settings › Connectors.
public protocol JobConnectorLookup: Sendable {
    // The connector as saved now, or nil when it was removed or switched off: the turn then
    // runs without it and its card says so.
    func currentDefinition(of connectorID: JobConnectorID) async -> JobConnector?
}

// Why a connector can't be saved or attached to a job.
public enum JobConnectorProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case displayNameEmpty
    case displayNameTooLong(maximumCharacterCount: Int)
    // Invisible or line-breaking characters, which could make the approval card or the
    // chat's abilities block show another name than the one saved.
    case displayNameHasHiddenCharacters
    case executablePathNotAbsolute
    case environmentVariableNameInvalid(name: String)
    case environmentVariableNamedTwice(name: String)
    // A secret variable whose field was left empty with no secret saved under its name
    // (a new row, or one renamed): Settings keeps a saved secret only under the same name.
    case secretValueMissing(variableName: String)
    // A NUL can't be passed to a program at all.
    case containsNullCharacter
    // The CLI expands `${VAR}` in a server's command, arguments and environment values
    // from its own environment (FINDINGS M2 §14), so such text wouldn't reach the program
    // as written. Refused rather than changed.
    case containsVariableExpansion
    // Another connector already has this name, ignoring case: their approval cards would
    // read the same.
    case displayNameTaken(displayName: String)
    // Two connectors in one job with the same id, so the same MCP server name.
    case connectorAttachedTwice(displayName: String)
    // The built-in Mac apps connector's id, which Settings never saves, edits or removes
    // (`MacAppsConnector`).
    case reservedForMacApps

    public var description: String {
        switch self {
        case .displayNameEmpty:
            return "Give the connector a name."
        case .displayNameTooLong(let maximumCharacterCount):
            return "Use a name of at most \(maximumCharacterCount) characters."
        case .displayNameHasHiddenCharacters:
            return "The name has invisible characters or line breaks."
        case .executablePathNotAbsolute:
            return "Use the program's full path, starting with /."
        case .environmentVariableNameInvalid(let name):
            return "\(name.isEmpty ? "An empty name" : name) isn't a variable name: use letters, digits and _, not starting with a digit."
        case .environmentVariableNamedTwice(let name):
            return "\(name) is set twice."
        case .secretValueMissing(let variableName):
            return "Enter the secret value of \(variableName)."
        case .containsNullCharacter:
            return "A value contains a NUL character."
        case .containsVariableExpansion:
            return "Claude Code would replace ${…} with its own variables, so it can't be used in the command, arguments or values."
        case .displayNameTaken(let displayName):
            return "Another connector is called \(displayName)."
        case .connectorAttachedTwice(let displayName):
            return "The connector \(displayName) is listed twice."
        case .reservedForMacApps:
            return "The Mac apps connector is built in; use its switches instead."
        }
    }
}

extension JobConnector {
    // Long enough for any service's name; short enough for one line on the card and in
    // the abilities block.
    public static let maximumDisplayNameCharacterCount = 40
    static let variableExpansionOpening = "${"

    // Every rule a connector must meet to be saved or to start in a job. Secret values are
    // checked by `validateValue` when they're saved and again when a turn reads them.
    public func validate() throws(JobConnectorProblem) {
        let trimmedDisplayName = displayName.trimmingCharacters(in: .whitespaces)
        guard !trimmedDisplayName.isEmpty else { throw .displayNameEmpty }
        guard displayName.count <= Self.maximumDisplayNameCharacterCount else {
            throw .displayNameTooLong(maximumCharacterCount: Self.maximumDisplayNameCharacterCount)
        }
        guard JobApprovalCardText.showingInvisibleScalars(in: displayName) == displayName else {
            throw .displayNameHasHiddenCharacters
        }
        guard executablePath.hasPrefix("/") else { throw .executablePathNotAbsolute }
        try Self.validateValue(executablePath)
        for argument in arguments {
            try Self.validateValue(argument)
        }
        var seenVariableNames = Set<String>()
        for environmentVariable in environmentVariables {
            guard Self.isValidEnvironmentVariableName(environmentVariable.name) else {
                throw .environmentVariableNameInvalid(name: environmentVariable.name)
            }
            guard seenVariableNames.insert(environmentVariable.name).inserted else {
                throw .environmentVariableNamedTwice(name: environmentVariable.name)
            }
            if case .plain(let plainValue) = environmentVariable.value {
                try Self.validateValue(plainValue)
            }
        }
    }

    // A command, argument or variable value, plain or secret, as the program must receive it.
    public static func validateValue(_ value: String) throws(JobConnectorProblem) {
        guard !value.unicodeScalars.contains("\0") else { throw .containsNullCharacter }
        guard !value.contains(variableExpansionOpening) else { throw .containsVariableExpansion }
    }

    // The POSIX portable form: letters, digits and underscores, not starting with a digit.
    static func isValidEnvironmentVariableName(_ name: String) -> Bool {
        guard let firstScalar = name.unicodeScalars.first, !("0"..."9").contains(firstScalar) else { return false }
        return name.unicodeScalars.allSatisfy { unicodeScalar in
            unicodeScalar.isASCII && (unicodeScalar == "_" || unicodeScalar.properties.isAlphabetic || ("0"..."9").contains(unicodeScalar))
        }
    }

    // The connector Settings saves from what the user typed: the name, path and variable
    // names trimmed of surrounding spaces (arguments and values are kept exactly), then
    // every rule `validate` holds, and a name no other saved connector has, ignoring case.
    // The one set of save rules: Settings calls it, and a new job's list
    // (`usableForOneJob`) holds the same name rule.
    public static func preparedForSaving(
        id: JobConnectorID,
        displayName: String,
        executablePath: String,
        arguments: [String],
        environmentVariables: [JobConnectorEnvironmentVariable],
        otherSavedConnectors: [JobConnector]
    ) throws(JobConnectorProblem) -> JobConnector {
        let connector = JobConnector(
            id: id,
            displayName: displayName.trimmingCharacters(in: .whitespaces),
            executablePath: executablePath.trimmingCharacters(in: .whitespaces),
            arguments: arguments,
            environmentVariables: environmentVariables.map { environmentVariable in
                JobConnectorEnvironmentVariable(name: environmentVariable.name.trimmingCharacters(in: .whitespaces), value: environmentVariable.value)
            }
        )
        guard !MacAppsConnector.isReserved(id) else { throw .reservedForMacApps }
        try connector.validate()
        // The built-in connector's name counts as taken: its approval cards and the chat's
        // abilities block would otherwise name two connectors the same.
        let isDisplayNameTaken = connector.displayName.caseInsensitiveCompare(MacAppsConnector.displayName) == .orderedSame
            || otherSavedConnectors.contains { otherConnector in
                otherConnector.id != connector.id && otherConnector.hasSameDisplayName(as: connector)
            }
        guard !isDisplayNameTaken else { throw .displayNameTaken(displayName: connector.displayName) }
        return connector
    }

    // The secrets rule for saving this connector (one `preparedForSaving` returned): every
    // secret variable either has a value typed now (`typedSecretVariableNames`) or keeps
    // the one `previouslySavedConnector` has saved under the same name. Settings never
    // reads a saved secret back, so a renamed variable or a new row needs a value typed.
    public func validateSecretsForSaving(typedSecretVariableNames: Set<String>, previouslySavedConnector: JobConnector?) throws(JobConnectorProblem) {
        let previouslySavedSecretNames = Set(previouslySavedConnector?.secretVariableNames ?? [])
        for secretVariableName in secretVariableNames
            where !typedSecretVariableNames.contains(secretVariableName) && !previouslySavedSecretNames.contains(secretVariableName) {
            throw .secretValueMissing(variableName: secretVariableName)
        }
    }

    // The names of the variables kept in the Keychain, in order.
    public var secretVariableNames: [String] {
        environmentVariables.compactMap { environmentVariable in
            environmentVariable.value == .keychainSecret ? environmentVariable.name : nil
        }
    }

    func hasSameDisplayName(as otherConnector: JobConnector) -> Bool {
        displayName.caseInsensitiveCompare(otherConnector.displayName) == .orderedSame
    }

    // The connectors a new job is created with, from those enabled in Settings: each that
    // breaks a rule (settings saved before a rule existed, or edited by hand) is left out
    // with its problem, as is a second one with an id or name already listed, so one bad
    // connector never keeps the others or the job from starting.
    // Also what the chat's abilities block lists, so the chat never hears of a connector a
    // job it starts wouldn't get.
    public static func usableForOneJob(_ connectors: [JobConnector]) -> (usable: [JobConnector], leftOut: [(connector: JobConnector, problem: JobConnectorProblem)]) {
        var usableConnectors: [JobConnector] = []
        var leftOutConnectors: [(connector: JobConnector, problem: JobConnectorProblem)] = []
        for connector in connectors {
            do throws(JobConnectorProblem) {
                try connector.validate()
            } catch {
                leftOutConnectors.append((connector, error))
                continue
            }
            if usableConnectors.contains(where: { $0.id == connector.id }) {
                leftOutConnectors.append((connector, .connectorAttachedTwice(displayName: connector.displayName)))
            } else if usableConnectors.contains(where: { $0.hasSameDisplayName(as: connector) }) {
                leftOutConnectors.append((connector, .displayNameTaken(displayName: connector.displayName)))
            } else {
                usableConnectors.append(connector)
            }
        }
        return (usableConnectors, leftOutConnectors)
    }
}

// Where a connector's secret is read from when a job's turn starts. The app implements it
// with the Keychain; tests use a fake. Async because a Keychain read can wait on the user
// (an ad-hoc-signed update asks again for every item, FINDINGS M2 §25), and that wait must
// not hold a thread of the cooperative pool.
public protocol JobConnectorSecretReading: Sendable {
    func secretValue(ofVariableNamed variableName: String, inConnector connectorID: JobConnectorID) async throws(JobConnectorSecretReadError) -> String
}

public enum JobConnectorSecretReadError: Error, Hashable, Sendable, CustomStringConvertible {
    // Nothing saved under that connector and name: the connector was removed, or the
    // secret was never saved.
    case notFound
    // The Keychain refused or failed the read (the user denied access, the keychain is
    // locked…), with its own words.
    case keychainFailed(detail: String)

    public var description: String {
        switch self {
        case .notFound:
            return "it isn't saved in the Keychain"
        case .keychainFailed(let detail):
            return detail
        }
    }
}
