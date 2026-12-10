import Foundation

// What a job card shows, and which buttons it offers, for one job record. Pure, so the
// card view (and any later surface that hosts the cards) only lays it out.
public struct JobCardPresentation: Hashable, Sendable, Identifiable {
    // Enough for a short plan to show in full; a longer one collapses its tail to "+k"
    // so a card never outgrows the stack. The current step is always shown separately.
    public static let maximumVisiblePlanStepCount = 5
    // The stack shows this many cards, then a "Show k more" row: three cards fit beside a
    // laptop screen's content without covering most of it.
    public static let maximumVisibleCardCount = 3
    // Put before a routine run's title, so its card and Jobs list row say the user didn't
    // just ask for it: it was started by the schedule they set up.
    static let routineRunTitlePrefix = "Routine · "

    public let jobID: JobID
    public let title: String
    // The full brief, for the card's disclosure.
    public let brief: String
    public let status: JobCardStatus
    // A short line for the state, also read by VoiceOver after the title.
    public let stateLine: String
    // In the order the card lays them out.
    public let actions: [JobCardAction]
    // While the job works: its plan. Nil when it has none, or isn't working.
    public let planProgress: JobCardPlanProgress?
    public let usage: JobUsage?
    // The user's follow-up while it waits or runs. A follow-up can be queued by the chat
    // agent alone (its directive names the job), so the card shows what was sent.
    public let followUpMessage: String?
    // What the latest turn was refused, shown in any state so the user sees what the job
    // couldn't do. Nil when nothing was.
    public let refusals: JobCardRefusals?
    // One line per connector the latest turn ran without (removed or switched off, or it
    // didn't start), names shown with hidden characters escaped. Empty when all started.
    public let connectorNoticeLines: [String]
    // When the job last changed state, for a relative time ("2 min ago").
    public let lifecycleStateChangedAt: Date
    public let isDismissed: Bool

    public var id: JobID { jobID }

    public init(jobRecord: JobRecord) {
        jobID = jobRecord.id
        // A run's job carries its routine's title (snapshotted when the run started).
        title = jobRecord.routineRun == nil ? jobRecord.title : Self.routineRunTitlePrefix + jobRecord.title
        brief = jobRecord.brief
        usage = jobRecord.usage
        lifecycleStateChangedAt = jobRecord.updatedAt
        isDismissed = jobRecord.isDismissed
        followUpMessage = Self.followUpMessage(waitingOrRunningIn: jobRecord)
        refusals = JobCardRefusals(turnRefusals: jobRecord.latestTurnRefusals)
        connectorNoticeLines = jobRecord.latestTurnConnectorNotices.map { connectorNotice in
            JobApprovalCardText.showingInvisibleScalars(in: connectorNotice.line)
        }

        let workingActions: [JobCardAction] = [.cancel, .dismiss]
        switch jobRecord.lifecycleState {
        case .queued:
            status = .waitingToStart
            stateLine = "Waiting to start"
            actions = workingActions
            planProgress = nil
        case .starting:
            status = .working
            stateLine = "Starting"
            actions = workingActions
            planProgress = JobCardPlanProgress(planSteps: jobRecord.planSteps)
        case .running:
            status = .working
            stateLine = "Working"
            actions = workingActions
            planProgress = JobCardPlanProgress(planSteps: jobRecord.planSteps)
        case .awaitingApproval(let pendingApprovalRequests):
            // Never empty (`JobLifecycleState.awaitingApproval`); answered one at a time, oldest first.
            let firstPendingRequest = pendingApprovalRequests[0]
            status = .awaitingApproval(firstPendingRequest: firstPendingRequest, pendingRequestCount: pendingApprovalRequests.count)
            stateLine = "Waiting for you"
            actions = [.allowOnce(requestID: firstPendingRequest.requestID), .deny(requestID: firstPendingRequest.requestID), .cancel, .dismiss]
            planProgress = JobCardPlanProgress(planSteps: jobRecord.planSteps)
        case .cancelling(_, let forceStopRequested):
            status = .stopping(forceStopRequested: forceStopRequested)
            stateLine = "Stopping…"
            // Pressing it again signals the process group again.
            actions = [.forceStop, .dismiss]
            planProgress = nil
        case .finished(let outcome):
            planProgress = nil
            switch outcome {
            case .completed:
                status = .done(finalMessage: jobRecord.latestFinalMessage)
                stateLine = "Done"
                actions = [.showDetails, .openFolder, .dismiss]
            case .failed(let failureReason):
                status = .failed(failureReason)
                stateLine = failureReason.description
                // A job that can't resume still has its folder to look at (when it exists).
                actions = failureReason.allowsResume ? [.resume, .dismiss] : [.openFolder, .dismiss]
            case .cancelled:
                status = .cancelled
                stateLine = "Stopped by you"
                actions = [.resume, .dismiss]
            case .interrupted(let interruptionReason):
                let requiresConfirmation = interruptionReason.requiresUserConfirmationBeforeResume
                status = .interrupted(requiresConfirmationBeforeResume: requiresConfirmation)
                stateLine = "Interrupted when OpenClicky quit"
                actions = [requiresConfirmation ? .resumeAfterConfirming : .resume, .dismiss]
            }
        }
    }

