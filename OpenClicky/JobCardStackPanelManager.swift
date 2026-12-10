//
//  JobCardStackPanelManager.swift
//  OpenClicky
//
//  The borderless panel that holds the background-job cards, pinned to the
//  top-right corner of the menu-bar screen. Shown while at least one card
//  isn't dismissed, never made key by OpenClicky (it only becomes key when
//  the user clicks it, so Tab and text selection work), and hidden from
//  screen recordings with the other OpenClicky windows.
//

import AppKit
import Combine
import OpenClickyCore
import SwiftUI

/// A non-activating panel that can still become key when clicked, so its
/// buttons join the keyboard loop and the brief's text can be selected.
private final class JobCardStackPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The panel's content: the thin wrapper that reads the cards from
/// `JobsModel` for `JobCardStackView`. The stack scrolls once it's taller
/// than `maximumCardStackHeight` (the screen allows), and otherwise fits its
/// content, whose height it reports so the panel can follow.
private struct JobCardStackPanelContent: View {
    @ObservedObject var jobsModel: JobsModel
    let maximumCardStackHeight: CGFloat
    let reportCardStackHeight: (CGFloat) -> Void

    /// The cards' own height, as SwiftUI last laid them out.
    @State private var cardStackContentHeight: CGFloat = 0

    var body: some View {
        let jobsModel = jobsModel
        let (visibleCards, hiddenCardCount) = jobsModel.cardStack
        ScrollView {
            JobCardStackView(
                visibleCards: visibleCards,
                hiddenCardCount: hiddenCardCount,
                isCardStackExpanded: jobsModel.isCardStackExpanded,
                actions: JobCardStackActions(
                    perform: { jobCardAction, jobID in
                        jobsModel.perform(jobCardAction, on: jobID)
                    },
                    revealOutputFile: { reportedPath, jobID in
                        jobsModel.revealOutputFile(reportedPath: reportedPath, of: jobID)
                    },
                    setCardStackExpanded: { isExpanded in
                        jobsModel.setCardStackExpanded(isExpanded)
                    }
                )
            )
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { newCardStackContentHeight in
                cardStackContentHeight = newCardStackContentHeight
            }
        }
        // A legacy scroll bar (shown with a mouse attached, or "Show scroll
        // bars: Always") would take its width from the cards and cover their
        // right edge and buttons; the stack scrolls with the wheel or trackpad.
        .scrollIndicators(.never)
        .frame(width: JobCardStackView.cardWidth, height: min(cardStackContentHeight, maximumCardStackHeight))
        .fixedSize(horizontal: false, vertical: true)
        // The panel re-fits as cards and lines come and go (the menu panel's pattern).
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.height
        } action: { newCardStackHeight in
            reportCardStackHeight(newCardStackHeight)
        }
    }
}

@MainActor
final class JobCardStackPanelManager {
    /// Below the menu-bar panel (`.floating`), so the panel opens over the
    /// cards, and above ordinary app windows, so a card asking for approval
    /// isn't buried. The cursor overlay (`.screenSaver`) flies over both.
    private static let cardStackWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
    /// Gap between the cards and the screen's top and right edges (below
    /// the menu bar), the same as the menu panel keeps under its icon.
    private static let screenEdgeMargin: CGFloat = 12

    private let jobsModel: JobsModel
    private var panel: JobCardStackPanel?
    private var hostingView: NSHostingView<JobCardStackPanelContent>?
    /// The stack's height as SwiftUI last laid it out (at most the screen's).
    private var cardStackHeight: CGFloat = 0
    private var cardVisibilityCancellable: AnyCancellable?
    private var screenRecordingVisibilityCancellable: AnyCancellable?
    private var screenParametersObserver: NSObjectProtocol?

    init(jobsModel: JobsModel, isShownInScreenRecordingsPublisher: Published<Bool>.Publisher) {
        self.jobsModel = jobsModel
        createPanel()

        // `@Published` emits before the property changes, so the emitted
        // records are used, not the model's.
        cardVisibilityCancellable = jobsModel.$jobRecordsByJobID
            .map { jobRecordsByJobID in
                !JobCardPresentation.cardStack(from: Array(jobRecordsByJobID.values)).visibleCards.isEmpty
            }
            .removeDuplicates()
            .sink { [weak self] isAnyCardVisible in
                self?.setPanelShown(isAnyCardVisible)
            }

        screenRecordingVisibilityCancellable = isShownInScreenRecordingsPublisher
            .sink { [weak self] isShownInScreenRecordings in
                self?.panel?.sharingType = CompanionManager.windowSharingType(isShownInScreenRecordings: isShownInScreenRecordings)
            }

        // Screens added, removed or rearranged, or the Dock or menu bar
        // resized: the corner may have moved, and the room for the stack
        // may have changed.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updatePanelContent()
                self?.positionPanelInTopRightCorner()
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    private func createPanel() {
        let hostingView = NSHostingView(rootView: makePanelContent())
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        self.hostingView = hostingView

        let cardStackPanel = JobCardStackPanel(
            contentRect: NSRect(x: 0, y: 0, width: JobCardStackView.cardWidth, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        cardStackPanel.level = Self.cardStackWindowLevel
        cardStackPanel.isOpaque = false
        cardStackPanel.backgroundColor = .clear
        cardStackPanel.hasShadow = true
        cardStackPanel.hidesOnDeactivate = false
        cardStackPanel.isExcludedFromWindowsMenu = true
        cardStackPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        cardStackPanel.isMovableByWindowBackground = false
        cardStackPanel.contentView = hostingView
        panel = cardStackPanel
    }

    private func makePanelContent() -> JobCardStackPanelContent {
        JobCardStackPanelContent(
            jobsModel: jobsModel,
            maximumCardStackHeight: maximumCardStackHeight(),
            reportCardStackHeight: { [weak self] newCardStackHeight in
                self?.cardStackHeight = newCardStackHeight
                self?.positionPanelInTopRightCorner()
            }
        )
    }

    /// Gives the content the current screen's room for the stack.
    private func updatePanelContent() {
        hostingView?.rootView = makePanelContent()
    }

    /// The menu-bar screen's visible height less the margins above and below
    /// the stack; past it the cards scroll. Zero with no screen (none to show on).
    private func maximumCardStackHeight() -> CGFloat {
        guard let menuBarScreen = NSScreen.screens.first else { return 0 }
        return max(0, menuBarScreen.visibleFrame.height - 2 * Self.screenEdgeMargin)
    }

    private func setPanelShown(_ isShown: Bool) {
        guard let panel else { return }
        if isShown {
            positionPanelInTopRightCorner()
            // Never made key or activated: a card appearing mustn't take the
            // keyboard from the app the user is typing in.
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    /// The top-right corner of the menu-bar screen (`NSScreen.screens.first`,
    /// the one with the menu bar), inside its visible frame so the cards
    /// stay clear of the menu bar and the Dock.
    private func positionPanelInTopRightCorner() {
        guard let panel, let menuBarScreen = NSScreen.screens.first, cardStackHeight > 0 else { return }
        let visibleFrame = menuBarScreen.visibleFrame
        let panelHeight = min(cardStackHeight, maximumCardStackHeight())
        panel.setFrame(
            NSRect(
                x: visibleFrame.maxX - JobCardStackView.cardWidth - Self.screenEdgeMargin,
                y: visibleFrame.maxY - panelHeight - Self.screenEdgeMargin,
                width: JobCardStackView.cardWidth,
                height: panelHeight
            ),
            display: true
        )
    }
}
