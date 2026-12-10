import Foundation

// Why a SKILL.md can't be used. Each description is one line for the skill's row in
// Settings.
public enum SkillManifestError: Error, Hashable, Sendable, CustomStringConvertible {
    case notUTF8
    // The file must start with a `---` line and its frontmatter must end with another.
    case missingFrontmatter
    case unterminatedFrontmatter
    // A top-level frontmatter line that isn't `key: value`.
    case unreadableFrontmatterLine(lineNumber: Int)
    case duplicateFrontmatterKey(String)
    case missingName
    case invalidName(String)
    case missingDescription
    case descriptionTooLong(characterCount: Int)
    case descriptionHasControlCharacters
    // Bidi overrides and isolates and other invisible format characters can make text
    // read differently from what it says.
    case invisibleFormatCharacters(key: String)
    // `name`, `description` or `license` written in a YAML form this reader doesn't take
    // (a block, a list, an escape sequence).
    case unsupportedValue(key: String)
    // A key that would grant the skill powers if Claude Code loaded it itself.
    case grantsPowersWhenLoaded(key: String)

    public var description: String {
        switch self {
        case .notUTF8:
            return "SKILL.md isn't UTF-8 text"
        case .missingFrontmatter:
            return "SKILL.md doesn't start with a --- frontmatter block"
        case .unterminatedFrontmatter:
            return "SKILL.md's frontmatter has no closing --- line"
        case .unreadableFrontmatterLine(let lineNumber):
            return "SKILL.md's frontmatter line \(lineNumber) isn't key: value"
        case .duplicateFrontmatterKey(let key):
            return "SKILL.md's frontmatter has \(key) twice"
        case .missingName:
            return "SKILL.md has no name"
        case .invalidName(let name):
            return "The name \(name) isn't lowercase letters, digits and single dashes, up to \(SkillManifest.maximumNameLength) characters"
        case .missingDescription:
            return "SKILL.md has no description"
        case .descriptionTooLong(let characterCount):
            return "The description is \(characterCount) characters; the limit is \(SkillManifest.maximumDescriptionLength)"
        case .descriptionHasControlCharacters:
            return "The description has line breaks or other control characters"
        case .invisibleFormatCharacters(let key):
            return "SKILL.md's \(key) has invisible formatting characters"
        case .unsupportedValue(let key):
            return "SKILL.md's \(key) must be plain text on one line"
        case .grantsPowersWhenLoaded(let key):
            return "SKILL.md declares \(key), which OpenClicky doesn't allow; remove it to use this skill"
        }
    }
}