    // Every card to stack, most urgent first: awaiting approval, then working (including
    // stopping), then waiting, then finished; newest first within each. Dismissed jobs
    // aren't stacked. An expanded stack shows them all.
    public static func stackedCards(from jobRecords: [JobRecord]) -> [JobCardPresentation] {
        jobRecords
            .filter { !$0.isDismissed }
            .sorted { firstRecord, secondRecord in
                let firstUrgency = stackUrgency(of: firstRecord.lifecycleState)
                let secondUrgency = stackUrgency(of: secondRecord.lifecycleState)
                if firstUrgency != secondUrgency {
                    return firstUrgency < secondUrgency
                }
                return firstRecord.wasChangedMoreRecently(than: secondRecord)
            }
            .map(JobCardPresentation.init(jobRecord:))
    }

    // The collapsed stack: the first `maximumVisibleCardCount` of cards in `stackedCards`
    // order, and how many more there are for the "Show k more" row.
    public static func cardStack(ofStackedCards stackedCards: [JobCardPresentation]) -> (visibleCards: [JobCardPresentation], hiddenCardCount: Int) {
        let visibleCards = Array(stackedCards.prefix(maximumVisibleCardCount))
        return (visibleCards, stackedCards.count - visibleCards.count)
    }

    private static func followUpMessage(waitingOrRunningIn jobRecord: JobRecord) -> String? {
        let waitingOrRunningTurn: JobTurn?
        switch jobRecord.lifecycleState {
        case .queued:
            waitingOrRunningTurn = jobRecord.pendingTurn
        case .starting, .running, .awaitingApproval, .cancelling:
            waitingOrRunningTurn = jobRecord.turnInProgress
        case .finished:
            waitingOrRunningTurn = nil
        }
        guard case .followUp(let message)? = waitingOrRunningTurn else { return nil }
        return message
    }

    // Lower is more urgent.
    private static func stackUrgency(of lifecycleState: JobLifecycleState) -> Int {
        switch lifecycleState {
        case .awaitingApproval:
            return 0
        case .starting, .running, .cancelling:
            return 1
        case .queued:
            return 2
        case .finished:
            return 3
        }
    }
}

// An approval request's text as the card shows it. All of it comes from the job's agent,
// which may be repeating a web page, so every Unicode format (Cf), control (Cc), line
// separator (Zl) and paragraph separator (Zp) scalar is shown as a visible `\u{XXXX}`
// escape: a right-to-left override, a zero-width space or a line break hidden in an
// address could otherwise make the card show another host than the one the request
// reaches.
public struct JobApprovalCardText: Hashable, Sendable {
    // The tool's name as the CLI gave it, e.g. "Fetch".
    public let displayName: String
    // The CLI's one-line description of the request, which may repeat the address.
    public let inputSummary: String
    // One line each: for a command, the command and its folder; for files, each path; for
    // an address, its host (or that it has none the card can read) above the full address.
    public let targetLines: [String]
    // The tool's input as pretty-printed JSON with sorted keys, so the same input always
    // reads the same. Its own line breaks and tabs are kept.
    public let rawInputText: String
    // Set when the request would write a file Claude Code reads as its own configuration
    // in the job folder (`.mcp.json`, anything under `.claude/`, `.git/config`). The CLI
    // asks for these even under acceptEdits, marking them `safetyCheck` (FINDINGS M2 §19),
    // and ignores them under `--restricted`, so Deny is the safe answer; the card says what
    // the write is. The marker is trusted first; the paths are matched too, ignoring case
    // (the Mac's file system does), in case a CLI stops sending it.
    public let toolConfigurationWriteNotice: String?

