//
//  MenuBarPanelManager.swift
//  OpenClicky
//
//  Manages the NSStatusItem (menu bar icon) and a custom borderless NSPanel
//  that drops down below it when clicked. The panel hosts a SwiftUI view
//  (CompanionPanelView) via NSHostingView.
//
//  The panel is non-activating so it does not steal focus from the user's
//  current app, and auto-dismisses when the user clicks outside.
//

import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let openClickyDismissPanel = Notification.Name("openClickyDismissPanel")
}

/// Custom NSPanel subclass that can become the key window even with
/// .nonactivatingPanel style, allowing text fields to receive focus.
private class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class MenuBarPanelManager: NSObject {
    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var clickOutsideMonitor: Any?
    private var dismissPanelObserver: NSObjectProtocol?
    private var screenRecordingVisibilityCancellable: AnyCancellable?

    private let companionManager: CompanionManager
    /// Opens the settings window (owned by the app delegate, which also
    /// opens it for cmd+,). Opening it also dismisses this panel.
    private let openSettingsWindow: () -> Void
    private let scheduledUpdateReminder: ScheduledUpdateReminder
    private let checkForUpdates: () -> Void
    private let panelWidth: CGFloat = 320
    private let panelHeight: CGFloat = 380

    init(
        companionManager: CompanionManager,
        scheduledUpdateReminder: ScheduledUpdateReminder,
        checkForUpdates: @escaping () -> Void,
        openSettingsWindow: @escaping () -> Void
    ) {
        self.companionManager = companionManager
        self.scheduledUpdateReminder = scheduledUpdateReminder
        self.checkForUpdates = checkForUpdates
        self.openSettingsWindow = openSettingsWindow
        super.init()
        createStatusItem()

        dismissPanelObserver = NotificationCenter.default.addObserver(
            forName: .openClickyDismissPanel,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.hidePanel()
        }

        // The settings window can change this while the panel exists (even
        // while it's open), so the panel follows every change. `@Published`
        // emits before the property changes, hence the emitted value is used.
        screenRecordingVisibilityCancellable = companionManager.$isShownInScreenRecordings
            .sink { [weak self] isShownInScreenRecordings in
                self?.panel?.sharingType = CompanionManager.windowSharingType(
                    isShownInScreenRecordings: isShownInScreenRecordings
                )
            }
    }

    deinit {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = dismissPanelObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Status Item

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        guard let button = statusItem?.button else { return }

        button.image = makeMenuBarIcon()
        button.image?.isTemplate = true
        button.action = #selector(statusItemClicked)
        button.target = self
    }

