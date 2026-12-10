//
//  RoutineEditorView.swift
//  OpenClicky
//
//  The sheet for a new routine or editing one: title, instructions, repeat
//  (every day or weekdays at a time, or every N hours), the level a run
//  works at, and an optional spend limit per turn. The draft and its rules
//  are the package's `RoutineDraft`; saving goes through `JobsModel` to
//  `RoutineStore.apply`.
//

import OpenClickyCore
import SwiftUI

struct RoutineEditorView: View {
    let subject: RoutineEditorSubject
    @ObservedObject var jobsModel: JobsModel

    @Environment(\.dismiss) private var dismiss

    @State private var draft: RoutineDraft
    /// Why the last Save didn't save: the draft's problem or the store's
    /// failure. Shown only after a Save, so an empty new form isn't met with
    /// a complaint.
    @State private var saveProblemLine: String?
    @State private var isSaving = false

    private static let editorWidth: CGFloat = 420
    private static let briefEditorHeight: CGFloat = 140
    private static let spendLimitFieldWidth: CGFloat = 80
    private static let fieldLabelWidth: CGFloat = 130

    init(subject: RoutineEditorSubject, jobsModel: JobsModel) {
        self.subject = subject
        self.jobsModel = jobsModel
        switch subject {
        case .newRoutine:
            _draft = State(initialValue: RoutineDraft.newRoutine)
        case .existingRoutine(let routineRecord):
            _draft = State(initialValue: RoutineDraft(editing: routineRecord, locale: Locale.autoupdatingCurrent))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNewRoutine ? "New routine" : "Edit routine")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(DS.Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 4) {
                hiddenCharactersLine(showing: draft.title)
                editorField(label: "Title") {
                    TextField("Title", text: $draft.title)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                fieldLabel("Instructions")
                hiddenCharactersLine(showing: draft.brief, keepingLineBreaks: true)
                TextEditor(text: $draft.brief)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: Self.briefEditorHeight)
                    .background(
                        RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                            .fill(DS.Colors.surfaceSelected)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                            .stroke(DS.Colors.borderSubtle, lineWidth: 0.8)
                    )
                    .accessibilityLabel("Instructions")
            }

            editorField(label: "Repeat") {
                HStack(spacing: 10) {
                    PanelMenu(selectedOptionDisplayName: Self.displayName(for: draft.repeatKind)) {
                        Picker("Repeat", selection: $draft.repeatKind) {
                            ForEach(RoutineRepeatKind.allCases, id: \.self) { repeatKind in
                                Text(Self.displayName(for: repeatKind)).tag(repeatKind)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    .accessibilityLabel("Repeat")
                    .accessibilityValue(Self.displayName(for: draft.repeatKind))

                    repeatDetailControl
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                editorField(label: "Autonomy") {
                    PanelMenu(selectedOptionDisplayName: draft.autonomyLevel.settingsDisplayName) {
                        Picker("Autonomy", selection: $draft.autonomyLevel) {
                            ForEach(JobAutonomyLevel.levelsForRoutines, id: \.self) { autonomyLevel in
                                Text(autonomyLevel.settingsDisplayName).tag(autonomyLevel)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    .accessibilityLabel("Autonomy")
                    .accessibilityValue(draft.autonomyLevel.settingsDisplayName)
                    .accessibilityHint(draft.autonomyLevel.settingsMeaning)
                }
                hintLine(draft.autonomyLevel.settingsMeaning)
            }

            VStack(alignment: .leading, spacing: 4) {
                editorField(label: "Limit per turn") {
                    HStack(spacing: 4) {
                        Text("US$")
                            .font(.system(size: 12))
                            .foregroundColor(DS.Colors.textTertiary)
                            .accessibilityHidden(true)
                        TextField("None", text: $draft.spendLimitText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: Self.spendLimitFieldWidth)
                            .labelsHidden()
                            .accessibilityLabel("Limit per turn, in US dollars")
                    }
                }
                // The CLI checks the limit after each request (FINDINGS §29),
                // and each Resume is a new turn with the whole limit again;
                // neither shows from the field.
                hintLine("Can go slightly over. Each Resume gets a fresh limit.")
            }

            if let saveProblemLine {
                Text(saveProblemLine)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                Spacer()
                SettingsSecondaryButton(title: "Cancel", isEnabled: true) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Cancel")

                // ⌘Return, not Return: Return adds a line in the instructions.
                SettingsSecondaryButton(title: "Save", isEnabled: !isSaving && jobsModel.canChangeRoutines) {
                    save()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel(isNewRoutine ? "Save new routine" : "Save routine")
            }
        }
        .padding(20)
        .frame(width: Self.editorWidth)
        .background(DS.Colors.background)
    }

    private var isNewRoutine: Bool {
        if case .newRoutine = subject { return true }
        return false
    }

    /// A time for a time-of-day schedule, a number of hours for every N
    /// hours. Each keeps its value while the other is shown (`RoutineDraft`).
    @ViewBuilder
    private var repeatDetailControl: some View {
        switch draft.repeatKind {
        case .daily, .weekdays:
            DatePicker("Time", selection: timeOfDayDateBinding, displayedComponents: .hourAndMinute)
                .datePickerStyle(.stepperField)
                .labelsHidden()
                .pointerCursor()
                .accessibilityLabel("Time")
        case .everyHours:
            Stepper(value: hoursBinding, in: RoutineHourInterval.allowedHours) {
                Text(draft.hourInterval.hours == 1 ? "1 hour" : "\(draft.hourInterval.hours) hours")
                    .font(.system(size: 12))
                    .foregroundColor(DS.Colors.textSecondary)
            }
            .pointerCursor()
            .accessibilityLabel("Hours between runs")
            .accessibilityValue("\(draft.hourInterval.hours)")
        }
    }

    /// The editor's calendar: the user's own, following system changes, as
    /// the schedule's words in the row do.
    private var calendar: Calendar { .autoupdatingCurrent }

    /// The picker shows only the hour and minute of a date on a day that
    /// has every time of day; the draft keeps the `RoutineTimeOfDay`.
    private var timeOfDayDateBinding: Binding<Date> {
        Binding(
            get: { draft.timeOfDay.dateOnDayWithEveryTimeOfDay(calendar: calendar) ?? Date() },
            set: { pickedDate in
                if let pickedTimeOfDay = RoutineTimeOfDay(hourAndMinuteOf: pickedDate, calendar: calendar) {
                    draft.timeOfDay = pickedTimeOfDay
                }
            }
        )
    }

    /// The stepper's range is `RoutineHourInterval.allowedHours`, so every
    /// value it offers makes an interval.
    private var hoursBinding: Binding<Int> {
        Binding(
            get: { draft.hourInterval.hours },
            set: { pickedHours in
                if let pickedHourInterval = RoutineHourInterval(hours: pickedHours) {
                    draft.hourInterval = pickedHourInterval
                }
            }
        )
    }

    private func save() {
        let validatedDraft: ValidatedRoutineDraft
        switch draft.validated(locale: Locale.autoupdatingCurrent) {
        case .success(let validDraft):
            validatedDraft = validDraft
        case .failure(let draftProblem):
            saveProblemLine = draftProblem.description
            return
        }
        let routineChange: RoutineChange
        switch subject {
        case .newRoutine:
            routineChange = validatedDraft.creationChange
        case .existingRoutine(let routineRecord):
            routineChange = validatedDraft.editChange(of: routineRecord.id)
        }
        saveProblemLine = nil
        isSaving = true
        Task {
            let changeFailure = await jobsModel.applyRoutineChange(routineChange)
            isSaving = false
            if let changeFailure {
                saveProblemLine = changeFailure.description
            } else {
                dismiss()
            }
        }
    }

    // MARK: - Layout

    /// The field's text with hidden characters shown as \u{…}, above it, only
    /// when it has any: a title or brief pasted (or, from S6, written by the
    /// chat agent) can carry characters the field draws as nothing.
    @ViewBuilder
    private func hiddenCharactersLine(showing fieldText: String, keepingLineBreaks: Bool = false) -> some View {
        // ZWJ and ZWNJ are kept (emoji and scripts need them, as in `SkillManifest`),
        // and in the brief the line breaks and tabs a paste brings, so the line only
        // appears for characters that hide something.
        let joinerScalars: Set<Unicode.Scalar> = ["\u{200D}", "\u{200C}"]
        let keptScalars = keepingLineBreaks ? joinerScalars.union(["\n", "\r", "\t"]) : joinerScalars
        let shownText = JobApprovalCardText.showingInvisibleScalars(in: fieldText, keeping: keptScalars)
        if shownText != fieldText {
            Text("Hidden characters: \(shownText)")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.warning)
                .lineLimit(4)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func editorField<Control: View>(label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            fieldLabel(label)
                .frame(width: Self.fieldLabelWidth, alignment: .leading)
            control()
            Spacer(minLength: 0)
        }
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(DS.Colors.textSecondary)
            .accessibilityHidden(true)
    }

    private func hintLine(_ hintText: String) -> some View {
        Text(hintText)
            .font(.system(size: 10))
            .foregroundColor(DS.Colors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, Self.fieldLabelWidth + 10)
            .accessibilityHidden(true)
    }

    // MARK: - Copy

    private static func displayName(for repeatKind: RoutineRepeatKind) -> String {
        switch repeatKind {
        case .daily: return "Every day"
        case .weekdays: return "Weekdays"
        case .everyHours: return "Every few hours"
        }
    }
}