    static let toolConfigurationWriteNoticeText = "Tool configuration write: this file can change what Claude Code or git runs. Deny unless the job needs it."
    static let toolConfigurationSafetyCheckDecisionReasonType = "safetyCheck"
    static let toolConfigurationFolderName = ".claude"
    static let toolConfigurationFileName = ".mcp.json"
    static let gitConfigurationPathComponents = [".git", "config"]

    // The line breaks and tabs of pretty-printed JSON, which lay it out rather than hide
    // anything; a string's own line breaks and tabs are already escaped by the encoder.
    private static let jsonLayoutScalars: Set<Unicode.Scalar> = ["\n", "\t"]
    // At least four digits, the way Unicode writes code points (U+202E).
    private static let minimumEscapeHexadecimalDigitCount = 4

    public init(approvalRequest: JobApprovalRequest) {
        displayName = Self.showingInvisibleScalars(in: approvalRequest.displayName)
        inputSummary = Self.showingInvisibleScalars(in: approvalRequest.inputSummary)
        targetLines = Self.unescapedTargetLines(for: approvalRequest.target).map { targetLine in
            Self.showingInvisibleScalars(in: targetLine)
        }
        rawInputText = Self.showingInvisibleScalars(in: Self.prettyPrintedJSON(approvalRequest.toolInput), keeping: Self.jsonLayoutScalars)
        let isToolConfigurationWrite = approvalRequest.decisionReasonType == Self.toolConfigurationSafetyCheckDecisionReasonType
            || Self.isToolConfigurationWrite(approvalRequest.target)
        toolConfigurationWriteNotice = isToolConfigurationWrite ? Self.toolConfigurationWriteNoticeText : nil
    }

    // Whether any path is `.mcp.json`, inside a `.claude` folder, or a `.git/config`,
    // ignoring case.
    static func isToolConfigurationWrite(_ approvalTarget: JobApprovalTarget) -> Bool {
        guard case .files(let paths) = approvalTarget else { return false }
        return paths.contains { path in
            let pathComponents = path.lowercased().split(separator: "/").map(String.init)
            return pathComponents.contains(toolConfigurationFolderName)
                || pathComponents.last == toolConfigurationFileName
                || Array(pathComponents.suffix(gitConfigurationPathComponents.count)) == gitConfigurationPathComponents
        }
    }

    // Replaces every format (Cf), control (Cc), line separator (Zl) and paragraph
    // separator (Zp) scalar in `text`, other than those in `keptScalars`, with
    // `\u{XXXX}` (uppercase hex, at least four digits).
    public static func showingInvisibleScalars(in text: String, keeping keptScalars: Set<Unicode.Scalar> = []) -> String {
        var shownText = ""
        for unicodeScalar in text.unicodeScalars {
            let generalCategory = unicodeScalar.properties.generalCategory
            let isHiddenOrLineBreakingScalar = generalCategory == .format
                || generalCategory == .control
                || generalCategory == .lineSeparator
                || generalCategory == .paragraphSeparator
            guard isHiddenOrLineBreakingScalar, !keptScalars.contains(unicodeScalar) else {
                shownText.unicodeScalars.append(unicodeScalar)
                continue
            }
            let hexadecimalValue = String(unicodeScalar.value, radix: 16, uppercase: true)
            let zeroPadding = String(repeating: "0", count: max(0, minimumEscapeHexadecimalDigitCount - hexadecimalValue.count))
            shownText += "\\u{\(zeroPadding)\(hexadecimalValue)}"
        }
        return shownText
    }

