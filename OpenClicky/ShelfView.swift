//
//  ShelfView.swift
//  OpenClicky
//
//  The shelf's content: the pill hugging the notch, the latest answer
//  peeking under it, and the expanded shelf with the conversation and the
//  job cards. It lays out what `ShelfPanelManager` decided (the package's
//  `ShelfPresentation`) and reads no model of its own beyond what it's given.
//

import AppKit
import OpenClickyCore
import SwiftUI

/// Every line the shelf shows or reads to VoiceOver, in one place.
private enum ShelfText {
    static let pillLabel = "OpenClicky"
    static let suggestionsGroupLabel = "Suggestions"
    static let stop = "Stop"
    static let stopAccessibilityLabel = "Stop the answer"
    static let newChat = "New chat"
    static let copy = "Copy"
    static let copied = "Copied"
    static let copyAccessibilityLabel = "Copy the answer"
    static let stoppedAnswer = "Stopped"

    static func pillStatus(_ statusGlyph: ShelfStatusGlyph?) -> String {
        switch statusGlyph {
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        case .jobNeedsYou: return "A job needs you"
        case .jobsWorking(let workingJobCount): return workingJobCount == 1 ? "1 job working" : "\(workingJobCount) jobs working"
        case nil: return "Idle"
        }
    }
}

/// What the shelf's buttons do. Closures, so the view doesn't depend on who
/// runs the turns.
struct ShelfActions {
    /// A click on the collapsed pill, or on the peek's background.
    let expand: () -> Void
    let sendSuggestion: (String) -> Void
    let stopAnswer: () -> Void
    let startNewChat: () -> Void
    /// The open shelf's measured size, so its window can follow it.
    let reportOpenContentSize: (CGSize) -> Void
}

/// The shelf's root view, hosted in `ShelfPanel`.
struct ShelfView: View {
    @ObservedObject var shelfState: ShelfState
    @ObservedObject var jobsModel: JobsModel
    let actions: ShelfActions

    /// Room around the content inside the black shelf hanging from the notch.
    private static let notchShelfContentPadding: CGFloat = 10
    /// How round the bottom of the notch shelf and pill are: about the
    /// roundness of the notch's own lower corners.
    private static let notchShelfBottomCornerRadius: CGFloat = 14
    /// Between the conversation and the cards, and between entries.
    private static let sectionSpacing: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var isReduceMotionEnabled

    private var shelfAnimation: Animation? {
        isReduceMotionEnabled ? nil : .spring(duration: 0.35, bounce: 0.2)
    }

    var body: some View {
        Group {
            switch shelfState.mode {
            case .hidden:
                Color.clear
            case .collapsed where shelfState.isNotchAnchored:
                pill
            case .collapsed, .peek, .expanded:
                openShelf
            }
        }
        .animation(shelfAnimation, value: shelfState.mode)
    }

    // MARK: - Pill

    private var pill: some View {
        ShelfPillButton(
            statusGlyph: shelfState.statusGlyph,
            notchWidth: shelfState.notchWidth,
            bottomCornerRadius: Self.notchShelfBottomCornerRadius,
            action: actions.expand
        )
    }

    // MARK: - Open shelf

    private var openShelf: some View {
        ScrollView {
            VStack(alignment: .trailing, spacing: Self.sectionSpacing) {
                if shelfState.mode != .collapsed {
                    conversation
                        .transition(isReduceMotionEnabled ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
                if shelfState.mode == .expanded || !shelfState.isNotchAnchored {
                    jobCards
                }
            }
            .padding(shelfState.isNotchAnchored ? Self.notchShelfContentPadding : 0)
            .padding(.top, shelfState.contentTopInset)
            .fixedSize(horizontal: true, vertical: true)
            .onGeometryChange(for: CGSize.self) { geometry in
                geometry.size
            } action: { newOpenContentSize in
                actions.reportOpenContentSize(newOpenContentSize)
            }
        }
        // A legacy scroll bar (a mouse attached, or "Show scroll bars:
        // Always") would cover the cards' right edge; the wheel scrolls.
        .scrollIndicators(.never)
        .background {
            if shelfState.isNotchAnchored {
                UnevenRoundedRectangle(
                    bottomLeadingRadius: Self.notchShelfBottomCornerRadius,
                    bottomTrailingRadius: Self.notchShelfBottomCornerRadius,
                    style: .continuous
                )
                .fill(Color.black)
            }
        }
    }

    @ViewBuilder
    private var conversation: some View {
        let shownEntries = shelfState.mode == .peek
            ? Array(shelfState.conversationTranscript.entries.suffix(1))
            : shelfState.conversationTranscript.entries
        if !shownEntries.isEmpty {
            VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                if shelfState.mode == .expanded || isAnswerInFlight {
                    conversationButtonRow
                }
                ForEach(shownEntries) { conversationEntry in
                    ShelfConversationEntryView(
                        conversationEntry: conversationEntry,
                        sendSuggestion: actions.sendSuggestion
                    )
                }
            }
            .padding(12)
            .frame(width: JobCardStackView.cardWidth, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                    .fill(DS.Colors.background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.extraLarge, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 1)
            )
            // A click on the peek (not on one of its buttons) opens the whole shelf.
            .contentShape(Rectangle())
            .onTapGesture {
                if shelfState.mode == .peek {
                    actions.expand()
                }
            }
        }
    }

    /// Thinking or speaking an answer: Stop has something to end.
    private var isAnswerInFlight: Bool {
        shelfState.voiceActivity == .thinking || shelfState.voiceActivity == .speaking
    }

    private var conversationButtonRow: some View {
        HStack(spacing: 12) {
            if isAnswerInFlight {
                JobCardTextButton(title: ShelfText.stop, accessibilityLabel: ShelfText.stopAccessibilityLabel, action: actions.stopAnswer)
            }
            Spacer(minLength: 0)
            if shelfState.mode == .expanded {
                JobCardTextButton(title: ShelfText.newChat, accessibilityLabel: ShelfText.newChat, action: actions.startNewChat)
            }
        }
    }

    private var jobCards: some View {
        let (visibleCards, hiddenCardCount) = jobsModel.cardStack
        return JobCardStackView(
            visibleCards: visibleCards,
            hiddenCardCount: hiddenCardCount,
            isCardStackExpanded: jobsModel.isCardStackExpanded,
            actions: JobCardStackActions(
                perform: { [jobsModel] jobCardAction, jobID in
                    jobsModel.perform(jobCardAction, on: jobID)
                },
                revealOutputFile: { [jobsModel] reportedPath, jobID in
                    jobsModel.revealOutputFile(reportedPath: reportedPath, of: jobID)
                },
                setCardStackExpanded: { [jobsModel] isExpanded in
                    jobsModel.setCardStackExpanded(isExpanded)
                }
            )
        )
    }
}

// MARK: - Pill

/// The collapsed shelf: black like the notch it hugs, with the status on
/// either side of it while there is one. Hover only brightens it; a click
/// expands the shelf.
private struct ShelfPillButton: View {
    let statusGlyph: ShelfStatusGlyph?
    let notchWidth: CGFloat
    let bottomCornerRadius: CGFloat
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                leadingGlyph
                    .frame(maxWidth: .infinity)
                // The camera housing: nothing can be drawn there.
                Color.clear.frame(width: notchWidth)
                trailingGlyph
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                UnevenRoundedRectangle(bottomLeadingRadius: bottomCornerRadius, bottomTrailingRadius: bottomCornerRadius, style: .continuous)
                    .fill(isHovering ? Color(white: 0.16) : Color.black)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityLabel(ShelfText.pillLabel)
        .accessibilityValue(ShelfText.pillStatus(statusGlyph))
    }

