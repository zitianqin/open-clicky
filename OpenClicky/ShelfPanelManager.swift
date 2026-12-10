//
//  ShelfPanelManager.swift
//  OpenClicky
//
//  The shelf: one borderless, non-activating panel that hangs from the
//  notch (or sits at the top right of a screen without one) and holds the
//  latest answer with its suggestions and the background-job cards. The
//  package's `ShelfGeometry` places it and `ShelfPresentation` decides how
//  much of it shows; this owns the window, the screen it's on, the outside
//  click monitor and the events that move the shelf between its modes.
//

import AppKit
import Combine
import OpenClickyCore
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
    /// How far down the open shelf's content starts (under the notch).
    @Published fileprivate(set) var contentTopInset: CGFloat = 0
    @Published fileprivate(set) var isNotchAnchored = false
    /// `CompanionManager.conversationTranscript`, mirrored here so the shelf
    /// re-renders for the conversation and voice activity only, not for
    /// every change the manager publishes (the microphone level, say).
    @Published fileprivate(set) var conversationTranscript = ConversationTranscript()
    @Published fileprivate(set) var voiceActivity = ShelfVoiceActivity.idle
}

@MainActor
final class ShelfPanelManager {
    /// Above the menu bar (`.mainMenu`), so on a notch screen the shelf draws
    /// over the menu bar strip beside the notch, and above app windows. The
    /// menu panel (`.popUpMenu`) opens over it, and the cursor overlay
    /// (`.screenSaver`) flies over both.
    private static let shelfWindowLevel = NSWindow.Level.statusBar

    private let companionManager: CompanionManager
    private let jobsModel: JobsModel
    private let shelfState = ShelfState()
    private var shelfPresentation = ShelfPresentation()
    private var panel: ShelfPanel?
    /// The screen the shelf lives on and its metrics, re-read on every screen change.
    private var shelfScreenMetrics: ShelfScreenMetrics?
    /// The open shelf's content size, as SwiftUI last laid it out.
    private var openContentSize: CGSize = .zero
    private var stackedJobCards: [JobCardPresentation] = []
    private var cancellables = Set<AnyCancellable>()
    private var screenParametersObserver: NSObjectProtocol?
    private var outsideClickMonitor: Any?

    init(companionManager: CompanionManager, jobsModel: JobsModel) {
        self.companionManager = companionManager
        self.jobsModel = jobsModel
        createPanel()
        readShelfScreen()

        // `@Published` emits before the property changes, so each sink uses
        // the value it's given, never the model's property.
        jobsModel.$jobRecordsByJobID
            .sink { [weak self] jobRecordsByJobID in
                self?.jobRecordsDidChange(Array(jobRecordsByJobID.values))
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
        jobsModel.cardShowRequests
            .sink { [weak self] in
                self?.handle(.jobCardShowRequested)
            }
            .store(in: &cancellables)
        companionManager.shelfEvents
            .sink { [weak self] shelfEvent in
                self?.handle(shelfEvent)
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
        case .listening, .dictating: return .listening
        case .processing: return .thinking
        case .responding: return .speaking
        }
    }

    private func createPanel() {
        let shelfView = ShelfView(
            shelfState: shelfState,
            jobsModel: jobsModel,
            actions: ShelfActions(
                expand: { [weak self] in self?.expandFromClick() },
                sendSuggestion: { [weak self] suggestedNextStep in self?.companionManager.sendSuggestion(suggestedNextStep) },
                stopAnswer: { [weak self] in self?.companionManager.stopAnswer() },
                startNewChat: { [weak self] in self?.companionManager.startNewChat() },
                reportOpenContentSize: { [weak self] newOpenContentSize in
                    self?.openContentSize = newOpenContentSize
                    self?.placePanel()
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
        shelfPanel.escapePressed = { [weak self] in
            self?.handle(.dismissRequested)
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

    private func jobRecordsDidChange(_ jobRecords: [JobRecord]) {
        stackedJobCards = JobCardPresentation.stackedCards(from: jobRecords)
        shelfPresentation.handle(.jobCardsChanged(stackedJobCards))
        updateShelf()
    }

    private func handle(_ shelfEvent: ShelfEvent) {
        shelfPresentation.handle(shelfEvent)
        updateShelf()
    }

    /// A click on the pill or the peek: the only time the shelf takes the
    /// keyboard. Opening on its own (a job needing the user) never does,
    /// so it can't take typing from the app the user is in.
    private func expandFromClick() {
        handle(.pillClicked)
        panel?.makeKey()
    }

    // MARK: - Window

    /// Re-derives the mode and status from the latest inputs, then shows,
    /// hides or re-places the window for them.
    private func updateShelf() {
        guard let shelfScreenMetrics else {
            panel?.orderOut(nil)
            return
        }
        let shelfAnchor = ShelfGeometry.anchor(for: shelfScreenMetrics)
        let hasConversation = !shelfState.conversationTranscript.entries.isEmpty
        let mode = shelfPresentation.mode(anchor: shelfAnchor, hasConversation: hasConversation, hasJobCards: !stackedJobCards.isEmpty)
        let statusGlyph = ShelfPresentation.statusGlyph(voiceActivity: shelfState.voiceActivity, stackedJobCards: stackedJobCards)
        if shelfState.mode != mode { shelfState.mode = mode }
        if shelfState.statusGlyph != statusGlyph { shelfState.statusGlyph = statusGlyph }
        let notchWidth = shelfScreenMetrics.notchRect?.width ?? 0
        if shelfState.notchWidth != notchWidth { shelfState.notchWidth = notchWidth }
        let contentTopInset = ShelfGeometry.contentTopInset(on: shelfScreenMetrics)
        if shelfState.contentTopInset != contentTopInset { shelfState.contentTopInset = contentTopInset }
        let isNotchAnchored = shelfScreenMetrics.notchRect != nil
        if shelfState.isNotchAnchored != isNotchAnchored { shelfState.isNotchAnchored = isNotchAnchored }

        updateOutsideClickMonitor(isShelfOpen: mode == .peek || mode == .expanded)
        placePanel()
    }

    /// Sets the window to the current mode's frame: the pill's on a notch
    /// screen, the open shelf's from its measured content otherwise. An
    /// open shelf waits for its first measurement rather than show at a
    /// guessed size.
    private func placePanel() {
        guard let panel, let shelfScreenMetrics else { return }
        let shelfFrame: CGRect?
        switch shelfState.mode {
        case .hidden:
            shelfFrame = nil
        case .collapsed where shelfState.isNotchAnchored:
            shelfFrame = ShelfGeometry.collapsedPillFrame(on: shelfScreenMetrics, isShowingStatus: shelfState.statusGlyph != nil)
        case .collapsed, .peek, .expanded:
            shelfFrame = openContentSize.height > 0
                ? ShelfGeometry.openShelfFrame(on: shelfScreenMetrics, contentSize: openContentSize)
                : nil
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
                    self.handle(.dismissRequested)
                }
            }
        } else if !isShelfOpen, let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }
}
