import Foundation

// How often a routine repeats, as the editor's Repeat menu offers it. Each maps to one
// `RoutineSchedule` form.
public enum RoutineRepeatKind: CaseIterable, Hashable, Sendable {
    case daily
    case weekdays
    case everyHours
}

// What the routine editor holds while the user types: every field as entered, including
// the ones the chosen repeat kind doesn't use (so switching Repeat back and forth keeps
// the time and the hours). `validated(locale:)` turns it into a routine's definition
// through the package's own types (`RoutineTimeOfDay`, `RoutineHourInterval`,
// `JobSpendLimit`), so the editor holds no rule of its own.
public struct RoutineDraft: Hashable, Sendable {
    public var title: String
    public var brief: String
    public var repeatKind: RoutineRepeatKind
    public var timeOfDay: RoutineTimeOfDay
    public var hourInterval: RoutineHourInterval
    public var autonomyLevel: JobAutonomyLevel
    // The limit per turn in US dollars as typed, in the user's locale; empty means none.
    public var spendLimitText: String

    // A few runs in a working day: what Every N hours starts at until the user changes it.
    static let defaultHourInterval = RoutineHourInterval(uncheckedHours: 6)

    // A new routine's draft: empty title and brief, daily at the morning briefing's time,
    // the routines' default level, no spend limit.
    public static let newRoutine = RoutineDraft(
        title: "",
        brief: "",
        repeatKind: .daily,
        timeOfDay: RoutineTimeOfDay.morningBriefingTime,
        hourInterval: defaultHourInterval,
        autonomyLevel: JobAutonomyLevel.defaultLevelForRoutines,
        spendLimitText: ""
    )

    public init(title: String, brief: String, repeatKind: RoutineRepeatKind, timeOfDay: RoutineTimeOfDay, hourInterval: RoutineHourInterval, autonomyLevel: JobAutonomyLevel, spendLimitText: String) {
        self.title = title
        self.brief = brief
        self.repeatKind = repeatKind
        self.timeOfDay = timeOfDay
        self.hourInterval = hourInterval
        self.autonomyLevel = autonomyLevel
        self.spendLimitText = spendLimitText
    }

    // The draft for editing a routine: its definition as it is now, the spend limit
    // written the way the user's locale writes numbers.
    public init(editing routineRecord: RoutineRecord, locale: Locale) {
        var draft = Self.newRoutine
        draft.title = routineRecord.title
        draft.brief = routineRecord.brief
        switch routineRecord.schedule {
        case .daily(let timeOfDay):
            draft.repeatKind = .daily
            draft.timeOfDay = timeOfDay
        case .weekdays(let timeOfDay):
            draft.repeatKind = .weekdays
            draft.timeOfDay = timeOfDay
        case .everyHours(let hourInterval):
            draft.repeatKind = .everyHours
            draft.hourInterval = hourInterval
        }
        draft.autonomyLevel = routineRecord.autonomyLevel
        draft.spendLimitText = routineRecord.spendLimitPerTurnUSD.map { Self.spendLimitText(of: $0, locale: locale) } ?? ""
        self = draft
    }

    // The schedule the chosen repeat kind makes.
    public var schedule: RoutineSchedule {
        switch repeatKind {
        case .daily:
            return .daily(at: timeOfDay)
        case .weekdays:
            return .weekdays(at: timeOfDay)
        case .everyHours:
            return .everyHours(hourInterval)
        }
    }

