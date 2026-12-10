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
    /// The stack's height as SwiftUI last laid it out.
    private var cardStackContentHeight: CGFloat = 0
    private var cardVisibilityCancellable: AnyCancellable?
    private var screenRecordingVisibilityCancellable: AnyCancellable?
    private var screenParametersObserver: NSObjectProtocol?

    /// `showAllJobs` opens the menu-bar panel, whose Jobs list has every job.
    init(jobsModel: JobsModel, isShownInScreenRecordingsPublisher: Published<Bool>.Publisher, showAllJobs: @escaping () -> Void) {
        self.jobsModel = jobsModel
        createPanel(showAllJobs: showAllJobs)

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
        // resized: the corner may have moved.
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.positionPanelInTopRightCorner()
            }
        }
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
    }

    private func createPanel(showAllJobs: @escaping () -> Void) {
        let jobsModel = jobsModel
        let cardStackView = JobCardStackView(
            jobsModel: jobsModel,
            actions: JobCardStackActions(
                perform: { jobCardAction, jobID in
                    jobsModel.perform(jobCardAction, on: jobID)
                },
                revealOutputFile: { reportedPath, jobID in
                    jobsModel.revealOutputFile(reportedPath: reportedPath, of: jobID)
                },
                showAllJobs: showAllJobs
            )
        )
        .frame(width: JobCardStackView.cardWidth)
        // The content's own height, so the panel re-fits as cards and lines
        // come and go (the menu panel's pattern).
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.height
        } action: { [weak self] newCardStackContentHeight in
            self?.cardStackContentHeight = newCardStackContentHeight
            self?.positionPanelInTopRightCorner()
        }

        let hostingView = NSHostingView(rootView: cardStackView)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear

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
        guard let panel, let menuBarScreen = NSScreen.screens.first, cardStackContentHeight > 0 else { return }
        let visibleFrame = menuBarScreen.visibleFrame
        let panelHeight = min(cardStackContentHeight, visibleFrame.height - 2 * Self.screenEdgeMargin)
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
