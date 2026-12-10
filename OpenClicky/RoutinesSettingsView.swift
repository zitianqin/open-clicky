//
//  RoutinesSettingsView.swift
//  OpenClicky
//
//  Settings › Routines: one row per routine (title, schedule and level,
//  its state, its last run and cost, the on/off control, Run now, Edit,
//  Delete), then New routine and Add morning briefing. Every change goes
//  through `JobsModel` to the package's `RoutineStore.apply`; every rule
//  about runs is the package's.
//

import OpenClickyCore
import SwiftUI

struct RoutinesSettingsTab: View {
    @ObservedObject var jobsModel: JobsModel
    @ObservedObject var settingsWindowState: SettingsWindowState
    /// Run now with the model new jobs get (`CompanionManager.runRoutineNow`).
    let runRoutineNow: (RoutineID) -> Void

    @State private var routineEditorSubject: RoutineEditorSubject?
    @State private var routinePendingDeletion: RoutineRecord?
    @State private var addMorningBriefingFailureLine: String?
    /// From the click until the store answers, so a double-click can't add
    /// two briefings.
    @State private var isAddingMorningBriefing = false

    /// About three routine rows before the list scrolls, the same cap as the
    /// Skills list, so many routines can't grow the window past the bottom
    /// of a 13" screen.
    private static let routineListMaximumHeight: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let routinesUnavailableLine = jobsModel.routinesUnavailableLine {
                Text(routinesUnavailableLine)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !jobsModel.routinesOldestFirst.isEmpty {
                routineList
            }

            HStack(spacing: 8) {
                SettingsSecondaryButton(title: "New routine", isEnabled: jobsModel.canChangeRoutines) {
                    routineEditorSubject = .newRoutine
                }
                .accessibilityLabel("New routine")

                // Offered while no routine made from it exists, however that
                // one was edited (`RoutineRecord.createdFromTemplate`).
                if !RoutineTemplate.morningBriefing.hasBeenAdded(to: jobsModel.routinesOldestFirst) {
                    SettingsSecondaryButton(title: "Add morning briefing", isEnabled: jobsModel.canChangeRoutines && !isAddingMorningBriefing) {
                        addMorningBriefing()
                    }
                    .accessibilityLabel("Add morning briefing")
                    .accessibilityHint("Adds it switched off, so you can edit it first")
                }
            }

            if let addMorningBriefingFailureLine {
                Text(addMorningBriefingFailureLine)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(item: $routineEditorSubject) { routineEditorSubject in
            RoutineEditorView(subject: routineEditorSubject, jobsModel: jobsModel)
        }
        .alert(
            routinePendingDeletion.map { "Delete “\(JobApprovalCardText.showingInvisibleScalars(in: $0.title))”?" } ?? "",
            isPresented: Binding(
                get: { routinePendingDeletion != nil },
                set: { isPresented in
                    if !isPresented { routinePendingDeletion = nil }
                }
            ),
            presenting: routinePendingDeletion
        ) { routineRecord in
            Button("Delete", role: .destructive) {
                jobsModel.applyRoutineChangeFromRow(.delete(routineRecord.id), for: routineRecord.id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            // Deleting keeps the runs (they're ordinary jobs), which the user
            // can't tell from the button alone.
            Text("Its past runs and their folders are kept.")
        }
        // Leaving the tab ends the highlight; the window closing does too
        // (`SettingsWindowController`).
        .onDisappear {
            settingsWindowState.highlightedRoutineID = nil
        }
    }

    private var routineList: some View {
        ScrollViewReader { scrollViewProxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(jobsModel.routinesOldestFirst, id: \.id) { routineRecord in
                        RoutineSettingsRow(
                            routineRecord: routineRecord,
                            latestRunRecord: jobsModel.latestRun(ofRoutine: routineRecord.id),
                            runNowRefusal: jobsModel.runNowRefusal(of: routineRecord),
                            isRunNowBeingStarted: jobsModel.routineIDsWithRunNowBeingStarted.contains(routineRecord.id),
                            canChangeRoutines: jobsModel.canChangeRoutines,
                            isHighlighted: settingsWindowState.highlightedRoutineID == routineRecord.id,
                            actionFailureLine: jobsModel.routineActionFailureLineByRoutineID[routineRecord.id],
                            actions: makeRowActions(for: routineRecord)
                        )
                        .id(routineRecord.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            // As tall as the rows, up to the cap, from the first layout pass
            // (the same order as the Skills list).
            .frame(maxHeight: Self.routineListMaximumHeight)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear {
                scrollToHighlightedRoutine(with: scrollViewProxy)
            }
            .onChange(of: settingsWindowState.highlightedRoutineID) {
                scrollToHighlightedRoutine(with: scrollViewProxy)
            }
            // The highlighted routine may arrive after the highlight is set
            // (S6 sets it as the chat's routine is being saved).
            .onChange(of: jobsModel.routinesOldestFirst.map(\.id)) {
                scrollToHighlightedRoutine(with: scrollViewProxy)
            }
        }
    }

    private func scrollToHighlightedRoutine(with scrollViewProxy: ScrollViewProxy) {
        guard let highlightedRoutineID = settingsWindowState.highlightedRoutineID else { return }
        scrollViewProxy.scrollTo(highlightedRoutineID)
    }

    private func makeRowActions(for routineRecord: RoutineRecord) -> RoutineSettingsRowActions {
        let routineID = routineRecord.id
        return RoutineSettingsRowActions(
            turnOn: { jobsModel.applyRoutineChangeFromRow(.turnOn(routineID), for: routineID) },
            pause: { jobsModel.applyRoutineChangeFromRow(.pauseByUser(routineID), for: routineID) },
            runNow: { runRoutineNow(routineID) },
            edit: { routineEditorSubject = .existingRoutine(routineRecord) },
            delete: { routinePendingDeletion = routineRecord },
            showRun: { jobID in jobsModel.showCard(of: jobID) }
        )
    }

    private func addMorningBriefing() {
        guard !isAddingMorningBriefing else { return }
        isAddingMorningBriefing = true
        addMorningBriefingFailureLine = nil
        Task {
            defer { isAddingMorningBriefing = false }
            if let changeFailure = await jobsModel.applyRoutineChange(RoutineTemplate.morningBriefing.creationChange) {
                addMorningBriefingFailureLine = changeFailure.description
            }
        }
    }
}

/// What the editor sheet is for: a new routine, or editing one as it was
/// when Edit was clicked.
enum RoutineEditorSubject: Identifiable {
    case newRoutine
    case existingRoutine(RoutineRecord)

    var id: String {
        switch self {
        case .newRoutine:
            return "new"
        case .existingRoutine(let routineRecord):
            return routineRecord.id.description
        }
    }
}

struct RoutineSettingsRowActions {
    let turnOn: () -> Void
    let pause: () -> Void
    let runNow: () -> Void
    let edit: () -> Void
    let delete: () -> Void
    let showRun: (JobID) -> Void
}

/// One routine: its title, schedule and level, a state line when it needs
/// the user (awaiting Turn on, paused after failed runs), the brief while it
/// awaits Turn on (after the user's own words, for a routine from the chat),
/// its last run (a click shows the run's card) and cost, and
/// its controls. Titles and briefs can come from the chat agent (S6), so
/// hidden characters are shown as \u{…}, as an approval card shows them.
private struct RoutineSettingsRow: View {
    let routineRecord: RoutineRecord
    let latestRunRecord: JobRecord?
    /// Why Run now can't start a run now (`RoutineRunHistory.runNowRefusal`,
    /// the rule `JobCenter` refuses by), or nil.
    let runNowRefusal: RoutineRunRefusal?
    let isRunNowBeingStarted: Bool
    let canChangeRoutines: Bool
    let isHighlighted: Bool
    let actionFailureLine: String?
    let actions: RoutineSettingsRowActions

    @Environment(\.accessibilityReduceMotion) private var isReduceMotionEnabled

    /// A brief longer than this scrolls inside the row rather than growing
    /// it, the same cap as a job card's long text.
    private static let briefMaximumHeight: CGFloat = 140
    private static let highlightFadeDuration: TimeInterval = 0.25

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(shownTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Text("\(scheduleText) · \(routineRecord.autonomyLevel.settingsDisplayName)")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let attentionLine {
                    Text(attentionLine)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if routineRecord.activation == .awaitingConfirmation {
                    if let userWords = routineRecord.userWords {
                        userWordsForReview(userWords)
                    }
                    briefForReview
                }

                if let latestRunRecord {
                    RoutineLastRunButton(runRecord: latestRunRecord) {
                        actions.showRun(latestRunRecord.id)
                    }
                }

                if let runNowDisabledLine {
                    Text(runNowDisabledLine)
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let actionFailureLine {
                    Text(actionFailureLine)
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    SettingsSecondaryButton(title: "Run now", isEnabled: isRunNowEnabled, action: actions.runNow)
                        .accessibilityLabel("Run \(shownTitle) now")
                        .accessibilityHint(runNowDisabledLine ?? "")
                    SettingsSecondaryButton(title: "Edit", isEnabled: canChangeRoutines, action: actions.edit)
                        .accessibilityLabel("Edit \(shownTitle)")
                    SettingsSecondaryButton(title: "Delete", isEnabled: canChangeRoutines, action: actions.delete)
                        .accessibilityLabel("Delete \(shownTitle)")
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            activationControl
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                .fill(isHighlighted ? DS.Colors.surfaceSelected : DS.Colors.surfaceHover)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                .stroke(isHighlighted ? DS.Colors.accent : DS.Colors.borderSubtle, lineWidth: isHighlighted ? 1.5 : 0.8)
        )
        // A fade either way; under Reduce Motion the highlight just appears.
        .animation(isReduceMotionEnabled ? nil : .easeInOut(duration: Self.highlightFadeDuration), value: isHighlighted)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(shownTitle)
        .accessibilityValue(accessibilityStateText)
    }

    private var shownTitle: String {
        JobApprovalCardText.showingInvisibleScalars(in: routineRecord.title)
    }

    /// The autoupdating calendar and locale, not SwiftUI's environment: the
    /// locale's hour cycle carries the system's 24-hour setting.
    private var scheduleText: String {
        routineRecord.schedule.displayText(calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent)
    }

    /// Only the states the user must act on get a line; on and off are the
    /// switch's.
    private var attentionLine: String? {
        switch routineRecord.activation {
        case .awaitingConfirmation:
            return "Check what it does, then turn it on to run it."
        case .paused(reason: .afterConsecutiveFailedRuns(let consecutiveFailedRunCount)):
            return "Paused after \(consecutiveFailedRunCount) failed runs in a row."
        case .enabled, .paused(reason: .byUser):
            return nil
        }
    }

    private var accessibilityStateText: String {
        let activationText: String
        switch routineRecord.activation {
        case .enabled:
            activationText = "On"
        case .paused(reason: .byUser):
            activationText = "Off"
        case .awaitingConfirmation, .paused(reason: .afterConsecutiveFailedRuns):
            activationText = attentionLine ?? ""
        }
        return "\(activationText). \(scheduleText). \(routineRecord.autonomyLevel.settingsDisplayName)."
    }

    /// What the user said or typed when they asked the chat for this routine,
    /// above the brief the chat agent wrote from it, so the two can be
    /// compared before Turn on. Shown as the brief is: hidden characters
    /// visible, line breaks kept.
    private func userWordsForReview(_ userWords: String) -> some View {
        Text("You asked: “\(JobApprovalCardText.showingInvisibleScalars(in: userWords, keeping: ["\n"]))”")
            .font(.system(size: 11))
            .foregroundColor(DS.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    /// The whole brief, for review before Turn on: the chat agent wrote it,
    /// so the user reads exactly what will run unattended. Line breaks are
    /// kept; every other hidden character is shown.
    private var briefForReview: some View {
        ScrollView(.vertical) {
            Text(JobApprovalCardText.showingInvisibleScalars(in: routineRecord.brief, keeping: ["\n"]))
                .font(.system(size: 11))
                .foregroundColor(DS.Colors.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: Self.briefMaximumHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                .fill(DS.Colors.background)
        )
        .accessibilityLabel("Instructions")
    }

    /// Why Run now is disabled, as a line under the row: a tooltip on a
    /// disabled button may never show. None while it awaits Turn on, which the
    /// attention line already says, or while starting, which takes a moment.
    private var runNowDisabledLine: String? {
        switch runNowRefusal {
        case .runStillUnfinished?:
            return "Run now waits for its last run to finish."
        default:
            return nil
        }
    }

    private var isRunNowEnabled: Bool {
        canChangeRoutines && runNowRefusal == nil && !isRunNowBeingStarted
    }

    /// The switch for on and off by the user; a button for the states that
    /// need a deliberate step: Turn on after review, Turn on again after
    /// failed runs.
    @ViewBuilder
    private var activationControl: some View {
        switch routineRecord.activation {
        case .awaitingConfirmation:
            SettingsSecondaryButton(title: "Turn on", isEnabled: canChangeRoutines, action: actions.turnOn)
                .accessibilityLabel("Turn on \(shownTitle)")
        case .paused(reason: .afterConsecutiveFailedRuns):
            SettingsSecondaryButton(title: "Turn on again", isEnabled: canChangeRoutines, action: actions.turnOn)
                .accessibilityLabel("Turn on \(shownTitle) again")
        case .enabled, .paused(reason: .byUser):
            Toggle(shownTitle, isOn: Binding(
                get: { routineRecord.activation == .enabled },
                set: { isOn in isOn ? actions.turnOn() : actions.pause() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
            .tint(DS.Colors.accent)
            .disabled(!canChangeRoutines)
            .pointerCursor(isEnabled: canChangeRoutines)
        }
    }
}

/// "Last run: Done · 3 min · about $0.04": the run's state, how long ago it
/// changed and its estimated cost. A link: a click shows the run's card.
private struct RoutineLastRunButton: View {
    let runRecord: JobRecord
    let showRun: () -> Void

    @State private var isHovering = false

    var body: some View {
        let runPresentation = JobCardPresentation(jobRecord: runRecord)
        Button(action: showRun) {
            HStack(spacing: 4) {
                Text("Last run: \(runPresentation.stateLine)")
                    .lineLimit(1)
                Text("·")
                Text(runPresentation.lifecycleStateChangedAt, style: .relative)
                    .lineLimit(1)
                if let costText {
                    Text("·")
                    Text(costText)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 11))
            .foregroundColor(isHovering ? DS.Colors.textSecondary : DS.Colors.textTertiary)
            .underline(isHovering)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows the run's card")
    }

    /// Claude Code's own list-price estimate, so "about".
    private var costText: String? {
        guard let estimatedCostUSD = runRecord.usage?.estimatedCostUSD else { return nil }
        return "about " + estimatedCostUSD.formatted(.currency(code: "USD"))
    }
}
