import Foundation

// Identifies one routine for its whole life: its entry in routines.json, every run's
// `JobRoutineRun.routineID`, and (from S6) the id the chat agent names in a
// pause-routine tag. Encoded as the bare UUID string; the short id is always derived,
// never stored, so the two can't disagree.
public struct RoutineID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let uuid: UUID

    public init(uuid: UUID) {
        self.uuid = uuid
    }

    // `RoutineStore.makeNewRoutineID` checks for a collision before a routine is created,
    // so the short id names exactly one routine.
    public var shortID: RoutineShortID {
        RoutineShortID(derivedFrom: uuid)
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

// A routine's short id: the same eight base32 characters `JobShortID` derives from a
// UUID (one derivation, so the two can't drift apart), as its own type so a routine's id
// can never be passed where a job's is expected, or the other way round.
public struct RoutineShortID: Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    init(derivedFrom uuid: UUID) {
        rawValue = JobShortID(derivedFrom: uuid).rawValue
    }

    // Accepts a short id as written by the chat agent, which may change its case.
    // Returns nil for anything that isn't eight base32 characters.
    public init?(parsing writtenShortID: String) {
        guard let parsedShortID = JobShortID(parsing: writtenShortID) else {
            return nil
        }
        rawValue = parsedShortID.rawValue
    }

    public var description: String {
        rawValue
    }
}