    /// What the companion is doing sits left of the notch.
    @ViewBuilder
    private var leadingGlyph: some View {
        switch statusGlyph {
        case .listening:
            Image(systemName: "waveform").foregroundColor(DS.Colors.overlayCursorBlue)
        case .thinking:
            ProgressView().controlSize(.mini).tint(DS.Colors.textSecondary)
        case .speaking:
            Image(systemName: "speaker.wave.2.fill").foregroundColor(DS.Colors.overlayCursorBlue)
        case .jobNeedsYou, .jobsWorking, nil:
            EmptyView()
        }
    }

    /// The jobs sit right of it: an amber dot when one needs the user, or how many are working.
    @ViewBuilder
    private var trailingGlyph: some View {
        switch statusGlyph {
        case .jobNeedsYou:
            Circle().fill(DS.Colors.warning).frame(width: 8, height: 8)
        case .jobsWorking(let workingJobCount):
            Text("\(workingJobCount)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundColor(DS.Colors.textPrimary)
        case .listening, .thinking, .speaking, nil:
            EmptyView()
        }
    }
}

// MARK: - Conversation entry

/// One message and its answer. The answer is plain, selectable text (never a
/// tag: it comes from the reply parser's displayable text), with Copy once
/// it has finished, and its suggestions as buttons that send their text.
private struct ShelfConversationEntryView: View {
    let conversationEntry: ConversationEntry
    let sendSuggestion: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(conversationEntry.userText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(DS.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            if !conversationEntry.answerText.isEmpty {
                Text(conversationEntry.answerText)
                    .font(.system(size: 12))
                    .foregroundColor(DS.Colors.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            switch conversationEntry.state {
            case .streaming:
                EmptyView()
            case .answered:
                ShelfCopyButton(answerText: conversationEntry.answerText)
            case .failed(let failureMessage):
                Text(failureMessage)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
            case .stopped:
                Text(ShelfText.stoppedAnswer)
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
            }

            if !conversationEntry.suggestedNextSteps.isEmpty {
                ShelfSuggestionsView(suggestedNextSteps: conversationEntry.suggestedNextSteps, sendSuggestion: sendSuggestion)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

/// Copy puts the answer on the clipboard; it reads "Copied" until the
/// pointer leaves it, so there's no timer to clear it.
private struct ShelfCopyButton: View {
    let answerText: String

    @State private var isShowingCopied = false

    var body: some View {
        JobCardTextButton(
            title: isShowingCopied ? ShelfText.copied : ShelfText.copy,
            accessibilityLabel: ShelfText.copyAccessibilityLabel
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(answerText, forType: .string)
            isShowingCopied = true
        }
        .onHover { isHovering in
            if !isHovering {
                isShowingCopied = false
            }
        }
    }
}

/// The answer's suggestions, one button each, labelled with exactly the text
/// it sends. Never sent on their own and never spoken.
private struct ShelfSuggestionsView: View {
    let suggestedNextSteps: [String]
    let sendSuggestion: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(suggestedNextSteps, id: \.self) { suggestedNextStep in
                ShelfSuggestionButton(suggestedNextStep: suggestedNextStep) {
                    sendSuggestion(suggestedNextStep)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ShelfText.suggestionsGroupLabel)
    }
}

private struct ShelfSuggestionButton: View {
    let suggestedNextStep: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(suggestedNextStep)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textPrimary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(isHovering ? DS.Colors.surfaceSelected : DS.Colors.surfaceHover)
                )
                .overlay(Capsule().stroke(DS.Colors.borderSubtle, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityLabel(suggestedNextStep)
    }
}
