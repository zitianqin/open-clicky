//
//  ShelfPanelManager.swift
//  OpenClicky
//
//  The shelf: one borderless, non-activating panel that hangs from the
//  notch (or sits at the top right of a screen without one) and holds the
//  latest answer with its suggestions, the conversation with its message
//  composer, the meeting heads-up cards and the background-job cards. The
//  package's `ShelfGeometry` places it and `ShelfPresentation` decides how
//  much of it shows; this owns the window, the screen it's on, the outside
//  click monitor and the events that move the shelf between its modes.
//

import AppKit
import Combine
import OpenClickyCore
import os
import SwiftUI

/// A non-activating panel that can still become key, so a click on the
/// shelf gives its buttons the keyboard (Tab, Esc) and lets answer text be
/// selected, without activating OpenClicky or taking the menu bar from the
/// app in front. Only a click on the pill or the peek makes it key.
private final class ShelfPanel: NSPanel {
    /// Esc while the shelf has the keyboard and nothing in it took the key
    /// (a focused card's own Esc dismisses that card first).
    var escapePressed: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        escapePressed?()
    }
}

/// What the shelf view lays out, decided here from the package's
/// `ShelfPresentation` and `ShelfGeometry`.
@MainActor
final class ShelfState: ObservableObject {
    @Published fileprivate(set) var mode: ShelfMode = .hidden
    @Published fileprivate(set) var statusGlyph: ShelfStatusGlyph?
    /// The screen's notch width (zero without one), kept clear in the pill.
    @Published fileprivate(set) var notchWidth: CGFloat = 0
    /// How far the pill's window reaches into the menu bar left and right
    /// of the notch (`ShelfGeometry.collapsedPillFrame`), so its glyphs sit
    /// beside the notch rather than in it.
    @Published fileprivate(set) var pillWidthLeftOfNotch: CGFloat = 0
    @Published fileprivate(set) var pillWidthRightOfNotch: CGFloat = 0
    @Published fileprivate(set) var isNotchAnchored = false
    /// `CompanionManager.conversationTranscript`, mirrored here so the shelf
    /// re-renders for the conversation and voice activity only, not for
    /// every change the manager publishes (the microphone level, say).
    @Published fileprivate(set) var conversationTranscript = ConversationTranscript()
    @Published fileprivate(set) var voiceActivity = ShelfVoiceActivity.idle
    /// An answer is on screen in the overlay's caption instead of spoken
    /// (`AnswerSpeechRouter.silentAnswerText`): Stop has it to clear.
    @Published fileprivate(set) var isShowingSilentAnswer = false
    /// A push-to-talk press or a dictation holds the microphone, so a typed
    /// message would be refused: Send is dimmed.
    @Published fileprivate(set) var isMicrophoneBusy = false
    /// `MeetingHeadsUpScheduler.cards`, soonest first.
    @Published fileprivate(set) var meetingHeadsUpCards: [MeetingHeadsUpGroup] = []
    /// `MicrophoneUseMonitor.mayAnotherAppHearPublisher`: another app is
    /// using the microphone, or OpenClicky can't tell. VoiceOver's voice
    /// reaches a call's microphone whatever windows show, so meeting cards
    /// hide titles and locations from VoiceOver while this holds.
    @Published fileprivate(set) var mayAnotherAppHear = false
    /// `mayAnotherAppHear` while windows show in screen recordings: the user
    /// may be sharing their screen, so meeting cards also hide titles and
    /// locations from view (Revision 1 item 7). Follows both live.
    @Published fileprivate(set) var areMeetingDetailsHiddenOnScreen = false
}