    // The routine's definition, or the first problem with the draft. The title and brief
    // are trimmed; an empty spend limit means none.
    public func validated(locale: Locale) -> Result<ValidatedRoutineDraft, RoutineDraftProblem> {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            return .failure(.titleMissing)
        }
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBrief.isEmpty else {
            return .failure(.briefMissing)
        }
        let spendLimitPerTurnUSD: JobSpendLimit?
        switch Self.spendLimit(fromText: spendLimitText, locale: locale) {
        case .success(let parsedSpendLimit):
            spendLimitPerTurnUSD = parsedSpendLimit
        case .failure(let spendLimitProblem):
            return .failure(spendLimitProblem)
        }
        return .success(ValidatedRoutineDraft(title: trimmedTitle, brief: trimmedBrief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: spendLimitPerTurnUSD))
    }

    // Reads a typed limit as a number in the user's locale ("2.50", "2,50"); empty or
    // whitespace means no limit. Anything that isn't a number in that locale, or
    // isn't more than zero (`JobSpendLimit`'s rule), is a problem, never guessed at.
    static func spendLimit(fromText typedSpendLimitText: String, locale: Locale) -> Result<JobSpendLimit?, RoutineDraftProblem> {
        let trimmedSpendLimitText = typedSpendLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSpendLimitText.isEmpty {
            return .success(nil)
        }
        // NumberFormatter rather than `Decimal.FormatStyle`'s parser: that one reads a
        // number off the front and ignores the rest even when not lenient ("2.5x" read as
        // 2.5, measured), and a limit must never be a guess at what was typed.
        let wholeTextNumberFormatter = NumberFormatter()
        wholeTextNumberFormatter.locale = locale
        wholeTextNumberFormatter.numberStyle = .decimal
        wholeTextNumberFormatter.generatesDecimalNumbers = true
        wholeTextNumberFormatter.isLenient = false
        guard let parsedAmount = (wholeTextNumberFormatter.number(from: trimmedSpendLimitText) as? NSDecimalNumber)?.decimalValue else {
            return .failure(.spendLimitUnreadable)
        }
        guard let spendLimit = JobSpendLimit(maximumUSD: parsedAmount) else {
            return .failure(.spendLimitNotMoreThanZero)
        }
        return .success(spendLimit)
    }

    // A limit as the user's locale writes a number, read back by `spendLimit(fromText:)`.
    static func spendLimitText(of spendLimit: JobSpendLimit, locale: Locale) -> String {
        spendLimit.maximumUSD.formatted(Decimal.FormatStyle(locale: locale).grouping(.never))
    }
}

// A draft that passed `RoutineDraft.validated`: the definition a routine is created or
// edited with.
public struct ValidatedRoutineDraft: Hashable, Sendable {
    public let title: String
    public let brief: String
    public let schedule: RoutineSchedule
    public let autonomyLevel: JobAutonomyLevel
    public let spendLimitPerTurnUSD: JobSpendLimit?

    // A routine made in the editor runs on its schedule at once: the user wrote and saved
    // it, which is the review a chat-made routine's Turn on stands for.
    public var creationChange: RoutineChange {
        .create(title: title, brief: brief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: spendLimitPerTurnUSD, activation: .enabled)
    }

    public func editChange(of routineID: RoutineID) -> RoutineChange {
        .edit(routineID, title: title, brief: brief, schedule: schedule, autonomyLevel: autonomyLevel, spendLimitPerTurnUSD: spendLimitPerTurnUSD)
    }
}

// Why the editor can't save the draft yet, as the line it shows.
public enum RoutineDraftProblem: Error, Hashable, Sendable, CustomStringConvertible {
    case titleMissing
    case briefMissing
    case spendLimitUnreadable
    case spendLimitNotMoreThanZero

    public var description: String {
        switch self {
        case .titleMissing:
            return "Give it a title."
        case .briefMissing:
            return "Say what it should do."
        case .spendLimitUnreadable:
            return "The limit must be a number of dollars."
        case .spendLimitNotMoreThanZero:
            return "The limit must be more than zero."
        }
    }
}

extension RoutineHourInterval {
    // For constants only, whose values are known to be allowed.
    init(uncheckedHours hours: Int) {
        guard let hourInterval = RoutineHourInterval(hours: hours) else {
            preconditionFailure("Every \(hours) hours isn't an allowed interval")
        }
        self = hourInterval
    }
}
