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

    // A blank routine's time until the user picks one: the hour most working days are
    // under way, a starting point the picker moves from.
    static let defaultTimeOfDayForNewRoutine = RoutineTimeOfDay(uncheckedHour: 9, minute: 0)

    // The limit is in dollars, so cents are the finest amount that means anything; more
    // decimal places are refused rather than rounded, so what's saved is what was typed.
    static let maximumSpendLimitFractionDigits = 2

    // A new routine's draft: empty title and brief, daily at the morning briefing's time,
    // the routines' default level, no spend limit.
    public static let newRoutine = RoutineDraft(
        title: "",
        brief: "",
        repeatKind: .daily,
        timeOfDay: defaultTimeOfDayForNewRoutine,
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

    // Reads a typed limit as plain digits with at most one of the locale's decimal
    // separators ("2.50", "2,50"); empty or whitespace means no limit. Anything else
    // (letters, grouping, a sign, two separators) is a problem, never guessed at, and so
    // is an amount that isn't more than zero (`JobSpendLimit`'s rule) or has more decimal
    // places than cents. Exact: the digits go straight into a `Decimal`, never through a
    // `Double` (NumberFormatter reads "99,99" as 99.98999999999999, measured), and
    // `Decimal.FormatStyle`'s parser is out too, since it reads "2.5x" as 2.5 (measured).
    static func spendLimit(fromText typedSpendLimitText: String, locale: Locale) -> Result<JobSpendLimit?, RoutineDraftProblem> {
        let trimmedSpendLimitText = typedSpendLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSpendLimitText.isEmpty {
            return .success(nil)
        }
        guard let parsedAmount = exactAmount(ofPlainDecimalText: trimmedSpendLimitText, decimalSeparator: decimalSeparator(of: locale)) else {
            return .failure(.spendLimitUnreadable)
        }
        guard let spendLimit = JobSpendLimit(maximumUSD: parsedAmount) else {
            return .failure(.spendLimitNotMoreThanZero)
        }
        guard fractionDigitCount(of: parsedAmount) <= maximumSpendLimitFractionDigits else {
            return .failure(.spendLimitFinerThanCents)
        }
        return .success(spendLimit)
    }

    // "12", "12.5" or ".5" (with `decimalSeparator` for "."), read exactly; nil for
    // anything else: no sign, grouping, exponent, letters, non-ASCII digits, or a
    // separator with nothing after it.
    private static func exactAmount(ofPlainDecimalText plainDecimalText: String, decimalSeparator: String) -> Decimal? {
        let separatedParts = plainDecimalText.split(separator: decimalSeparator, maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let wholeDigits = separatedParts[0]
        let fractionDigits = separatedParts.count == 2 ? separatedParts[1] : nil
        let isAsciiDigitsOnly = { (digits: String) in digits.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } }
        guard isAsciiDigitsOnly(wholeDigits) else { return nil }
        if let fractionDigits {
            guard !fractionDigits.isEmpty, isAsciiDigitsOnly(fractionDigits) else { return nil }
        } else if wholeDigits.isEmpty {
            return nil
        }
        let canonicalText = (wholeDigits.isEmpty ? "0" : wholeDigits) + "." + (fractionDigits ?? "0")
        return Decimal(string: canonicalText, locale: Locale(identifier: "en_US_POSIX"))
    }

    // The locale's decimal separator, "." if it has none.
    private static func decimalSeparator(of locale: Locale) -> String {
        locale.decimalSeparator ?? "."
    }

    // How many decimal places the amount needs (2.50 needs one): the fewest powers of ten
    // that make it whole. Counted rather than read off `exponent`, which a `Decimal` need
    // not keep free of trailing zeros. `Decimal` holds at most 38 digits, so the count
    // stops there.
    static func fractionDigitCount(of amount: Decimal) -> Int {
        var scaledAmount = amount
        for fractionDigitCount in 0..<maximumDecimalDigitCount {
            if isWholeNumber(scaledAmount) {
                return fractionDigitCount
            }
            scaledAmount *= 10
        }
        return maximumDecimalDigitCount
    }

    private static let maximumDecimalDigitCount = 38

    private static func isWholeNumber(_ amount: Decimal) -> Bool {
        var amountToRound = amount
        var roundedAmount = Decimal()
        NSDecimalRound(&roundedAmount, &amountToRound, 0, .plain)
        return roundedAmount == amount
    }

    // A limit written the way `spendLimit(fromText:)` reads it back exactly: every
    // decimal place it has (`Decimal`'s description: plain digits, ".", never rounded or
    // grouped), with the locale's decimal separator. So one saved with more places than
    // cents (a hand-edited file) shows them all, and the editor refuses it rather than
    // saving a rounded limit.
    static func spendLimitText(of spendLimit: JobSpendLimit, locale: Locale) -> String {
        spendLimit.maximumUSD.description.replacingOccurrences(of: ".", with: decimalSeparator(of: locale))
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
    case spendLimitFinerThanCents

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
        case .spendLimitFinerThanCents:
            return "Use whole cents for the limit."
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
