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
    /// "+k more": opens the menu-bar panel, whose Jobs list has every job.
    let showAllJobs: () -> Void
}

struct JobCardStackView: View {
    @ObservedObject var jobsModel: JobsModel
    let actions: JobCardStackActions

    /// The menu panel's width, which fits a needs-you card's four buttons
    /// (Allow once, Deny, Cancel job, Dismiss) on one line.
    static let cardWidth: CGFloat = 320
    /// Room between cards: they read as separate, without the stack growing much.
    private static let spacingBetweenCards: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var isReduceMotionEnabled

    var body: some View {
        let (visibleCards, hiddenCardCount) = jobsModel.cardStack
        VStack(alignment: .trailing, spacing: Self.spacingBetweenCards) {
            ForEach(visibleCards) { jobCardContent in
                JobCardView(jobCardContent: jobCardContent, actions: actions)
                    .transition(isReduceMotionEnabled ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
            if hiddenCardCount > 0 {
                JobCardTextButton(title: "+\(hiddenCardCount) more", accessibilityLabel: "Show all \(visibleCards.count + hiddenCardCount) jobs") {
                    actions.showAllJobs()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Capsule().fill(DS.Colors.background))
            }
        }
        .animation(isReduceMotionEnabled ? nil : .easeOut(duration: 0.2), value: visibleCards.map(\.id))
    }
}

/// One job's card.
private struct JobCardView: View {
    let jobCardContent: JobCardContent
    let actions: JobCardStackActions

    /// The brief and an approval's raw input scroll past this, so one long
    /// card can't push the others off screen.
    private static let maximumScrollingTextHeight: CGFloat = 140

    @State private var isBriefExpanded = false
    @State private var isDetailsPopoverShown = false
    /// Resume on a job that was interrupted while its agent was starting
    /// first shows a warning and "Resume anyway".
    @State private var isResumeWarningShown = false

    private var presentation: JobCardPresentation { jobCardContent.presentation }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            briefDisclosure

            if let followUpMessage = presentation.followUpMessage {
                Text("Follow-up: \(followUpMessage)")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            statusContent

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
        .padding(12)
        .frame(width: JobCardStackView.cardWidth, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .fill(DS.Colors.background)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                .stroke(isNeedingUser ? DS.Colors.warning : DS.Colors.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(presentation.title), \(presentation.stateLine)")
    }

    private var isNeedingUser: Bool {
        if case .needsYou = presentation.status { return true }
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
                ScrollView {
                    Text(presentation.brief)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: Self.maximumScrollingTextHeight)
                .fixedSize(horizontal: false, vertical: true)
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
        case .needsYou(let firstPendingRequest, let pendingRequestCount):
            JobApprovalRequestView(approvalRequest: firstPendingRequest, pendingRequestCount: pendingRequestCount, maximumRawInputHeight: Self.maximumScrollingTextHeight)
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
        case .waitingToStart, .stopping, .failed, .interrupted, .cancelled:
            EmptyView()
        }
    }

    private var turnNoteLines: [String] {
        var turnNoteLines: [String] = []
        if !jobCardContent.turnNotes.unavailableToolNames.isEmpty {
            turnNoteLines.append("Unavailable: \(jobCardContent.turnNotes.unavailableToolNames.joined(separator: ", "))")
        }
        if !jobCardContent.turnNotes.refusedToolNames.isEmpty {
            turnNoteLines.append("Refused: \(jobCardContent.turnNotes.refusedToolNames.joined(separator: ", "))")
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
                actions.perform(jobCardAction, jobID)
            }
            .focusable(false)
        case .deny:
            JobCardButton(title: "Deny", accessibilityLabel: "Deny: \(approvalDisplayName)") {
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
            JobCardButton(title: "Details", accessibilityLabel: "Details of \(jobTitle)") {
                isDetailsPopoverShown = true
            }
            .popover(isPresented: $isDetailsPopoverShown, arrowEdge: .bottom) {
                JobDetailsPopover(finalMessage: finalMessage) { reportedPath in
                    actions.revealOutputFile(reportedPath, jobID)
                }
            }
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
        if case .needsYou(let firstPendingRequest, _) = presentation.status {
            return firstPendingRequest.displayName
        }
        return ""
    }

    private var finalMessage: JobFinalMessage? {
        if case .done(let finalMessage) = presentation.status {
            return finalMessage
        }
        return nil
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
/// target (command and folder, every path, or the whole address) and the raw
/// input exactly as the CLI sent it.
private struct JobApprovalRequestView: View {
    let approvalRequest: JobApprovalRequest
    let pendingRequestCount: Int
    let maximumRawInputHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(approvalRequest.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DS.Colors.textPrimary)
                Spacer()
                if pendingRequestCount > 1 {
                    Text("1 of \(pendingRequestCount)")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }
            if !approvalRequest.inputSummary.isEmpty {
                Text(approvalRequest.inputSummary)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(targetLines, id: \.self) { targetLine in
                Text(targetLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(DS.Colors.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                Text(rawInputText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(DS.Colors.textTertiary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: maximumRawInputHeight)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var targetLines: [String] {
        switch approvalRequest.target {
        case .command(let commandLine, let workingDirectoryPath):
            return [commandLine] + (workingDirectoryPath.map { ["in \($0)"] } ?? [])
        case .files(let paths):
            return paths
        case .url(let address):
            return [address]
        case .unspecified:
            return []
        }
    }

    /// Pretty-printed with sorted keys, so the same input always reads the same.
    private var rawInputText: String {
        let rawInputEncoder = JSONEncoder()
        rawInputEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            return String(decoding: try rawInputEncoder.encode(approvalRequest.toolInput), as: UTF8.self)
        } catch {
            return "Couldn't show the input: \(error.localizedDescription)"
        }
    }
}

/// A finished job's details and the files it reported, each revealed in
/// Finder (never opened).
private struct JobDetailsPopover: View {
    let finalMessage: JobFinalMessage?
    let revealOutputFile: (_ reportedPath: String) -> Void

    /// Wide and tall enough to read a few paragraphs, then it scrolls.
    private static let popoverWidth: CGFloat = 360
    private static let maximumPopoverHeight: CGFloat = 360

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let finalMessage {
                    Text(finalMessage.details)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(finalMessage.outputFiles, id: \.self) { reportedPath in
                        HStack {
                            Text(reportedPath)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Spacer()
                            JobCardButton(title: "Show in Finder", accessibilityLabel: "Show \(reportedPath) in Finder") {
                                revealOutputFile(reportedPath)
                            }
                        }
                    }
                } else {
                    Text("This job's result wasn't saved.")
                        .font(.system(size: 12))
                }
            }
            .padding(14)
        }
        .frame(width: Self.popoverWidth)
        .frame(maxHeight: Self.maximumPopoverHeight)
        .fixedSize(horizontal: false, vertical: true)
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

/// A plain text button (the brief disclosure, "+k more"): pointer cursor,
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
