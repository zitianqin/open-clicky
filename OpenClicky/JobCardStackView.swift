//
//  JobCardStackView.swift
//  OpenClicky
//
//  The stack of background-job cards in the top-right corner of the menu-bar
//  screen: what each job is doing, the approval it waits on, its result, and
//  the buttons for it. The package's `JobCardPresentation` decides the state
//  line, the buttons and the order; this only lays them out.
//

import AppKit
import OpenClickyCore
import SwiftUI

/// What the stack's buttons do. Closures, so the view doesn't depend on who
/// runs the jobs.
struct JobCardStackActions {
    let perform: (JobCardAction, JobID) -> Void
    let revealOutputFile: (_ reportedPath: String, JobID) -> Void
    /// "Show k more" expands the stack to every card that isn't dismissed;
    /// "Show fewer" collapses it again.
    let setCardStackExpanded: (Bool) -> Void
}

/// The cards, as given: it reads no model, so any surface can host it.
struct JobCardStackView: View {
    let visibleCards: [JobCardContent]
    /// Cards past the collapsed stack, for the "Show k more" row.
    let hiddenCardCount: Int
    let isCardStackExpanded: Bool
    let actions: JobCardStackActions

    /// The menu panel's width, which fits an awaiting-approval card's four buttons
    /// (Allow once, Deny, Cancel job, Dismiss) on one line.
    static let cardWidth: CGFloat = 320
    /// Room between cards: they read as separate, without the stack growing much.
    private static let spacingBetweenCards: CGFloat = 8
    /// Short enough not to hold up a card the user is waiting on.
    private static let cardInsertionAnimation = Animation.easeOut(duration: 0.2)

    @Environment(\.accessibilityReduceMotion) private var isReduceMotionEnabled

    var body: some View {
        VStack(alignment: .trailing, spacing: Self.spacingBetweenCards) {
            ForEach(visibleCards) { jobCardContent in
                JobCardView(jobCardContent: jobCardContent, actions: actions)
                    // Reduce Motion keeps the fade and drops the slide.
                    .transition(isReduceMotionEnabled ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
            if hiddenCardCount > 0 {
                stackSizeRow(title: "Show \(hiddenCardCount) more", accessibilityLabel: hiddenCardCount == 1 ? "Show 1 more job" : "Show \(hiddenCardCount) more jobs") {
                    actions.setCardStackExpanded(true)
                }
            } else if isCardStackExpanded, visibleCards.count > JobCardPresentation.maximumVisibleCardCount {
                stackSizeRow(title: "Show fewer", accessibilityLabel: "Show fewer jobs") {
                    actions.setCardStackExpanded(false)
                }
            }
        }
        .animation(Self.cardInsertionAnimation, value: visibleCards.map(\.id))
    }

    private func stackSizeRow(title: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        JobCardTextButton(title: title, accessibilityLabel: accessibilityLabel, action: action)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(DS.Colors.background))
    }
}

/// One job's card.
struct JobCardView: View {
    let jobCardContent: JobCardContent
    let actions: JobCardStackActions

    /// Where long text stops growing the card and scrolls: about ten lines.
    static let maximumScrollingTextHeight: CGFloat = 140

    @State private var isBriefExpanded = false
    @State private var isDetailsExpanded = false
    @State private var isRefusalsExpanded = false
    /// Resume on a job that was interrupted while its agent was starting
    /// first shows a warning and "Resume anyway".
    @State private var isResumeWarningShown = false

    private var presentation: JobCardPresentation { jobCardContent.presentation }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            briefDisclosure

            if let followUpMessage = presentation.followUpMessage {
                JobCardCappedScrollView {
                    Text("Follow-up: \(followUpMessage)")
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textSecondary)
                        .textSelection(.enabled)
                }
            }

            statusContent

            if let refusals = presentation.refusals {
                refusalsDisclosure(refusals: refusals)
            }

