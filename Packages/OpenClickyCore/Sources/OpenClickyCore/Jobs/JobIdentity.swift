import Foundation

// Identifies one background job for its whole life: the record folder, the Claude
// session id (`--session-id <uuid>`) and every card, tag and recall entry refer to it.
// Encoded as the bare UUID string; the short id is always derived, never stored, so
// the two can't disagree.
public struct JobID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let uuid: UUID

    public init(uuid: UUID) {
        self.uuid = uuid
    }

    // The id the chat agent writes in `[JOB:continue:<id>]` tags and the card and folder
    // name show. Two different jobs can share one (40 bits), so `JobStore.makeNewJobID`
    // checks for a collision before a job is created.
    public var shortID: JobShortID {
        JobShortID(derivedFrom: uuid)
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

// Eight lowercase base32 characters (RFC 4648 alphabet: a-z and 2-7) taken from the
// first 40 bits of the job's UUID. Lowercase letters and digits only, so the id is
// safe in a folder name, unambiguous inside a tag, and readable on a card.
public struct JobShortID: Hashable, Sendable, CustomStringConvertible {
    static let base32Alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    static let bitsPerBase32Character = 5
    static let characterCount = 8

    public let rawValue: String

    init(derivedFrom uuid: UUID) {
        let uuidBytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }
        let bitCount = Self.characterCount * Self.bitsPerBase32Character
        let bitsPerByte = UInt8.bitWidth
        let leadingBytes = uuidBytes.prefix(bitCount / bitsPerByte)
        // The leading bytes as one big-endian integer; 40 bits fit easily in 64.
        let leadingBits = leadingBytes.reduce(UInt64(0)) { accumulatedBits, byte in
            (accumulatedBits << bitsPerByte) | UInt64(byte)
        }
        let base32CharacterMask = UInt64((1 << Self.bitsPerBase32Character) - 1)
        rawValue = String((0..<Self.characterCount).map { characterIndex in
            let shift = UInt64(bitCount - (characterIndex + 1) * Self.bitsPerBase32Character)
            return Self.base32Alphabet[Int((leadingBits >> shift) & base32CharacterMask)]
        })
    }

    // Accepts a short id as written by the chat agent, which may change its case.
    // Returns nil for anything that isn't eight base32 characters.
    public init?(parsing writtenShortID: String) {
        let lowercasedShortID = writtenShortID.lowercased()
        guard lowercasedShortID.count == Self.characterCount,
              lowercasedShortID.allSatisfy(Self.base32Alphabet.contains) else {
            return nil
        }
        rawValue = lowercasedShortID
    }

    public var description: String {
        rawValue
    }
}