/// The composer's draft and focus, apart from `ShelfState` so typing
/// re-renders the composer alone. The draft lives here, in memory only,
/// rather than in the view: closing the shelf (Esc, a click outside) drops
/// the composer's view but keeps what the user was typing.
@MainActor
final class ShelfComposerState: ObservableObject {
    @Published var draftText = ""
    /// Set when the user asked for the composer (a click on the pill or the
    /// peek, the Message button, the Open Message shortcut); the composer
    /// takes the focus when it sees it, on appearing or at once, and clears it.
    @Published var isFocusRequested = false
    /// Whether the message field has SwiftUI's focus, kept by the composer
    /// (not published: only read, when a routine's Settings would open).
    var isMessageFieldFocused = false
}

/// The open shelf's content size as SwiftUI laid it out, and the mode and
/// anchor it was laid out for, so a size measured for one layout is never
/// used for another (a peek shown at the expanded shelf's size).
nonisolated struct ShelfOpenContentMeasurement: Equatable, Sendable {
    let mode: ShelfMode
    let isNotchAnchored: Bool
    let size: CGSize
}

@MainActor
final class ShelfPanelManager {
    /// Above the menu bar (`.mainMenu`), so on a notch screen the pill can
    /// draw over the menu bar strip beside the notch while it shows a status
    /// (the open shelf hangs below the strip), and above app windows. The
    /// menu panel (`.popUpMenu`) opens over it, and the cursor overlay
    /// (`.screenSaver`) flies over both.
    private static let shelfWindowLevel = NSWindow.Level.statusBar

    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "ShelfPanelManager")

    private let companionManager: CompanionManager
    private let jobsModel: JobsModel
    private let shelfState = ShelfState()
    private let shelfComposerState = ShelfComposerState()
    private var shelfPresentation = ShelfPresentation()
    private var panel: ShelfPanel?
    private var hostingView: NSView?
    /// The screen the shelf lives on and its metrics, re-read on every screen change.
    private var shelfScreenMetrics: ShelfScreenMetrics?
    /// The open shelf's content size, as SwiftUI last laid it out, for the
    /// mode and anchor it was laid out in. Reset whenever either changes.
    private var openContentMeasurement: ShelfOpenContentMeasurement?
    /// True while `updateShelf` has SwiftUI lay out a new mode: the
    /// measurement it reports is placed once, by `updateShelf` itself.
    private var isLayingOutNewMode = false
    /// The pointer is over the collapsed pill, which then widens a little
    /// so it can be seen (`ShelfGeometry.pillHoverWidthBesideNotch`).
    private var isPillHovered = false
    private var stackedJobCards: [JobCardPresentation] = []
    private var cancellables = Set<AnyCancellable>()
    private var screenParametersObserver: NSObjectProtocol?
    private var outsideClickMonitor: Any?

    init(companionManager: CompanionManager, jobsModel: JobsModel) {
        self.companionManager = companionManager
        self.jobsModel = jobsModel
        // The composer takes typing only while its field has the focus and
        // the shelf is the key window (a click elsewhere leaves the field's
        // focus set but sends keys to the other window).
        companionManager.isShelfComposerTakingTyping = { [weak self] in
            guard let self, let panel = self.panel else { return false }
            return panel.isKeyWindow && self.shelfComposerState.isMessageFieldFocused
        }
        createPanel()
        readShelfScreen()

        // `@Published` emits before the property changes, so each sink uses
        // the value it's given, never the model's property.
        jobsModel.$stackedJobCards
            .removeDuplicates()
            .sink { [weak self] stackedJobCards in
                self?.stackedJobCardsDidChange(stackedJobCards)
            }
            .store(in: &cancellables)
        companionManager.$conversationTranscript
            .removeDuplicates()
            .sink { [weak self] conversationTranscript in
                self?.shelfState.conversationTranscript = conversationTranscript
                self?.updateShelf()
            }
            .store(in: &cancellables)
        companionManager.$voiceState
            .map(Self.shelfVoiceActivity(for:))
            .removeDuplicates()
            .sink { [weak self] voiceActivity in
                self?.shelfState.voiceActivity = voiceActivity
                self?.updateShelf()
            }
            .store(in: &cancellables)
        companionManager.answerSpeechRouter.$silentAnswerText
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] isShowingSilentAnswer in
                self?.shelfState.isShowingSilentAnswer = isShowingSilentAnswer
            }
            .store(in: &cancellables)
        companionManager.meetingHeadsUpScheduler.$cards
            .removeDuplicates()
            .sink { [weak self] meetingHeadsUpCards in
                self?.meetingHeadsUpCardsDidChange(meetingHeadsUpCards)
            }
            .store(in: &cancellables)
        // Fails closed: while the monitor can't tell, the user may still be
        // in a call, so details stay hidden. Only windows that show in
        // screen recordings can reach the call's screen share; VoiceOver's
        // voice reaches its microphone either way.
        companionManager.microphoneUseMonitor.mayAnotherAppHearPublisher
            .combineLatest(companionManager.$isShownInScreenRecordings)
            .sink { [weak self] mayAnotherAppHear, isShownInScreenRecordings in
                guard let self else { return }
                if shelfState.mayAnotherAppHear != mayAnotherAppHear {
                    shelfState.mayAnotherAppHear = mayAnotherAppHear
                }
                let areMeetingDetailsHiddenOnScreen = mayAnotherAppHear && isShownInScreenRecordings
                if shelfState.areMeetingDetailsHiddenOnScreen != areMeetingDetailsHiddenOnScreen {
                    shelfState.areMeetingDetailsHiddenOnScreen = areMeetingDetailsHiddenOnScreen
                }
            }
            .store(in: &cancellables)
        companionManager.isMicrophoneBusyForShelfInteractionsPublisher
            .sink { [weak self] isMicrophoneBusy in
                self?.shelfState.isMicrophoneBusy = isMicrophoneBusy
            }
            .store(in: &cancellables)
        jobsModel.cardShowRequests
            .sink { [weak self] in
                self?.handle(.jobCardShowRequested)
            }
            .store(in: &cancellables)
        companionManager.shelfEvents
            .sink { [weak self] shelfEvent in
                if shelfEvent == .messageComposerRequested {
                    self?.openComposerForTyping(by: shelfEvent)
                } else {
                    self?.handle(shelfEvent)
                }
            }
            .store(in: &cancellables)
        companionManager.$isShownInScreenRecordings
            .sink { [weak self] isShownInScreenRecordings in
                self?.panel?.sharingType = CompanionManager.windowSharingType(isShownInScreenRecordings: isShownInScreenRecordings)
            }
            .store(in: &cancellables)

        // Screens added, removed or rearranged (the lid closed, a display
        // plugged in), or the menu bar or Dock resized: the shelf's screen,
        // notch and room may all have changed.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.readShelfScreen()
                self?.updateShelf()
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    private static func shelfVoiceActivity(for voiceState: CompanionVoiceState) -> ShelfVoiceActivity {
        switch voiceState {
        case .idle: return .idle
        case .listening, .dictating, .dictatingHandsFree: return .listening
        case .processing: return .thinking
        case .responding: return .speaking
        }
    }

    private func createPanel() {
        let shelfView = ShelfView(
            shelfState: shelfState,
            shelfComposerState: shelfComposerState,
            jobsModel: jobsModel,
            agentSetupManager: companionManager.agentSetupManager,
            actions: ShelfActions(
                expand: { [weak self] in self?.openComposerForTyping(by: .pillClicked) },
                sendSuggestion: { [weak self] suggestedNextStep in self?.companionManager.sendSuggestion(suggestedNextStep) },
                sendTypedMessage: { [weak self] draftText in self?.companionManager.sendTypedMessage(draftText) ?? false },
                readAloud: { [weak self] conversationEntryID in self?.companionManager.readAloud(conversationEntryID) },
                stopAnswer: { [weak self] in self?.companionManager.stopAnswer() },
                startNewChat: { [weak self] in self?.companionManager.startNewChat() },
                dismissMeetingHeadsUp: { [weak self] meetingHeadsUpCardID in
                    self?.companionManager.meetingHeadsUpScheduler.dismissCard(withID: meetingHeadsUpCardID)
                },
                dismiss: { [weak self] in self?.dismissShelf() },
                composerFocused: { [weak self] in self?.handle(.composerFocused) },
                reportOpenContentMeasurement: { [weak self] openContentMeasurement in
                    self?.openContentMeasurementDidChange(openContentMeasurement)
                },
                setPillHovered: { [weak self] isPillHovered in
                    self?.pillHoverDidChange(isPillHovered)
                }
            )
        )
        // Pinned to the top of whatever frame the shelf is given.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        let hostingView = NSHostingView(rootView: shelfView)
        // The frame comes from `ShelfGeometry`, never from SwiftUI's ideal size.
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear

        let shelfPanel = ShelfPanel(
            contentRect: NSRect(x: 0, y: 0, width: JobCardStackView.cardWidth, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        shelfPanel.level = Self.shelfWindowLevel
        // Every Space, over full-screen apps, and not moved by Mission
        // Control: the shelf belongs to the notch, not to a Space.
        shelfPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        // Any click on the shelf makes it key (as the cards' panel did), so
        // Tab and text selection work once the user is in it; opening on its
        // own never does (`orderFrontRegardless` only).
        shelfPanel.becomesKeyOnlyIfNeeded = false
        shelfPanel.isOpaque = false
        shelfPanel.backgroundColor = .clear
        shelfPanel.hasShadow = false
        shelfPanel.hidesOnDeactivate = false
        shelfPanel.isExcludedFromWindowsMenu = true
        shelfPanel.isMovableByWindowBackground = false
        shelfPanel.contentView = hostingView
        self.hostingView = hostingView
        shelfPanel.escapePressed = { [weak self] in
            self?.dismissShelf()
        }
        panel = shelfPanel
    }

    /// The notched built-in screen while it's attached and awake (D5: one
    /// stable home, even with an external display as the main one), else the
    /// menu-bar screen.
    private func readShelfScreen() {
        let shelfScreen = NSScreen.screens.first(where: { ShelfPanelManager.screenMetrics(of: $0).notchRect != nil })
            ?? NSScreen.screens.first
        shelfScreenMetrics = shelfScreen.map(Self.screenMetrics(of:))
    }

    private static func screenMetrics(of screen: NSScreen) -> ShelfScreenMetrics {
        ShelfScreenMetrics(
            frame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTopInset: screen.safeAreaInsets.top,
            auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea
        )
    }

    // MARK: - Events

    private func stackedJobCardsDidChange(_ newStackedJobCards: [JobCardPresentation]) {
        stackedJobCards = newStackedJobCards
        shelfPresentation.handle(.jobCardsChanged(newStackedJobCards))
        updateShelf()
    }

    /// A new card drops the shelf down, unless OpenClicky is keeping quiet
    /// during a call: then only the pill's glyph shows it.
    private func meetingHeadsUpCardsDidChange(_ newMeetingHeadsUpCards: [MeetingHeadsUpGroup]) {
        shelfState.meetingHeadsUpCards = newMeetingHeadsUpCards
        shelfPresentation.handle(.meetingHeadsUpCardsChanged(
            cardIDs: Set(newMeetingHeadsUpCards.map(\.id)),
            isKeepingQuiet: companionManager.answerSpeechRouter.isKeepingQuiet
        ))
        updateShelf()
    }

    private func openContentMeasurementDidChange(_ newOpenContentMeasurement: ShelfOpenContentMeasurement) {
        openContentMeasurement = newOpenContentMeasurement
        guard !isLayingOutNewMode else { return }
        placePanel()
    }

    private func pillHoverDidChange(_ newIsPillHovered: Bool) {
        guard isPillHovered != newIsPillHovered else { return }
        isPillHovered = newIsPillHovered
        placePanel()
    }

    /// Esc or a click outside. A silent (typed) answer still streaming stays
    /// as a peek, since it's never spoken and would otherwise go on with
    /// nothing on screen. Dismissing always gives the keyboard back: a peek
    /// left behind is ordered out first, so the app the user was in takes
    /// their typing again, and `placePanel` brings it back without making it
    /// key (it does that only for a shelf that is closing, and a peek is open).
    private func dismissShelf() {
        let latestConversationEntry = shelfState.conversationTranscript.entries.last
        let isUnspokenAnswerStreaming = latestConversationEntry.map { conversationEntry in
            conversationEntry.state == .streaming && !conversationEntry.isAnswerSpoken
        } ?? false
        if isUnspokenAnswerStreaming, let panel, panel.isKeyWindow {
            panel.orderOut(nil)
        }
        handle(.dismissRequested(isUnspokenAnswerStreaming: isUnspokenAnswerStreaming))
    }

    private func handle(_ shelfEvent: ShelfEvent) {
        shelfPresentation.handle(shelfEvent)
        updateShelf()
    }

    /// A click on the pill or the peek, the Message button or the Open
    /// Message shortcut: the only times the shelf takes the keyboard, with
    /// the composer focused. Opening on its own (a job needing the user)
    /// never does, so it can't take typing from the app the user is in.
    /// The panel is non-activating, so the app in front keeps its menu bar.
    private func openComposerForTyping(by userRequestEvent: ShelfEvent) {
        handle(userRequestEvent)
        // Taking the keyboard for a shelf that didn't open would send the
        // user's typing to an invisible panel.
        guard shelfState.mode == .expanded, let panel else { return }
        panel.makeKey()
        // Measured in a scratch app on macOS 27.2: `makeKey` on this kind of
        // panel from a timer, a Carbon hot key and a click in another
        // OpenClicky panel each made it key and it took typing. Should it
        // ever not, the user's typing goes to the app in front, so say so.
        if !panel.isKeyWindow {
            Self.logger.fault("The shelf didn't become key for the composer; typing goes to the app in front")
        }
        shelfComposerState.isFocusRequested = true
    }

    // MARK: - Window

    /// Re-derives the mode and status from the latest inputs, then shows,
    /// hides or re-places the window for them.
    private func updateShelf() {
        guard let shelfScreenMetrics else {
            panel?.orderOut(nil)
            return
        }
        let mode = shelfPresentation.mode(anchor: ShelfGeometry.anchor(for: shelfScreenMetrics))
        let statusGlyph = ShelfPresentation.statusGlyph(
            voiceActivity: shelfState.voiceActivity,
            stackedJobCards: stackedJobCards,
            isMeetingStartingSoon: !shelfState.meetingHeadsUpCards.isEmpty
        )
        if shelfState.statusGlyph != statusGlyph { shelfState.statusGlyph = statusGlyph }
        let notchWidth = shelfScreenMetrics.notchRect?.width ?? 0
        if shelfState.notchWidth != notchWidth { shelfState.notchWidth = notchWidth }
        let isNotchAnchored = shelfScreenMetrics.notchRect != nil
        // A new mode, or a move between a notch and a screen edge, lays out
        // different content (the pill or the cards, black or not).
        let isContentChanging = shelfState.mode != mode || shelfState.isNotchAnchored != isNotchAnchored
        if shelfState.isNotchAnchored != isNotchAnchored { shelfState.isNotchAnchored = isNotchAnchored }
        if shelfState.mode != mode {
            // The pill is gone, so the pointer can't still be over it (its
            // view leaving reports no hover end).
            if mode != .collapsed { isPillHovered = false }
            shelfState.mode = mode
        }
        if isContentChanging {
            measureOpenContentForNewMode()
        }

        updateOutsideClickMonitor(isShelfOpen: mode == .peek || mode == .expanded)
        placePanel()
    }

    /// A new mode's content is laid out now, so its window is placed at its
    /// own size straight away, never at the last mode's (a peek flashing at
    /// the expanded shelf's size), and a shelf that isn't on screen yet (the
    /// first cards at the edge of a screen without a notch) has a size to
    /// be ordered in at. Measured on macOS 27.2: `layoutSubtreeIfNeeded` on
    /// the hosting view of an ordered-out panel runs SwiftUI's update and
    /// reports `onGeometryChange` before it returns, while `fittingSize`
    /// stays zero (the view is sized by its window, `sizingOptions` empty),
    /// so the window can't be sized from it. The measurement carries the
    /// mode and anchor, so it's reported even when the new content happens
    /// to be the same size as the old.
    private func measureOpenContentForNewMode() {
        openContentMeasurement = nil
        guard shelfState.mode != .hidden, let hostingView else { return }
        isLayingOutNewMode = true
        hostingView.layoutSubtreeIfNeeded()
        isLayingOutNewMode = false
    }

    /// Sets the window to the current mode's frame: the pill's on a notch
    /// screen, the open shelf's from its measured content otherwise. An
    /// open shelf with no measurement for its mode (none is expected, see
    /// `measureOpenContentForNewMode`) stays where it is until one arrives
    /// rather than show at a guessed size.
    private func placePanel() {
        guard let panel, let shelfScreenMetrics else { return }
        let shelfFrame: CGRect?
        switch shelfState.mode {
        case .hidden:
            shelfFrame = nil
        case .collapsed where shelfState.isNotchAnchored:
            shelfFrame = ShelfGeometry.collapsedPillFrame(on: shelfScreenMetrics, statusGlyph: shelfState.statusGlyph, isHovered: isPillHovered)
        case .collapsed, .peek, .expanded:
            if let openContentMeasurement,
               openContentMeasurement.mode == shelfState.mode,
               openContentMeasurement.isNotchAnchored == shelfState.isNotchAnchored,
               openContentMeasurement.size.height > 0 {
                shelfFrame = ShelfGeometry.openShelfFrame(on: shelfScreenMetrics, contentSize: openContentMeasurement.size, mode: shelfState.mode)
            } else {
                shelfFrame = nil
            }
        }
        if let shelfFrame, shelfState.mode == .collapsed, let notchRect = shelfScreenMetrics.notchRect {
            let pillWidthLeftOfNotch = notchRect.minX - shelfFrame.minX
            let pillWidthRightOfNotch = shelfFrame.maxX - notchRect.maxX
            if shelfState.pillWidthLeftOfNotch != pillWidthLeftOfNotch { shelfState.pillWidthLeftOfNotch = pillWidthLeftOfNotch }
            if shelfState.pillWidthRightOfNotch != pillWidthRightOfNotch { shelfState.pillWidthRightOfNotch = pillWidthRightOfNotch }
        }
        guard let shelfFrame else {
            if shelfState.mode == .hidden {
                panel.orderOut(nil)
            }
            return
        }
        // Closing a shelf the user clicked into hands the keyboard back to
        // the app in front: ordering a key panel out returns key status to
        // that app's window, which `resignKey` alone wouldn't.
        let isOpen = shelfState.mode == .peek || shelfState.mode == .expanded
        if panel.isKeyWindow && !isOpen {
            panel.orderOut(nil)
        }
        if panel.frame != shelfFrame {
            panel.setFrame(shelfFrame, display: true)
        }
        if !panel.isVisible {
            // Never made key here: opening on its own mustn't take the
            // keyboard from the app the user is typing in.
            panel.orderFrontRegardless()
        }
    }

    // MARK: - Outside clicks

    /// While the shelf is open, a click anywhere outside it (in another app;
    /// a global monitor sees no clicks in OpenClicky's own windows, such as
    /// the menu panel) closes it, the menu panel's pattern.
    private func updateOutsideClickMonitor(isShelfOpen: Bool) {
        if isShelfOpen, outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let panel = self.panel else { return }
                    guard !panel.frame.contains(NSEvent.mouseLocation) else { return }
                    self.dismissShelf()
                }
            }
        } else if !isShelfOpen, let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }
}
