//
//  ShelfView.swift
//  OpenClicky
//
//  The shelf's content: the pill hugging the notch, the latest answer
//  peeking under it, and the expanded shelf with the conversation, the
//  message composer, the meeting heads-up cards and the job cards. It lays
//  out what `ShelfPanelManager` decided (the package's `ShelfPresentation`)
//  and reads no model of its own beyond what it's given (the composer's
//  switcher reads `AgentSetupManager`).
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
    static let readAloud = "Read aloud"
    static let readAloudAccessibilityLabel = "Read the answer aloud"
    static let message = "Message"
    static let send = "Send"
    static let sendAccessibilityLabel = "Send the message"
    static let sendUnavailableWhileMicrophoneBusy = "Microphone in use"
    static let agentAndModelAccessibilityLabel = "Agent and model"

    static func newChatDivider(agentDisplayName: String) -> String {
        "New chat with \(agentDisplayName)"
    }

    static func pillStatus(_ statusGlyph: ShelfStatusGlyph?) -> String {
        switch statusGlyph {
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking: return "Speaking"
        case .jobAwaitingApproval: return "A job is waiting for you"
        case .meetingStartingSoon: return "A meeting starts soon"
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
    /// Sends the composer's draft; false when it wasn't sent (empty, or the
    /// microphone is recording), so the draft stays.
    let sendTypedMessage: (String) -> Bool
    let readAloud: (ConversationEntry.ID) -> Void
    let stopAnswer: () -> Void
    let startNewChat: () -> Void
    /// Dismiss (or Esc) on a meeting heads-up card.
    let dismissMeetingHeadsUp: (MeetingHeadsUpGroup.ID) -> Void
    /// Esc in the composer: the shelf closes, keeping the draft.
    let dismiss: () -> Void
    /// The composer's field took the focus, so the shelf is now the user's
    /// (a shelf a job opened then stays when its cards go).
    let composerFocused: () -> Void
    /// The open shelf's measured size and the mode it was laid out in, so
    /// its window can follow it.
    let reportOpenContentMeasurement: (ShelfOpenContentMeasurement) -> Void
    /// The pointer entered or left the collapsed pill.
    let setPillHovered: (Bool) -> Void
}

/// The shelf's root view, hosted in `ShelfPanel`.
struct ShelfView: View {
    @ObservedObject var shelfState: ShelfState
    let shelfComposerState: ShelfComposerState
    @ObservedObject var jobsModel: JobsModel
    let agentSetupManager: AgentSetupManager
    let actions: ShelfActions

    /// Room around the content inside the black shelf hanging from the notch.
    private static let notchShelfContentPadding: CGFloat = 10
    /// How round the bottom of the notch shelf and pill are: about the
    /// roundness of the notch's own lower corners. The tops stay square:
    /// the pill fills the top of the screen and the open shelf hangs flush
    /// from the bottom of the menu bar strip.
    private static let notchShelfBottomCornerRadius: CGFloat = 14
    /// Between the conversation and the cards, and between entries.
    private static let sectionSpacing: CGFloat = 8

    @Environment(\.accessibilityReduceMotion) private var isReduceMotionEnabled

    /// Whether the shelf keeps the bottom of the conversation (the newest
    /// text, and the composer when expanded) in view as the last answer
    /// grows. True until the user scrolls it out of view; true again once
    /// they scroll back down. See `followConversationBottomIfScrolledThere`.
    @State private var isFollowingConversationBottom = true
    /// The bottom of the conversation in the scrolled content's own
    /// coordinates (it moves only as the content grows, never with scrolling).
    @State private var conversationBottomInContent: CGFloat = 0
    /// The scrolled content's top in the scroll view (it moves only as the
    /// user scrolls).
    @State private var scrolledContentTop: CGFloat = 0
    /// The height of the shelf's scroll view: what can be seen at once.
    @State private var scrollViewportHeight: CGFloat = 0
    /// Layout rounds fractional points, so "at the bottom" allows this much.
    private static let conversationBottomTolerance: CGFloat = 2
    private static let scrollViewCoordinateSpaceName = "shelfScrollView"
    private static let scrolledContentCoordinateSpaceName = "shelfScrolledContent"
    /// The bottom edge of the conversation, scrolled to while following it.
    private static let conversationBottomScrollIdentifier = "conversationBottom"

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
            widthLeftOfNotch: shelfState.pillWidthLeftOfNotch,
            widthRightOfNotch: shelfState.pillWidthRightOfNotch,
            bottomCornerRadius: Self.notchShelfBottomCornerRadius,
            action: actions.expand,
            setHovered: actions.setPillHovered
        )
    }

    // MARK: - Open shelf

    private var openShelf: some View {
        // Captured here, not read in the geometry closure, which isn't
        // main-actor isolated; a new mode or anchor makes a new value to
        // report.
        let measuredMode = shelfState.mode
        let isMeasuredNotchAnchored = shelfState.isNotchAnchored
        return ScrollViewReader { scrollViewProxy in
            ScrollView {
                VStack(alignment: .trailing, spacing: Self.sectionSpacing) {
                    if shelfState.mode != .collapsed {
                        conversation(scrollViewProxy: scrollViewProxy)
                            .transition(isReduceMotionEnabled ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                    if shelfState.mode == .expanded || !shelfState.isNotchAnchored {
                        meetingHeadsUpCards
                        jobCards
                    }
                }
                .padding(shelfState.isNotchAnchored ? Self.notchShelfContentPadding : 0)
                .fixedSize(horizontal: true, vertical: true)
                .coordinateSpace(.named(Self.scrolledContentCoordinateSpaceName))
                .onGeometryChange(for: ShelfOpenContentMeasurement.self) { [measuredMode, isMeasuredNotchAnchored] geometry in
                    ShelfOpenContentMeasurement(mode: measuredMode, isNotchAnchored: isMeasuredNotchAnchored, size: geometry.size)
                } action: { openContentMeasurement in
                    actions.reportOpenContentMeasurement(openContentMeasurement)
                }
                // The content's top in the scroll view moves only when it
                // scrolls (the content grows downwards), so this is where
                // the user scrolling away from the bottom, or back to it, is
                // seen; growth alone never stops the following.
                .onGeometryChange(for: CGFloat.self) { geometry in
                    geometry.frame(in: .named(Self.scrollViewCoordinateSpaceName)).minY
                } action: { scrolledContentTop in
                    followConversationBottomIfScrolledThere(scrolledContentTop: scrolledContentTop)
                }
            }
            .coordinateSpace(.named(Self.scrollViewCoordinateSpaceName))
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { newScrollViewportHeight in
                scrollViewportHeight = newScrollViewportHeight
            }
            // A legacy scroll bar (a mouse attached, or "Show scroll bars:
            // Always") would cover the cards' right edge; the wheel scrolls.
            .scrollIndicators(.never)
        }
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

    /// Follows the conversation's bottom when it's within the visible part of
    /// the scroll view (the user scrolled down to it, or it never left), and
    /// stops when the user scrolled it out of view. Telling "at the bottom"
    /// from the scroll offset needs `onScrollGeometryChange` (macOS 15), so
    /// it's derived from geometry macOS 14 reports: the content's top in the
    /// scroll view plus the conversation's bottom within the content.
    private func followConversationBottomIfScrolledThere(scrolledContentTop: CGFloat) {
        self.scrolledContentTop = scrolledContentTop
        let conversationBottomInScrollView = scrolledContentTop + conversationBottomInContent
        isFollowingConversationBottom = conversationBottomInScrollView <= scrollViewportHeight + Self.conversationBottomTolerance
    }

    /// The conversation growing (streaming text, its suggestions, a JOB line)
    /// scrolls down only once its bottom has gone below the visible part, and
    /// only while following. It never scrolls up: a user who scrolled down
    /// to the job cards below the conversation stays on them. No
    /// `defaultScrollAnchor(.bottom)`: the cards sit below the conversation
    /// in the same scroll view, so a bottom anchor would hold the cards in
    /// view, not the newest text.
    private func keepConversationBottomInViewIfFollowing(scrollViewProxy: ScrollViewProxy) {
        guard isFollowingConversationBottom, shelfState.mode != .collapsed else { return }
        let conversationBottomInScrollView = scrolledContentTop + conversationBottomInContent
        guard conversationBottomInScrollView > scrollViewportHeight + Self.conversationBottomTolerance else { return }
        scrollViewProxy.scrollTo(Self.conversationBottomScrollIdentifier, anchor: .bottom)
    }

    /// The composer's place in the scrolling shelf, scrolled to when the user
    /// asks for it or sends, since a long conversation can push it below
    /// the bottom of the screen.
    private static let composerScrollIdentifier = "composer"

    @ViewBuilder
    private func conversation(scrollViewProxy: ScrollViewProxy) -> some View {
        let isExpanded = shelfState.mode == .expanded
        let shownEntries = isExpanded
            ? shelfState.conversationTranscript.entries
            : Array(shelfState.conversationTranscript.entries.suffix(1))
        // The expanded shelf always has the composer; a peek needs an answer.
        if isExpanded || !shownEntries.isEmpty {
            VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                // Stop is the composer's button in the expanded shelf.
                if (isExpanded && !shownEntries.isEmpty) || (!isExpanded && isStopAvailable) {
                    conversationButtonRow
                }
                if isExpanded, let newConversationAgentDisplayName = shelfState.conversationTranscript.newConversationAgentDisplayName {
                    ShelfNewChatDivider(agentDisplayName: newConversationAgentDisplayName)
                }
                ForEach(shownEntries) { conversationEntry in
                    ShelfConversationEntryView(
                        conversationEntry: conversationEntry,
                        isReadAloudAvailable: !isStopAvailable,
                        sendSuggestion: actions.sendSuggestion,
                        readAloud: actions.readAloud
                    )
                }
                if isExpanded {
                    ShelfComposerView(
                        shelfComposerState: shelfComposerState,
                        agentSetupManager: agentSetupManager,
                        isAnswerInFlight: isStopAvailable,
                        isMicrophoneBusy: shelfState.isMicrophoneBusy,
                        sendTypedMessage: actions.sendTypedMessage,
                        stopAnswer: actions.stopAnswer,
                        dismiss: actions.dismiss,
                        composerFocused: actions.composerFocused,
                        scrollIntoView: {
                            scrollViewProxy.scrollTo(Self.composerScrollIdentifier, anchor: .bottom)
                        }
                    )
                    .id(Self.composerScrollIdentifier)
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
            // The conversation's bottom edge: where the shelf scrolls to while
            // following the newest text, and how far down it reaches.
            .overlay(alignment: .bottom) {
                Color.clear
                    .frame(height: 1)
                    .id(Self.conversationBottomScrollIdentifier)
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.frame(in: .named(Self.scrolledContentCoordinateSpaceName)).maxY
                    } action: { newConversationBottomInContent in
                        conversationBottomInContent = newConversationBottomInContent
                        keepConversationBottomInViewIfFollowing(scrollViewProxy: scrollViewProxy)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            // A click on the peek (not on one of its buttons) opens the whole
            // shelf. Only the peek has the gesture: in the expanded shelf it
            // would take the clicks meant for the composer's field.
            .contentShape(Rectangle())
            .gesture(
                TapGesture().onEnded { actions.expand() },
                including: shelfState.mode == .peek ? .all : .subviews
            )
        }
    }

    /// Thinking or speaking an answer, or showing one silently during a
    /// call: Stop has something to end.
    private var isStopAvailable: Bool {
        shelfState.voiceActivity == .thinking
            || shelfState.voiceActivity == .speaking
            || shelfState.isShowingSilentAnswer
    }

    private var conversationButtonRow: some View {
        HStack(spacing: 12) {
            if isStopAvailable && shelfState.mode != .expanded {
                JobCardTextButton(title: ShelfText.stop, accessibilityLabel: ShelfText.stopAccessibilityLabel, action: actions.stopAnswer)
            }
            Spacer(minLength: 0)
            if shelfState.mode == .expanded && !shelfState.conversationTranscript.entries.isEmpty {
                JobCardTextButton(title: ShelfText.newChat, accessibilityLabel: ShelfText.newChat, action: actions.startNewChat)
            }
        }
    }

    /// Soonest first, above the job cards: a meeting won't wait.
    private var meetingHeadsUpCards: some View {
        ForEach(shelfState.meetingHeadsUpCards) { meetingHeadsUpGroup in
            MeetingHeadsUpCardView(
                group: meetingHeadsUpGroup,
                areDetailsHiddenOnScreen: shelfState.areMeetingDetailsHiddenOnScreen,
                areDetailsHiddenFromVoiceOver: shelfState.mayAnotherAppHear,
                dismiss: { actions.dismissMeetingHeadsUp(meetingHeadsUpGroup.id) }
            )
            .transition(isReduceMotionEnabled ? .opacity : .move(edge: .trailing).combined(with: .opacity))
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

/// The collapsed shelf: black like the notch it hugs, with the status
/// beside it while there is one, on the side the window widened for
/// (`ShelfStatusGlyph.pillSide`). Hover brightens it (its window widens a
/// little so that shows); a click expands the shelf.
private struct ShelfPillButton: View {
    let statusGlyph: ShelfStatusGlyph?
    let notchWidth: CGFloat
    let widthLeftOfNotch: CGFloat
    let widthRightOfNotch: CGFloat
    let bottomCornerRadius: CGFloat
    let action: () -> Void
    let setHovered: (Bool) -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                glyph(on: .leftOfNotch)
                    .frame(width: widthLeftOfNotch)
                // The camera housing: nothing can be drawn there.
                Color.clear.frame(width: notchWidth)
                glyph(on: .rightOfNotch)
                    .frame(width: widthRightOfNotch)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                UnevenRoundedRectangle(bottomLeadingRadius: bottomCornerRadius, bottomTrailingRadius: bottomCornerRadius, style: .continuous)
                    .fill(isHovering ? Color(white: 0.16) : Color.black)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            self.isHovering = isHovering
            setHovered(isHovering)
        }
        .pointerCursor()
        .accessibilityLabel(ShelfText.pillLabel)
        .accessibilityValue(ShelfText.pillStatus(statusGlyph))
    }

    @ViewBuilder
    private func glyph(on pillSide: ShelfPillSide) -> some View {
        if let statusGlyph, statusGlyph.pillSide == pillSide {
            switch statusGlyph {
            case .listening:
                Image(systemName: "waveform").foregroundColor(DS.Colors.overlayCursorBlue)
            case .thinking:
                ProgressView().controlSize(.mini).tint(DS.Colors.textSecondary)
            case .speaking:
                Image(systemName: "speaker.wave.2.fill").foregroundColor(DS.Colors.overlayCursorBlue)
            case .jobAwaitingApproval:
                Circle().fill(DS.Colors.warning).frame(width: 8, height: 8)
            case .meetingStartingSoon:
                Image(systemName: "calendar").foregroundColor(DS.Colors.textPrimary)
            case .jobsWorking(let workingJobCount):
                Text("\(workingJobCount)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundColor(DS.Colors.textPrimary)
            }
        }
    }
}

// MARK: - Conversation entry

/// One message and its answer. The answer is plain, selectable text (never a
/// tag: it comes from the reply parser's displayable text), with Copy once
/// it has finished, and its suggestions as buttons that send their text.
private struct ShelfConversationEntryView: View {
    let conversationEntry: ConversationEntry
    /// False while an answer is in flight (thinking, speaking, or shown
    /// silently during a call, Read aloud's own included): Read aloud would
    /// end it, so it waits until Stop or the answer's end.
    let isReadAloudAvailable: Bool
    let sendSuggestion: (String) -> Void
    let readAloud: (ConversationEntry.ID) -> Void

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
                if let jobDirectiveOutcomeLine = conversationEntry.jobDirectiveOutcomeLine {
                    Text(jobDirectiveOutcomeLine)
                        .font(.system(size: 11))
                        .foregroundColor(DS.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    ShelfCopyButton(conversationEntryID: conversationEntry.id, answerText: conversationEntry.answerText)
                    // An answer that was spoken was already heard.
                    if isReadAloudAvailable && !conversationEntry.isAnswerSpoken && !conversationEntry.answerText.isEmpty {
                        JobCardTextButton(title: ShelfText.readAloud, accessibilityLabel: ShelfText.readAloudAccessibilityLabel) {
                            readAloud(conversationEntry.id)
                        }
                    }
                }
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
/// pointer leaves it or the entry changes, so there's no timer to clear it.
/// VoiceOver hears "Copied" as it happens and finds it as the button's
/// value. The copy isn't marked transient: the user asked for it.
private struct ShelfCopyButton: View {
    let conversationEntryID: ConversationEntry.ID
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
            NSAccessibility.post(
                element: NSApplication.shared,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: ShelfText.copied,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
        .accessibilityValue(isShowingCopied ? ShelfText.copied : "")
        .onHover { isHovering in
            if !isHovering {
                isShowingCopied = false
            }
        }
        .onChange(of: conversationEntryID) {
            isShowingCopied = false
        }
        .onChange(of: answerText) {
            isShowingCopied = false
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

/// A suggestion takes a click only once the pointer has entered it since it
/// appeared. It can drop down under a pointer resting where the user just
/// clicked in their own app, and the next click there was meant for that
/// app, not for a turn they never read. Measured on macOS 27.2: a view
/// appearing under a still pointer gets no hover, so only a real move onto
/// it counts. Only mouse clicks are checked: Space or Return with full
/// keyboard access and a VoiceOver press involve no pointer, so they send.
private struct ShelfSuggestionButton: View {
    let suggestedNextStep: String
    let action: () -> Void

    @State private var isHovering = false
    @State private var hasPointerEnteredSinceAppearing = false

    var body: some View {
        Button {
            let isMouseClick = NSApp.currentEvent?.type == .leftMouseUp
            guard !isMouseClick || hasPointerEnteredSinceAppearing else { return }
            action()
        } label: {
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
        .onHover { isHovering in
            self.isHovering = isHovering
            if isHovering {
                hasPointerEnteredSinceAppearing = true
            }
        }
        .pointerCursor()
        .accessibilityLabel(suggestedNextStep)
    }
}

// MARK: - New chat divider

/// Where the conversation began after New chat or an agent switch. It's the
/// transcript's own state (`newConversationAgentDisplayName`), not an entry.
private struct ShelfNewChatDivider: View {
    let agentDisplayName: String

    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(DS.Colors.borderSubtle).frame(height: 1)
            Text(ShelfText.newChatDivider(agentDisplayName: agentDisplayName))
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
                .fixedSize()
            Rectangle().fill(DS.Colors.borderSubtle).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Composer

/// "Message": a field that grows to a few lines, the agent-and-model menu
/// and one button that sends (Stop while an answer is in flight). Return
/// sends, Shift-Return adds a line, Esc closes the shelf and keeps the
/// draft. It takes the focus only when the user asked for it
/// (`ShelfComposerState.isFocusRequested`) or clicks it.
private struct ShelfComposerView: View {
    @ObservedObject var shelfComposerState: ShelfComposerState
    @ObservedObject var agentSetupManager: AgentSetupManager
    let isAnswerInFlight: Bool
    /// A push-to-talk press or a dictation holds the microphone: a message
    /// would be refused, so Send is dimmed (and Return does nothing, keeping
    /// the draft) until it's free.
    let isMicrophoneBusy: Bool
    let sendTypedMessage: (String) -> Bool
    let stopAnswer: () -> Void
    let dismiss: () -> Void
    let composerFocused: () -> Void
    let scrollIntoView: () -> Void

    /// The field grows with its text up to this many lines, then scrolls,
    /// so a long draft can't push the conversation off the shelf.
    private static let maximumVisibleLineCount = 6
    /// Leaves the Send button its room on the composer's row.
    private static let agentAndModelMenuMaximumWidth: CGFloat = 220

    @FocusState private var isMessageFieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(ShelfText.message, text: $shelfComposerState.draftText, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundColor(DS.Colors.textPrimary)
                .lineLimit(1...Self.maximumVisibleLineCount)
                .focused($isMessageFieldFocused)
                // Return. The field reports it only once an input method's
                // composition is committed, so Return there commits rather
                // than sends.
                .onSubmit(send)
                .onKeyPress(.return, phases: .down) { keyPress in
                    addLineForShiftReturn(keyPress)
                }
                .onExitCommand(perform: dismiss)
                .accessibilityLabel(ShelfText.message)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                        .fill(DS.Colors.surfaceHover)
                )

            HStack(spacing: 8) {
                PanelMenu(
                    selectedOptionDisplayName: AgentAndModelMenuContent.menuLabel(for: agentSetupManager),
                    maximumWidth: Self.agentAndModelMenuMaximumWidth
                ) {
                    AgentAndModelMenuContent(agentSetupManager: agentSetupManager)
                }
                .accessibilityLabel(ShelfText.agentAndModelAccessibilityLabel)
                .accessibilityValue(AgentAndModelMenuContent.menuLabel(for: agentSetupManager))

                Spacer(minLength: 0)

                primaryButton
            }
        }
        .onAppear(perform: takeRequestedFocus)
        .onChange(of: shelfComposerState.isFocusRequested) {
            takeRequestedFocus()
        }
        .onChange(of: isMessageFieldFocused) {
            shelfComposerState.isMessageFieldFocused = isMessageFieldFocused
            if isMessageFieldFocused {
                composerFocused()
            }
        }
        // A closed shelf's field takes no typing, whatever its focus was.
        .onDisappear {
            shelfComposerState.isMessageFieldFocused = false
        }
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch MessageComposerRules.primaryAction(isAnswerInFlight: isAnswerInFlight) {
        case .stop:
            JobCardTextButton(title: ShelfText.stop, accessibilityLabel: ShelfText.stopAccessibilityLabel, action: stopAnswer)
        case .send:
            ShelfComposerSendButton(
                isEnabled: !isMicrophoneBusy && MessageComposerRules.messageToSend(fromDraft: shelfComposerState.draftText) != nil,
                unavailableReason: isMicrophoneBusy ? ShelfText.sendUnavailableWhileMicrophoneBusy : nil,
                action: send
            )
        }
    }

    private func send() {
        if sendTypedMessage(shelfComposerState.draftText) {
            shelfComposerState.draftText = ""
            scrollIntoView()
        }
    }

    /// Shift-Return puts a line break at the insertion point (the field
    /// editor's own newline, so the caret and undo behave), instead of the
    /// field's default of sending. Measured on macOS 27.2: a vertical
    /// `TextField` sends on Return and on Shift-Return and adds a line on
    /// Option-Return; handling Shift-Return here keeps it from sending.
    /// During an input method's composition the key belongs to the input
    /// method.
    private func addLineForShiftReturn(_ keyPress: KeyPress) -> KeyPress.Result {
        guard keyPress.modifiers.contains(.shift),
              let fieldEditor = NSApp.keyWindow?.firstResponder as? NSTextView,
              !fieldEditor.hasMarkedText()
        else { return .ignored }
        fieldEditor.insertNewlineIgnoringFieldEditor(nil)
        return .handled
    }

    private func takeRequestedFocus() {
        guard shelfComposerState.isFocusRequested else { return }
        shelfComposerState.isFocusRequested = false
        isMessageFieldFocused = true
        scrollIntoView()
    }
}

/// Send, dimmed and inert while there's nothing to send or the microphone
/// is busy: no pointer or underline then, since a click would do nothing.
/// VoiceOver hears it dimmed, and why when the reason isn't plain to see.
private struct ShelfComposerSendButton: View {
    let isEnabled: Bool
    /// Why Send is dimmed when there's text to send, for VoiceOver.
    let unavailableReason: String?
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(ShelfText.send)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isEnabled ? (isHovering ? DS.Colors.textPrimary : DS.Colors.blue400) : DS.Colors.textTertiary)
                .underline(isEnabled && isHovering)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .pointerCursor(isEnabled: isEnabled)
        .accessibilityLabel(ShelfText.sendAccessibilityLabel)
        .accessibilityValue(unavailableReason ?? "")
    }
}