    static func unescapedTargetLines(for approvalTarget: JobApprovalTarget) -> [String] {
        switch approvalTarget {
        case .command(let commandLine, let workingDirectoryPath):
            return [commandLine] + (workingDirectoryPath.map { ["in \($0)"] } ?? [])
        case .files(let paths):
            return paths
        case .url(let address):
            return [hostLine(for: address), address]
        case .connectorTool(let connectorName, let toolName):
            return ["Connector: \(connectorName)", "Tool: \(toolName)"]
        case .unspecified:
            return []
        }
    }

    private static func hostLine(for address: String) -> String {
        guard let host = unambiguousHost(of: address) else {
            return "Host: can't be read, check the full address"
        }
        return "Host: \(host)"
    }

    // The host the address reaches, or nil when the card can't be sure of it. Foundation's
    // URL parser and the WHATWG one the CLI's fetch follows disagree on some addresses
    // (measured: `https://evil.com\@apple.com` is apple.com to Foundation and evil.com to
    // Node; `https:evil.com` has no host for Foundation), so a host is only named when the
    // address has none of what they read differently: a backslash, a scheme without `//`,
    // a user or password part, a scheme and host Foundation had to percent-encode, a percent
    // sign in the scheme and host (WHATWG decodes it and then folds fullwidth and other
    // look-alike characters to ASCII, so `%EF%BC%90%EF%BD%98%EF%BC%97%EF%BD%86.%EF%BC%91`
    // reaches 127.0.0.1; a real host is never percent-encoded), or an IPv4 address written
    // other than as four decimal numbers (`0x7f.1` and `2130706433` reach 127.0.0.1). Only
    // the scheme and host are compared, so a path with accented letters still names its
    // host. Lowercased the way the fetch reaches it, so `paypaI.com` shows as `paypai.com`.
    static func unambiguousHost(of address: String) -> String? {
        guard !address.contains("\\"),
              let schemeSeparatorRange = address.range(of: "://")
        else { return nil }
        let addressAfterScheme = address[schemeSeparatorRange.upperBound...]
        let authorityEndIndex = addressAfterScheme.firstIndex(where: { "/?#".contains($0) }) ?? addressAfterScheme.endIndex
        let schemeAndAuthority = String(address[..<authorityEndIndex])
        guard !schemeAndAuthority.contains("%"),
              let parsedSchemeAndAuthority = URL(string: schemeAndAuthority),
              parsedSchemeAndAuthority.absoluteString == schemeAndAuthority,
              parsedSchemeAndAuthority.scheme?.count == address.distance(from: address.startIndex, to: schemeSeparatorRange.lowerBound),
              parsedSchemeAndAuthority.user(percentEncoded: true) == nil,
              parsedSchemeAndAuthority.password(percentEncoded: true) == nil,
              let host = parsedSchemeAndAuthority.host(percentEncoded: true)?.lowercased(),
              !host.isEmpty,
              !isIPv4AddressWrittenUnusually(host)
        else { return nil }
        return host
    }

    // WHATWG reads a host whose last label is a number (decimal, or hexadecimal after
    // `0x`) as an IPv4 address in any of several short forms; only the usual four decimal
    // numbers, each 0 to 255 without a leading zero, read the same everywhere.
    private static func isIPv4AddressWrittenUnusually(_ host: String) -> Bool {
        let hostWithoutTrailingDot = host.hasSuffix(".") ? String(host.dropLast()) : host
        let labels = hostWithoutTrailingDot.split(separator: ".", omittingEmptySubsequences: false)
        guard let lastLabel = labels.last, isNumericIPv4Label(lastLabel) else { return false }
        let isUsualFourDecimalNumbers = labels.count == 4 && labels.allSatisfy { label in
            guard !label.isEmpty, label.allSatisfy(\.isASCII), label.allSatisfy(\.isNumber),
                  let labelValue = Int(label), labelValue <= 255
            else { return false }
            return label == "0" || !label.hasPrefix("0")
        }
        return !isUsualFourDecimalNumbers
    }