// The frontmatter of a skill's SKILL.md that OpenClicky reads: its name, description
// and licence. The rest of the file is for the job's agent, which reads it itself.
//
// A strict reader of the subset of YAML that skills use, so the package needs no YAML
// dependency: top-level `key: value` lines, with a value that is plain, "double quoted"
// (no escapes) or 'single quoted'. Indented lines and list items belong to the key above
// them and are skipped, so nested keys (`metadata:`) and lists never need parsing.
// Anything else at the top level fails the skill rather than being guessed at.
public struct SkillManifest: Hashable, Sendable {
    // Claude Code's own skill limits, kept so a skill written for it reads the same here.
    public static let maximumNameLength = 64
    public static let maximumDescriptionLength = 1024
    static let frontmatterDelimiterLine = "---"
    // The format characters a name or description may hold: the zero-width joiner and
    // non-joiner, which emoji sequences and some scripts need. Every other format
    // character (bidi overrides and isolates, zero-width spaces, …) is refused.
    static let allowedFormatCharacters: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]

    // Keys a skill can't have. OpenClicky never lets Claude Code load a skill (a job reads
    // its copy like any file), so they do nothing today; they are refused so that no
    // future way of loading skills can inherit them.
    // - allowed-tools: pre-approves tools; a loaded skill's MCP call ran without asking
    //   (FINDINGS §20, measured).
    // - hooks: Claude Code's skill frontmatter can attach hooks, which run commands (not
    //   measured here).
    // A key the user can delete, so refusing beats rewriting their file (and keeps
    // bundled skills byte-for-byte their upstream copies).
    static let keysThatGrantPowersWhenLoaded: Set<String> = ["allowed-tools", "hooks"]

    public let name: String
    public let description: String
    // The `license` key as written (for example "MIT"), nil when the skill has none.
    public let license: String?
    // The other top-level keys, which OpenClicky ignores (version, author, metadata…).
    public let ignoredFrontmatterKeys: [String]

    public init(parsing skillFileData: Data) throws(SkillManifestError) {
        guard let skillFileText = String(data: skillFileData, encoding: .utf8) else {
            throw .notUTF8
        }
        let frontmatterValuesByKey = try Self.topLevelFrontmatterValues(of: skillFileText)

        for key in frontmatterValuesByKey.keys.sorted() where Self.keysThatGrantPowersWhenLoaded.contains(key) {
            throw .grantsPowersWhenLoaded(key: key)
        }

        guard let rawName = frontmatterValuesByKey["name"], let name = try Self.scalar(rawName, key: "name"), !name.isEmpty else {
            throw .missingName
        }
        guard !Self.hasInvisibleFormatCharacters(name) else {
            throw .invisibleFormatCharacters(key: "name")
        }
        guard name.count <= Self.maximumNameLength, name.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil else {
            throw .invalidName(name)
        }

        guard let rawDescription = frontmatterValuesByKey["description"],
              let description = try Self.scalar(rawDescription, key: "description"),
              !description.isEmpty else {
            throw .missingDescription
        }
        guard description.count <= Self.maximumDescriptionLength else {
            throw .descriptionTooLong(characterCount: description.count)
        }
        guard !Self.hasInvisibleFormatCharacters(description) else {
            throw .invisibleFormatCharacters(key: "description")
        }
        // The description goes into the job's instructions as one line.
        guard !description.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw .descriptionHasControlCharacters
        }

        self.name = name
        self.description = description
        license = try frontmatterValuesByKey["license"].flatMap { rawLicense throws(SkillManifestError) in
            try Self.scalar(rawLicense, key: "license")
        }
        ignoredFrontmatterKeys = frontmatterValuesByKey.keys.filter { !["name", "description", "license"].contains($0) }.sorted()
    }

    private static func hasInvisibleFormatCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .format && !allowedFormatCharacters.contains(scalar)
        }
    }

    // The frontmatter's top-level keys and the raw text after each one's colon.
    private static func topLevelFrontmatterValues(of skillFileText: String) throws(SkillManifestError) -> [String: String] {
        // Windows line endings read the same. Swift treats "\r\n" as one character, so
        // it is replaced before splitting on "\n".
        let lines = skillFileText.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard lines.first == frontmatterDelimiterLine else {
            throw .missingFrontmatter
        }
        guard let closingDelimiterIndex = lines.indices.dropFirst().first(where: { lines[$0] == frontmatterDelimiterLine }) else {
            throw .unterminatedFrontmatter
        }

        var valuesByKey: [String: String] = [:]
        for lineIndex in 1..<closingDelimiterIndex {
            let line = lines[lineIndex]
            // Blank lines, comments, and lines belonging to the key above (indented, or a
            // list item) carry nothing OpenClicky reads.
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") || line.hasPrefix(" ") || line.hasPrefix("\t") || line.hasPrefix("-") {
                continue
            }
            guard let keyMatch = line.wholeMatch(of: /([A-Za-z0-9_][A-Za-z0-9_.-]*):(?:[ \t](.*))?/) else {
                throw .unreadableFrontmatterLine(lineNumber: lineIndex + 1)
            }
            let key = String(keyMatch.output.1)
            guard valuesByKey[key] == nil else {
                throw .duplicateFrontmatterKey(key)
            }
            valuesByKey[key] = keyMatch.output.2.map(String.init) ?? ""
        }
        return valuesByKey
    }

    // A one-line YAML scalar's text, or nil when the key has no value on its line.
    private static func scalar(_ rawValue: String, key: String) throws(SkillManifestError) -> String? {
        let trimmedValue = rawValue.trimmingCharacters(in: .whitespaces)
        guard let firstCharacter = trimmedValue.first else { return nil }
        switch firstCharacter {
        case "\"":
            // Escapes are refused rather than decoded: no skill name or description needs one.
            guard trimmedValue.count >= 2, trimmedValue.hasSuffix("\"") else {
                throw .unsupportedValue(key: key)
            }
            let innerText = trimmedValue.dropFirst().dropLast()
            guard !innerText.contains("\""), !innerText.contains("\\") else {
                throw .unsupportedValue(key: key)
            }
            return String(innerText)
        case "'":
            guard trimmedValue.count >= 2, trimmedValue.hasSuffix("'") else {
                throw .unsupportedValue(key: key)
            }
            let innerText = String(trimmedValue.dropFirst().dropLast())
            // In single quotes, '' is a quote and a lone ' ends the value.
            guard !innerText.replacing("''", with: "").contains("'") else {
                throw .unsupportedValue(key: key)
            }
            return innerText.replacing("''", with: "'")
        // Blocks, flow collections, anchors, aliases, tags and reserved indicators.
        case "|", ">", "[", "{", "&", "*", "!", "%", "@", "`":
            throw .unsupportedValue(key: key)
        default:
            // A plain value ends at a comment (" #").
            let valueWithoutComment = trimmedValue.split(separator: " #", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            return valueWithoutComment.trimmingCharacters(in: .whitespaces)
        }
    }
}