    /// Draws the OpenClicky triangle as a menu bar icon. Uses the same shape
    /// and rotation as the in-app cursor so the menu bar icon matches.
    private func makeMenuBarIcon() -> NSImage {
        let iconSize: CGFloat = 18
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize))
        image.lockFocus()

        let triangleSize = iconSize * 0.7
        let cx = iconSize * 0.50
        let cy = iconSize * 0.50
        let height = triangleSize * sqrt(3.0) / 2.0

        let top = CGPoint(x: cx, y: cy + height / 1.5)
        let bottomLeft = CGPoint(x: cx - triangleSize / 2, y: cy - height / 3)
        let bottomRight = CGPoint(x: cx + triangleSize / 2, y: cy - height / 3)

        let angle = 35.0 * .pi / 180.0
        func rotate(_ point: CGPoint) -> CGPoint {
            let dx = point.x - cx, dy = point.y - cy
            let cosA = CGFloat(cos(angle)), sinA = CGFloat(sin(angle))
            return CGPoint(x: cx + cosA * dx - sinA * dy, y: cy + sinA * dx + cosA * dy)
        }

        let path = NSBezierPath()
        path.move(to: rotate(top))
        path.line(to: rotate(bottomLeft))
        path.line(to: rotate(bottomRight))
        path.close()

        NSColor.black.setFill()
        path.fill()

        image.unlockFocus()
        return image
    }

    /// Opens the panel automatically on app launch so the user sees
    /// permissions and the start button right away.
    func showPanelOnLaunch() {
        // Small delay so the status item has time to appear in the menu bar
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.showPanel()
        }
    }

    @objc private func statusItemClicked() {
        if let panel, panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    // MARK: - Panel Lifecycle

    private func showPanel() {
        if panel == nil {
            createPanel()
        }

        // The agent's setup and Dictation may have been fixed while the
        // panel was hidden, so re-check them before the panel is shown.
        companionManager.refreshWhenPanelOpens()

        positionPanelBelowStatusItem(panelContentHeight: panel?.contentView?.fittingSize.height ?? panelHeight)

        panel?.makeKeyAndOrderFront(nil)
        panel?.orderFrontRegardless()
        installClickOutsideMonitor()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
        removeClickOutsideMonitor()
    }

    private func createPanel() {
        let checkForUpdates = checkForUpdates
        let companionPanelView = CompanionPanelView(
            companionManager: companionManager,
            scheduledUpdateReminder: scheduledUpdateReminder,
            showWaitingUpdate: { [weak self] in
                self?.hidePanel()
                checkForUpdates()
            },
            openSettingsWindow: openSettingsWindow
        )
            .frame(width: panelWidth)
            // Report the content's own height, not the panel's current one,
            // so lines appearing or disappearing (like an agent status hint)
            // resize the panel while it's open.
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.height
            } action: { [weak self] newPanelContentHeight in
                self?.panelContentHeightDidChange(newPanelContentHeight)
            }

        let hostingView = NSHostingView(rootView: companionPanelView)
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear

        let menuBarPanel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        menuBarPanel.isFloatingPanel = true
        // Above the shelf (`.statusBar`), which can hang over the menu bar
        // strip, so the panel always opens on top of it.
        menuBarPanel.level = .popUpMenu
        menuBarPanel.isOpaque = false
        menuBarPanel.backgroundColor = .clear
        menuBarPanel.hasShadow = false
        menuBarPanel.hidesOnDeactivate = false
        menuBarPanel.isExcludedFromWindowsMenu = true
        menuBarPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        menuBarPanel.isMovableByWindowBackground = false
        menuBarPanel.titleVisibility = .hidden
        menuBarPanel.titlebarAppearsTransparent = true
        menuBarPanel.sharingType = CompanionManager.windowSharingType(
            isShownInScreenRecordings: companionManager.isShownInScreenRecordings
        )

        menuBarPanel.contentView = hostingView
        panel = menuBarPanel
    }

    /// Called by the hosted SwiftUI view whenever its content height changes.
    /// While the panel is open it re-fits so it keeps wrapping the content,
    /// with its top edge still under the menu bar icon. A hidden panel is
    /// sized when it is next shown.
    private func panelContentHeightDidChange(_ newPanelContentHeight: CGFloat) {
        guard let panel, panel.isVisible else { return }
        positionPanelBelowStatusItem(panelContentHeight: newPanelContentHeight)
    }

    /// Sizes the panel to `panelContentHeight` so it snugly wraps the SwiftUI
    /// content, and places its top edge just below the status item icon.
    private func positionPanelBelowStatusItem(panelContentHeight: CGFloat) {
        guard let panel else { return }
        guard let buttonWindow = statusItem?.button?.window else { return }

        let statusItemFrame = buttonWindow.frame
        let gapBelowMenuBar: CGFloat = 4

        // Horizontally center the panel beneath the status item icon
        let panelOriginX = statusItemFrame.midX - (panelWidth / 2)
        let panelOriginY = statusItemFrame.minY - panelContentHeight - gapBelowMenuBar

        panel.setFrame(
            NSRect(x: panelOriginX, y: panelOriginY, width: panelWidth, height: panelContentHeight),
            display: true
        )
    }

    // MARK: - Click Outside Dismissal

    /// Installs a global event monitor that hides the panel when the user clicks
    /// anywhere outside it — the same transient dismissal behavior as NSPopover.
    /// Uses a short delay so that system permission dialogs (triggered by Grant
    /// buttons in the panel) don't immediately dismiss the panel when they appear.
    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()

        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel else { return }

            // Check if the click is inside the status item button — if so, the
            // statusItemClicked handler will toggle the panel, so don't also hide.
            let clickLocation = NSEvent.mouseLocation
            if panel.frame.contains(clickLocation) {
                return
            }

            // Delay dismissal slightly to avoid closing the panel when
            // a system permission dialog appears (e.g. microphone access).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard panel.isVisible else { return }

                // If permissions aren't all granted yet, a system dialog
                // may have focus — don't dismiss during onboarding.
                if !self.companionManager.allPermissionsGranted && !NSApp.isActive {
                    return
                }

                self.hidePanel()
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }
}