    // Whether WHATWG would read this label, as a host's last, as a number. Shared with
    // `BrowserSitePolicy`, which refuses any such host as an IP address.
    static func isNumericIPv4Label(_ label: Substring) -> Bool {
        guard !label.isEmpty else { return false }
        if label.hasPrefix("0x") {
            return label.dropFirst(2).allSatisfy(\.isHexDigit)
        }
        return label.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func prettyPrintedJSON(_ toolInput: JobJSONValue) -> String {
        let rawInputEncoder = JSONEncoder()
        rawInputEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try rawInputEncoder.encode(toolInput), as: UTF8.self)
        } catch {
            return "Couldn't show the input: \(error.localizedDescription)"
        }
    }
}

// A card's "Refused" section: how many actions the latest turn was refused, and each kept
// one as the card shows it.
public struct JobCardRefusals: Hashable, Sendable {
    public let refusedActionCount: Int
    public let refusedActionTexts: [JobRefusedActionCardText]
    // Refused past the kept ones (`JobTurnRefusals.maximumKeptRefusedActionCount`).
    public let hiddenRefusedActionCount: Int

    // Nil when the turn was refused nothing.
    init?(turnRefusals: JobTurnRefusals) {
        guard turnRefusals.refusedActionCount > 0 else { return nil }
        refusedActionCount = turnRefusals.refusedActionCount
        refusedActionTexts = turnRefusals.keptRefusedActions.map(JobRefusedActionCardText.init(refusedAction:))
        hiddenRefusedActionCount = turnRefusals.hiddenRefusedActionCount
    }
}

// A refused action's text as the card shows it, escaped like an approval request's
// (`JobApprovalCardText`): the target came from the agent, which may be repeating a web
// page, so hidden characters can't make it read as another host or path.
public struct JobRefusedActionCardText: Hashable, Sendable {
    public let toolName: String
    // For an address, its host (or that it has none the card can read) above the full
    // address; for files, each path; for a command, the command. Empty when the CLI names
    // no target (WebSearch).
    public let targetLines: [String]

    public init(refusedAction: JobRefusedAction) {
        toolName = JobApprovalCardText.showingInvisibleScalars(in: refusedAction.toolName)
        targetLines = JobApprovalCardText.unescapedTargetLines(for: refusedAction.target).map { targetLine in
            JobApprovalCardText.showingInvisibleScalars(in: targetLine)
        }
    }
}

public enum JobCardStatus: Hashable, Sendable {
    case waitingToStart
    case working
    // The card shows the first request in full, and "1 of n" when several wait.
    case awaitingApproval(firstPendingRequest: JobApprovalRequest, pendingRequestCount: Int)
    case stopping(forceStopRequested: Bool)
    // Nil only if the record lost its final message.
    case done(finalMessage: JobFinalMessage?)
    case failed(JobFailureReason)
    case interrupted(requiresConfirmationBeforeResume: Bool)
    case cancelled
}

public enum JobCardAction: Hashable, Sendable {
    case cancel
    // Click-only (no keyboard default), so a stray Return can't allow anything.
    case allowOnce(requestID: String)
    case deny(requestID: String)
    case forceStop
    // The final message's details and output files.
    case showDetails
    case openFolder
    case resume
    // Resume, after the card warns that another copy of the agent may still be working
    // on the job's session and the user confirms.
    case resumeAfterConfirming
    case dismiss
}

// A working job's plan as the card shows it.
public struct JobCardPlanProgress: Hashable, Sendable {
    // The first `JobCardPresentation.maximumVisiblePlanStepCount` steps.
    public let visibleSteps: [JobPlanStep]
    // Steps after those, shown as "+k".
    public let hiddenStepCount: Int
    public let completedStepCount: Int
    public let totalStepCount: Int
    // The step in progress, else the next one waiting; nil when every step is done.
    public let currentStep: JobPlanStep?

    // Nil for a job with no plan.
    init?(planSteps: [JobPlanStep]) {
        guard !planSteps.isEmpty else { return nil }
        visibleSteps = Array(planSteps.prefix(JobCardPresentation.maximumVisiblePlanStepCount))
        hiddenStepCount = planSteps.count - visibleSteps.count
        completedStepCount = planSteps.filter { $0.status == .completed }.count
        totalStepCount = planSteps.count
        currentStep = planSteps.first { $0.status == .inProgress } ?? planSteps.first { $0.status == .pending }
    }
}
