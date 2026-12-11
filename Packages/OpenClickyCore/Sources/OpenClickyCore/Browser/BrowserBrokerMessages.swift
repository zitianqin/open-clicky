import Foundation
import Security

// What the bridge and the helper say first on the broker's socket. The broker version is
// the wire protocol's, so a bridge, helper and app from different releases refuse each
// other at once.
struct BrowserBrokerHello: Codable, Hashable, Sendable {
    enum Role: String, Codable, Sendable {
        case bridge
        case helper
    }

    let version: Int
    let role: Role
    // The helper's one-shot turn token; a bridge sends none.
    let token: String?

    static func bridge() -> BrowserBrokerHello {
        BrowserBrokerHello(version: BrowserWireProtocol.version, role: .bridge, token: nil)
    }

    static func helper(turnToken: String) -> BrowserBrokerHello {
        BrowserBrokerHello(version: BrowserWireProtocol.version, role: .helper, token: turnToken)
    }
}

// The broker's answer to a bridge's hello, sent before any command: the bridge was let
// in. A connection that closes before it was a refusal (another build, or no readable
// hello), so the bridge ends; one that closes after it is OpenClicky quitting or
// crashing, so the bridge waits for it to come back.
struct BrowserBrokerAccepted: Codable, Hashable, Sendable {
    let version: Int
    let accepted: Bool

    static let current = BrowserBrokerAccepted(version: BrowserWireProtocol.version, accepted: true)
}

// A tool call from the helper, by an id the helper picks.
struct BrowserBrokerToolCall: Hashable, Sendable {
    let callID: Int64
    let request: BrowserToolRequest
}

extension BrowserBrokerToolCall: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, tool, browser, tab, url
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callID = try container.decode(Int64.self, forKey: .id)
        let toolNameText = try container.decode(String.self, forKey: .tool)
        guard let toolName = BrowserToolName(rawValue: toolNameText) else {
            throw DecodingError.dataCorruptedError(forKey: .tool, in: container, debugDescription: "unknown tool")
        }
        switch toolName {
        case .listSharedTabs:
            request = .listSharedTabs
        case .readPage:
            request = .readPage(
                tab: BrowserTabReference(
                    browserConnectionNumber: try container.decode(Int64.self, forKey: .browser),
                    tabID: try container.decode(Int64.self, forKey: .tab)),
                address: try container.decode(String.self, forKey: .url))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callID, forKey: .id)
        switch request {
        case .listSharedTabs:
            try container.encode(BrowserToolName.listSharedTabs.rawValue, forKey: .tool)
        case .readPage(let tab, let address):
            try container.encode(BrowserToolName.readPage.rawValue, forKey: .tool)
            try container.encode(tab.browserConnectionNumber, forKey: .browser)
            try container.encode(tab.tabID, forKey: .tab)
            try container.encode(address, forKey: .url)
        }
    }
}

// A shared tab as the job sees it: the browser connection it came over, so the job can
// name it back in `browser_read_page`.
struct BrowserBrokerSharedTab: Codable, Hashable, Sendable {
    let browserConnectionNumber: Int64
    let tabID: Int64
    let address: String
    let title: String

    private enum CodingKeys: String, CodingKey {
        case browserConnectionNumber = "browser", tabID = "tab", address = "url", title
    }
}

// Why the broker didn't give a tool call's result: the extension's own refusals, and the
// broker's. The description is the tool's error for the model.
enum BrowserBrokerRefusal: Hashable, Sendable, CustomStringConvertible {
    case extensionRefused(BrowserCommandRefusal)
    case noBrowserConnected
    case browserNotConnected
    case browserDidNotAnswer
    case siteNotAllowed(reason: String)
    case extensionVersionMismatch
    case responseUnreadable
    case notConnectedToOpenClicky

    var description: String {
        switch self {
        case .extensionRefused(let commandRefusal): return commandRefusal.description
        case .noBrowserConnected: return "No browser with OpenClicky's extension is connected. Ask the user to open their browser and share a tab."
        case .browserNotConnected: return "That browser isn't connected any more. List the shared tabs again."
        case .browserDidNotAnswer: return "The browser didn't answer in time."
        case .siteNotAllowed(let reason): return reason
        case .extensionVersionMismatch: return "OpenClicky's browser extension is from a different release. Ask the user to update OpenClicky and reload the extension."
        case .responseUnreadable: return "OpenClicky couldn't read the browser's answer."
        case .notConnectedToOpenClicky: return "This job can't reach OpenClicky's browser connection."
        }
    }
}

