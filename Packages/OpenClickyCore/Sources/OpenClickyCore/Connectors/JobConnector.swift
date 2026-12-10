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
// settings and snapshotted onto every job record that has it (`JobRecord.attachedConnectors`).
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
    // it is derived, never stored, so it can't disagree with the id.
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

    // Which connectors a new job at `autonomyLevel` gets. Every MCP call asks the user
    // (FINDINGS M2 §16), so a job that can't ask (`denyAndCarryOn`, `searchWithoutAsking`)
    // could only have every call refused: it gets none, and the chat is told so (no
    // connectors in its block).
    public static func attachable(_ connectors: [JobConnector], toJobAt autonomyLevel: JobAutonomyLevel) -> [JobConnector] {
        switch autonomyLevel {
        case .askEachTime:
            return connectors
        case .denyAndCarryOn, .searchWithoutAsking:
            return []
        }
    }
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
    // A NUL can't be passed to a program at all.
    case containsNullCharacter
    // The CLI expands `${VAR}` in a server's command, arguments and environment values
    // from its own environment (FINDINGS M2 §14), so such text wouldn't reach the program
    // as written. Refused rather than changed.
    case containsVariableExpansion
    // Two connectors in one job with the same id, so the same MCP server name.
    case connectorAttachedTwice(displayName: String)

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
        case .containsNullCharacter:
            return "A value contains a NUL character."
        case .containsVariableExpansion:
            return "Claude Code would replace ${…} with its own variables, so it can't be used in the command, arguments or values."
        case .connectorAttachedTwice(let displayName):
            return "The connector \(displayName) is listed twice."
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

    // The connectors a job is created with, checked together: each valid, none twice.
    static func validateForOneJob(_ connectors: [JobConnector]) throws(JobConnectorProblem) {
        var seenConnectorIDs = Set<JobConnectorID>()
        for connector in connectors {
            try connector.validate()
            guard seenConnectorIDs.insert(connector.id).inserted else {
                throw .connectorAttachedTwice(displayName: connector.displayName)
            }
        }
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