            // Connectors the latest turn ran without: worth noticing, so in the warning
            // colour, and selectable so a name or reason can be copied into Settings.
            ForEach(presentation.connectorNoticeLines, id: \.self) { connectorNoticeLine in
                Text(connectorNoticeLine)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warning)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(turnNoteLines, id: \.self) { turnNoteLine in
                Text(turnNoteLine)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let actionFailureLine = jobCardContent.actionFailureLine {
                Text(actionFailureLine)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isResumeWarningShown {
                Text("OpenClicky stopped while this job was starting; another copy may still be working.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            buttonRow
        }
        .shelfCardChrome(borderColor: isNeedingUser ? DS.Colors.warning : DS.Colors.borderSubtle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(presentation.title), \(presentation.stateLine)")
        // Escape on a focused card dismisses it (every state offers Dismiss).
        // Never an approval: those take a click.
        .onExitCommand {
            actions.perform(.dismiss, presentation.jobID)
        }
    }

    private var isNeedingUser: Bool {
        if case .awaitingApproval = presentation.status { return true }
        return false
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(presentation.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(DS.Colors.textPrimary)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Text(presentation.lifecycleStateChangedAt, style: .relative)
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
                .lineLimit(1)
        }
    }

    private var briefDisclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            JobCardTextButton(
                title: isBriefExpanded ? "Hide brief" : "Brief",
                accessibilityLabel: isBriefExpanded ? "Hide the brief" : "Show the brief"
            ) {
                isBriefExpanded.toggle()
            }
            if isBriefExpanded {
                JobCardCappedScrollView {
                    Text(presentation.brief)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textSecondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - State

    @ViewBuilder
    private var statusContent: some View {
        Text(presentation.stateLine)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(isNeedingUser ? DS.Colors.warning : DS.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)

        switch presentation.status {
        case .working:
            if let planProgress = presentation.planProgress {
                JobPlanProgressView(planProgress: planProgress)
            }
            if let activityLine = jobCardContent.activityLine {
                Text(activityLine)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(2)
            }
            if let usage = presentation.usage {
                Text("\((usage.inputTokens + usage.outputTokens).formatted()) tokens")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
            }
        case .awaitingApproval(let firstPendingRequest, let pendingRequestCount):
            JobApprovalRequestView(approvalRequest: firstPendingRequest, pendingRequestCount: pendingRequestCount)
            if let activityLine = jobCardContent.activityLine {
                Text(activityLine)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .lineLimit(2)
            }
        case .done(let finalMessage):
            if let finalMessage {
                Text(finalMessage.spokenSummary)
                    .font(.system(size: 12))
                    .foregroundColor(DS.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if presentation.actions.contains(.showDetails) {
                detailsDisclosure(finalMessage: finalMessage)
            }
        case .waitingToStart, .stopping, .failed, .interrupted, .cancelled:
            EmptyView()
        }
    }

    private var turnNoteLines: [String] {
        var turnNoteLines: [String] = []
        if !jobCardContent.turnNotes.unavailableToolNames.isEmpty {
            turnNoteLines.append("Unavailable: \(jobCardContent.turnNotes.unavailableToolNames.joined(separator: ", "))")
        }
        return turnNoteLines
    }

    // MARK: - Buttons

    private var buttonRow: some View {
        HStack(spacing: 6) {
            ForEach(presentation.actions, id: \.self) { jobCardAction in
                button(for: jobCardAction)
            }
        }
    }

    @ViewBuilder
    private func button(for jobCardAction: JobCardAction) -> some View {
        let jobID = presentation.jobID
        let jobTitle = presentation.title
        switch jobCardAction {
        case .allowOnce:
            // Approvals are pointer or VoiceOver only: out of the keyboard
            // loop, with no default button, so a stray Return or Space can't
            // allow anything.
            JobCardButton(title: "Allow once", accessibilityLabel: "Allow once: \(approvalDisplayName)", isProminent: true) {
                guard !Self.isLaterClickOfAMultipleClick() else { return }
                actions.perform(jobCardAction, jobID)
            }
            .focusable(false)
        case .deny:
            JobCardButton(title: "Deny", accessibilityLabel: "Deny: \(approvalDisplayName)") {
                guard !Self.isLaterClickOfAMultipleClick() else { return }
                actions.perform(jobCardAction, jobID)
            }
            .focusable(false)
        case .cancel:
            JobCardButton(title: isNeedingUser ? "Cancel job" : "Cancel", accessibilityLabel: "Cancel \(jobTitle)") {
                actions.perform(jobCardAction, jobID)
            }
        case .forceStop:
            JobCardButton(title: "Force stop", accessibilityLabel: "Force stop \(jobTitle)") {
                actions.perform(jobCardAction, jobID)
            }
        case .showDetails:
            // A disclosure under the summary (`detailsDisclosure`), not a button.
            EmptyView()
        case .openFolder:
            JobCardButton(title: "Open folder", accessibilityLabel: "Open the folder of \(jobTitle)") {
                actions.perform(jobCardAction, jobID)
            }
        case .resume:
            JobCardButton(title: "Resume", accessibilityLabel: "Resume \(jobTitle)", isProminent: true) {
                actions.perform(jobCardAction, jobID)
            }
        case .resumeAfterConfirming:
            if isResumeWarningShown {
                JobCardButton(title: "Resume anyway", accessibilityLabel: "Resume \(jobTitle) anyway", isProminent: true) {
                    isResumeWarningShown = false
                    actions.perform(jobCardAction, jobID)
                }
            } else {
                JobCardButton(title: "Resume", accessibilityLabel: "Resume \(jobTitle)", isProminent: true) {
                    isResumeWarningShown = true
                }
            }
        case .dismiss:
            JobCardButton(title: "Dismiss", accessibilityLabel: "Dismiss \(jobTitle)") {
                actions.perform(jobCardAction, jobID)
            }
        }
    }

    private var approvalDisplayName: String {
        if case .awaitingApproval(let firstPendingRequest, _) = presentation.status {
            return JobApprovalCardText(approvalRequest: firstPendingRequest).displayName
        }
        return ""
    }

    /// Whether the click that pressed a button is the second (or later) of a
    /// double-click. The first click can press a button that then goes away
    /// (Allow once answers a request, and the card shows the next one in its
    /// place), so the second would answer a request the user never saw. Read
    /// from the event itself; VoiceOver and other non-mouse presses count as
    /// single, and `clickCount` is only read from mouse events (it raises on
    /// others).
    private static func isLaterClickOfAMultipleClick() -> Bool {
        guard let currentEvent = NSApp.currentEvent else { return false }
        switch currentEvent.type {
        case .leftMouseDown, .leftMouseUp:
            return currentEvent.clickCount > 1
        default:
            return false
        }
    }

    // MARK: - Details

    /// A finished job's details and the files it reported, each revealed in
    /// Finder (never opened). Inside the card, so it follows the card panel's
    /// screen-recordings setting (a popover is a window of its own).
    private func detailsDisclosure(finalMessage: JobFinalMessage?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            JobCardTextButton(
                title: isDetailsExpanded ? "Hide details" : "Details",
                accessibilityLabel: isDetailsExpanded ? "Hide the details of \(presentation.title)" : "Show the details of \(presentation.title)"
            ) {
                isDetailsExpanded.toggle()
            }
            if isDetailsExpanded {
                JobCardCappedScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let finalMessage {
                            Text(finalMessage.details)
                                .font(.system(size: 11))
                                .foregroundColor(DS.Colors.textSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            ForEach(finalMessage.outputFiles, id: \.self) { reportedPath in
                                outputFileRow(reportedPath: reportedPath)
                            }
                        } else {
                            Text("This job's result wasn't saved.")
                                .font(.system(size: 11))
                                .foregroundColor(DS.Colors.textSecondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Refusals

    /// What the latest turn was refused (outside the job folder, denied by
    /// the user, or a stray request denied unasked under "Deny and carry on",
    /// whose jobs have no web tools at all), in any state:
    /// the count, then each action and its target, escaped by the package so
    /// a hidden character can't fake a host or path. Its own disclosure
    /// rather than inside Details, since a failed, stopped or running card
    /// has no Details.
    private func refusalsDisclosure(refusals: JobCardRefusals) -> some View {
        let refusedActionCountText = refusals.refusedActionCount == 1 ? "1 action" : "\(refusals.refusedActionCount) actions"
        return VStack(alignment: .leading, spacing: 4) {
            JobCardTextButton(
                title: isRefusalsExpanded ? "Hide refused" : "Refused \(refusals.refusedActionCount)",
                accessibilityLabel: isRefusalsExpanded
                    ? "Hide the refused actions of \(presentation.title)"
                    : "Show the \(refusedActionCountText) refused for \(presentation.title)"
            ) {
                isRefusalsExpanded.toggle()
            }
            if isRefusalsExpanded {
                JobCardCappedScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(refusals.refusedActionTexts.enumerated()), id: \.offset) { _, refusedActionText in
                            refusedActionRow(refusedActionText: refusedActionText)
                        }
                        if refusals.hiddenRefusedActionCount > 0 {
                            Text("and \(refusals.hiddenRefusedActionCount) more")
                                .font(.system(size: 10))
                                .foregroundColor(DS.Colors.textTertiary)
                        }
                    }
                }
            }
        }
    }

    private func refusedActionRow(refusedActionText: JobRefusedActionCardText) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(refusedActionText.toolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
            ForEach(Array(refusedActionText.targetLines.enumerated()), id: \.offset) { _, targetLine in
                Text(targetLine)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(DS.Colors.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func outputFileRow(reportedPath: String) -> some View {
        HStack(spacing: 6) {
            Text(reportedPath)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(DS.Colors.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            JobCardButton(title: "Show in Finder", accessibilityLabel: "Show \(reportedPath) in Finder") {
                actions.revealOutputFile(reportedPath, presentation.jobID)
            }
        }
    }
}

/// Text that can be long (the brief, a follow-up, an approval's target and
/// raw input, a result's details) scrolls past `maximumHeight` instead of
/// growing the card, so one card can't push the others off screen.
private struct JobCardCappedScrollView<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: JobCardView.maximumScrollingTextHeight)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A working job's plan: one line per step with its status glyph, "+k" for
/// the steps past the visible ones, and "n of m" with the current step.
private struct JobPlanProgressView: View {
    let planProgress: JobCardPlanProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let currentStep = planProgress.currentStep {
                Text("\(planProgress.completedStepCount + 1) of \(planProgress.totalStepCount): \(currentStep.text)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                    .lineLimit(2)
            }
            ForEach(Array(planProgress.visibleSteps.enumerated()), id: \.offset) { _, planStep in
                Label {
                    Text(planStep.text)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: Self.statusSymbolName(for: planStep.status))
                }
                .font(.system(size: 10))
                .foregroundColor(planStep.status == .completed ? DS.Colors.textTertiary : DS.Colors.textSecondary)
                .accessibilityLabel("\(planStep.text), \(Self.statusSpokenName(for: planStep.status))")
            }
            if planProgress.hiddenStepCount > 0 {
                Text("+\(planProgress.hiddenStepCount)")
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .accessibilityLabel("\(planProgress.hiddenStepCount) more steps")
            }
        }
    }

    private static func statusSymbolName(for planStepStatus: JobPlanStep.Status) -> String {
        switch planStepStatus {
        case .pending: return "circle"
        case .inProgress: return "circle.lefthalf.filled"
        case .completed: return "checkmark.circle.fill"
        }
    }

    private static func statusSpokenName(for planStepStatus: JobPlanStep.Status) -> String {
        switch planStepStatus {
        case .pending: return "waiting"
        case .inProgress: return "in progress"
        case .completed: return "done"
        }
    }
}

/// The first pending approval in full: the tool, what it's about to do, the
/// target (command and folder, every path, or the host and the whole
/// address) and the raw input exactly as the CLI sent it, with hidden
/// characters shown (`JobApprovalCardText`).
private struct JobApprovalRequestView: View {
    let approvalRequest: JobApprovalRequest
    let pendingRequestCount: Int

    var body: some View {
        let approvalCardText = JobApprovalCardText(approvalRequest: approvalRequest)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(approvalCardText.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DS.Colors.textPrimary)
                Spacer()
                if pendingRequestCount > 1 {
                    Text("1 of \(pendingRequestCount)")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }
            // `.mcp.json`, `.claude/…` and `.git/config` can make later runs start servers,
            // hooks or commands, so such a write says so before its details.
            if let toolConfigurationWriteNotice = approvalCardText.toolConfigurationWriteNotice {
                Text(toolConfigurationWriteNotice)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !approvalCardText.inputSummary.isEmpty {
                Text(approvalCardText.inputSummary)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !approvalCardText.targetLines.isEmpty {
                JobCardCappedScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(approvalCardText.targetLines.enumerated()), id: \.offset) { _, targetLine in
                            Text(targetLine)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(DS.Colors.textPrimary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            JobCardCappedScrollView {
                Text(approvalCardText.rawInputText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(DS.Colors.textTertiary)
                    .textSelection(.enabled)
            }
        }
    }
}

extension View {
    /// A shelf card's padding, width, background and border: the job cards
    /// and the meeting heads-up cards look alike.
    func shelfCardChrome(borderColor: Color = DS.Colors.borderSubtle) -> some View {
        padding(12)
            .frame(width: JobCardStackView.cardWidth, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                    .fill(DS.Colors.background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
    }
}

/// A card button: a rounded label that brightens under the pointer.
/// Prominent ones (Allow once, Resume) are filled with the accent.
struct JobCardButton: View {
    let title: String
    let accessibilityLabel: String
    var isProminent = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isProminent ? DS.Colors.textOnAccent : (isHovering ? DS.Colors.textPrimary : DS.Colors.textSecondary))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .lineLimit(1)
                .fixedSize()
                .background(
                    Capsule()
                        .fill(isProminent ? DS.Colors.accent.opacity(isHovering ? 0.85 : 1) : (isHovering ? DS.Colors.surfaceSelected : DS.Colors.surfaceHover))
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityLabel(accessibilityLabel)
    }
}

/// A plain text button (the brief and details disclosures, "Show k more"): pointer cursor,
/// underlined under the pointer.
struct JobCardTextButton: View {
    let title: String
    let accessibilityLabel: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isHovering ? DS.Colors.textPrimary : DS.Colors.textSecondary)
                .underline(isHovering)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityLabel(accessibilityLabel)
    }
}