extension BrowserBrokerRefusal: Codable {
    private enum Code: String, Codable {
        case extensionRefused = "extension_refused"
        case noBrowserConnected = "no_browser_connected"
        case browserNotConnected = "browser_not_connected"
        case browserDidNotAnswer = "browser_did_not_answer"
        case siteNotAllowed = "site_not_allowed"
        case extensionVersionMismatch = "extension_version_mismatch"
        case responseUnreadable = "response_unreadable"
        case notConnectedToOpenClicky = "not_connected_to_openclicky"
    }

    private enum CodingKeys: String, CodingKey {
        case code, refusal, reason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Code.self, forKey: .code) {
        case .extensionRefused: self = .extensionRefused(try container.decode(BrowserCommandRefusal.self, forKey: .refusal))
        case .noBrowserConnected: self = .noBrowserConnected
        case .browserNotConnected: self = .browserNotConnected
        case .browserDidNotAnswer: self = .browserDidNotAnswer
        case .siteNotAllowed: self = .siteNotAllowed(reason: try container.decode(String.self, forKey: .reason))
        case .extensionVersionMismatch: self = .extensionVersionMismatch
        case .responseUnreadable: self = .responseUnreadable
        case .notConnectedToOpenClicky: self = .notConnectedToOpenClicky
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .extensionRefused(let commandRefusal):
            try container.encode(Code.extensionRefused, forKey: .code)
            try container.encode(commandRefusal, forKey: .refusal)
        case .noBrowserConnected: try container.encode(Code.noBrowserConnected, forKey: .code)
        case .browserNotConnected: try container.encode(Code.browserNotConnected, forKey: .code)
        case .browserDidNotAnswer: try container.encode(Code.browserDidNotAnswer, forKey: .code)
        case .siteNotAllowed(let reason):
            try container.encode(Code.siteNotAllowed, forKey: .code)
            try container.encode(reason, forKey: .reason)
        case .extensionVersionMismatch: try container.encode(Code.extensionVersionMismatch, forKey: .code)
        case .responseUnreadable: try container.encode(Code.responseUnreadable, forKey: .code)
        case .notConnectedToOpenClicky: try container.encode(Code.notConnectedToOpenClicky, forKey: .code)
        }
    }
}

// The broker's answer to one tool call.
struct BrowserBrokerToolResult: Hashable, Sendable {
    enum Outcome: Hashable, Sendable {
        case sharedTabs([BrowserBrokerSharedTab])
        case page(BrowserPageContent)
        case refused(BrowserBrokerRefusal)
    }

    let callID: Int64
    let outcome: Outcome
}

extension BrowserBrokerToolResult: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, tabs, page, refusal
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        callID = try container.decode(Int64.self, forKey: .id)
        if let sharedTabs = try container.decodeIfPresent([BrowserBrokerSharedTab].self, forKey: .tabs) {
            outcome = .sharedTabs(sharedTabs)
        } else if let pageContent = try container.decodeIfPresent(BrowserPageContent.self, forKey: .page) {
            outcome = .page(pageContent)
        } else {
            outcome = .refused(try container.decode(BrowserBrokerRefusal.self, forKey: .refusal))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(callID, forKey: .id)
        switch outcome {
        case .sharedTabs(let sharedTabs): try container.encode(sharedTabs, forKey: .tabs)
        case .page(let pageContent): try container.encode(pageContent, forKey: .page)
        case .refused(let refusal): try container.encode(refusal, forKey: .refusal)
        }
    }
}

// Only the id of a message whose body can't be read (another version, a field missing),
// so its waiter can be answered rather than left to time out.
struct BrowserMessageIDEnvelope: Decodable {
    let id: Int64
}

// The one-shot token that lets one job turn's helper in (plan Revision 1 item 1): 32
// random bytes, written in hex into the helper's environment entry of the turn's
// `--mcp-config` (fd 3, never argv or a file), spent by the helper's first connection and
// dropped when the turn ends.
enum BrowserHelperTurnToken {
    static let environmentVariableName = "OPENCLICKY_BROWSER_TURN_TOKEN"
    static let randomByteCount = 32

    static func generate() -> String {
        var randomBytes = [UInt8](repeating: 0, count: randomByteCount)
        precondition(SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess, "The system's random number generator failed")
        return randomBytes.map { String(format: "%02x", $0) }.joined()
    }

    // The token the app gave this helper, or nil when it was started without one.
    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let token = environment[environmentVariableName],
              token.utf8.count == randomByteCount * 2,
              token.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }) else {
            return nil
        }
        return token
    }
}

// Issues and drops turn tokens: the broker, and a fake in the job session's tests.
public protocol BrowserTurnTokenIssuing: Sendable {
    func issueTurnToken() async -> String
    func dropTurnToken(_ token: String) async
}
