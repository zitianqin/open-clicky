//
//  GlobalPushToTalkShortcutMonitor.swift
//  OpenClicky
//
//  The one place that listens system-wide for the push-to-talk shortcut and
//  owns which shortcut that is (saved in UserDefaults). A modifier-only
//  shortcut like ctrl + option is watched with a listen-only CGEvent tap,
//  because Carbon hot keys need a key; a shortcut with a key is a Carbon hot
//  key, which reports press and release and keeps the key from reaching the
//  app in front. Changing the shortcut tears down one and sets up the other.
//

import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import Foundation
import OpenClickyCore

final class GlobalPushToTalkShortcutMonitor: ObservableObject {
    let shortcutTransitionPublisher = PassthroughSubject<PushToTalkShortcutTransition, Never>()

    /// The shortcut in use. Only `changePushToTalkShortcut(to:)` changes it,
    /// after checking it, so it is always one that was accepted.
    @Published private(set) var pushToTalkShortcut: PushToTalkShortcut

    /// Why the current shortcut isn't being listened for, or nil while it is
    /// (or while listening is off). Shown under the shortcut in Settings.
    @Published private(set) var listeningFailureExplanation: String?

    /// The live listener for `pushToTalkShortcut`, or nil while not listening.
    private enum ActiveShortcutListener {
        case modifierOnlyEventTap(eventTap: CFMachPort, eventTapRunLoopSource: CFRunLoopSource)
        case carbonHotKey(hotKeyReference: EventHotKeyRef, eventHandlerReference: EventHandlerRef)
    }

    private var activeShortcutListener: ActiveShortcutListener?
    /// Recreated with every listener, so a press can't carry over from an
    /// old shortcut to a new one.
    private var shortcutPressTracker: PushToTalkShortcutPressTracker

    /// True between `start()` and `stop()`: CompanionManager starts listening
    /// once Accessibility is granted and stops when it's revoked or on quit.
    private var isListeningEnabled = false
    /// True while Settings records a new shortcut, so the old one can't start
    /// dictation while the user is pressing keys.
    private var isSuspendedForShortcutRecording = false

    private static let pushToTalkShortcutDefaultsKey = "pushToTalkShortcut"

    /// Identifies OpenClicky's hot key in Carbon's events ("OCPT", OpenClicky
    /// push-to-talk); there is only ever one registered at a time. Read by the
    /// Carbon callback, which isn't isolated to the main actor.
    nonisolated private static let carbonHotKeyIdentifier = EventHotKeyID(signature: 0x4F43_5054, id: 1)

    init() {
        let savedPushToTalkShortcut = Self.loadSavedPushToTalkShortcut()
        pushToTalkShortcut = savedPushToTalkShortcut
        shortcutPressTracker = PushToTalkShortcutPressTracker(pushToTalkShortcut: savedPushToTalkShortcut)
    }

    /// Starts listening. Called on every permission poll while Accessibility
    /// is granted, so it does nothing once started (restarting would reset a
    /// press in progress).
    func start() {
        guard !isListeningEnabled else { return }
        isListeningEnabled = true
        refreshActiveShortcutListener()
    }

    func stop() {
        isListeningEnabled = false
        refreshActiveShortcutListener()
    }

    /// Settings calls this when recording starts and `resumeAfterShortcutRecording()`
    /// when it ends, whether or not a new shortcut was saved.
    func suspendForShortcutRecording() {
        isSuspendedForShortcutRecording = true
        refreshActiveShortcutListener()
    }

    func resumeAfterShortcutRecording() {
        isSuspendedForShortcutRecording = false
        refreshActiveShortcutListener()
    }

    /// Checks `candidateShortcut` and, if nothing refuses it, saves it and
    /// listens for it instead of the old one. Returns why it was refused (the
    /// old shortcut stays), or nil if it's now in use.
    func changePushToTalkShortcut(to candidateShortcut: PushToTalkShortcut) -> PushToTalkShortcutRejection? {
        guard candidateShortcut != pushToTalkShortcut else { return nil }

        if let rejection = candidateShortcut.rejection(systemKeyboardShortcuts: Self.enabledMacOSKeyboardShortcuts()) {
            return rejection
        }

        // Another app's exclusive hot key only shows up by trying to register
        // the same one. The trial registration is removed straight away;
        // `refreshActiveShortcutListener` registers it for real when
        // listening is on.
        if !candidateShortcut.isModifierOnly {
            switch Self.registerCarbonHotKey(for: candidateShortcut) {
            case .success(let trialHotKeyReference):
                UnregisterEventHotKey(trialHotKeyReference)
            case .failure(let rejection):
                return rejection
            }
        }

        savePushToTalkShortcut(candidateShortcut)
        pushToTalkShortcut = candidateShortcut
        refreshActiveShortcutListener(forceReinstall: true)
        return nil
    }

    // MARK: - Listener lifecycle

    /// Tears down the current listener and installs one for the current
    /// shortcut if listening is on and not suspended. Without `forceReinstall`
    /// a listener that's already running is kept, so repeated `start()` calls
    /// don't interrupt a press.
    private func refreshActiveShortcutListener(forceReinstall: Bool = false) {
        let shouldListen = isListeningEnabled && !isSuspendedForShortcutRecording
        if shouldListen && activeShortcutListener != nil && !forceReinstall {
            return
        }

        tearDownActiveShortcutListener()
        guard shouldListen else { return }

        shortcutPressTracker = PushToTalkShortcutPressTracker(pushToTalkShortcut: pushToTalkShortcut)
        if pushToTalkShortcut.isModifierOnly {
            activeShortcutListener = installModifierOnlyEventTap()
        } else {
            activeShortcutListener = installCarbonHotKey()
        }
    }

    /// A press in progress is released first, so a recording that started
    /// with the old listener can't be left running with nothing to end it.
    private func tearDownActiveShortcutListener() {
        if shortcutPressTracker.isPressed {
            shortcutPressTracker = PushToTalkShortcutPressTracker(pushToTalkShortcut: pushToTalkShortcut)
            shortcutTransitionPublisher.send(.released)
        }

        switch activeShortcutListener {
        case .modifierOnlyEventTap(let eventTap, let eventTapRunLoopSource):
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
            CFMachPortInvalidate(eventTap)
        case .carbonHotKey(let hotKeyReference, let eventHandlerReference):
            UnregisterEventHotKey(hotKeyReference)
            RemoveEventHandler(eventHandlerReference)
        case nil:
            break
        }
        activeShortcutListener = nil
        listeningFailureExplanation = nil
    }

    /// Passes a press or release on to CompanionManager.
    private func handleShortcutInputEvent(_ shortcutInputEvent: PushToTalkShortcutInputEvent) {
        let shortcutTransition = shortcutPressTracker.handle(shortcutInputEvent)
        if shortcutTransition != .none {
            shortcutTransitionPublisher.send(shortcutTransition)
        }
    }

    // MARK: - Modifier-only: listen-only CGEvent tap

    /// A listen-only tap sees modifier changes system-wide (an AppKit global
    /// monitor misses some while other apps are in front) and never blocks or
    /// changes an event, so the modifiers still reach the app in front.
    private func installModifierOnlyEventTap() -> ActiveShortcutListener? {
        let eventMask = CGEventMask(1) << CGEventType.flagsChanged.rawValue

        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            // The tap's run loop source is on the main run loop, so this
            // always runs on the main thread.
            MainActor.assumeIsolated {
                let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                    .fromOpaque(userInfo)
                    .takeUnretainedValue()
                globalPushToTalkShortcutMonitor.handleModifierOnlyEventTapEvent(eventType: eventType, event: event)
            }
            return Unmanaged.passUnretained(event)
        }

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("⚠️ Global push-to-talk: couldn't create CGEvent tap")
            listeningFailureExplanation = "Couldn't listen for the shortcut. Check Accessibility in System Settings."
            return nil
        }

        guard let eventTapRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            print("⚠️ Global push-to-talk: couldn't create event tap run loop source")
            listeningFailureExplanation = "Couldn't listen for the shortcut."
            return nil
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return .modifierOnlyEventTap(eventTap: eventTap, eventTapRunLoopSource: eventTapRunLoopSource)
    }

    private func handleModifierOnlyEventTapEvent(eventType: CGEventType, event: CGEvent) {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if case .modifierOnlyEventTap(let eventTap, _) = activeShortcutListener {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return
        }
        guard eventType == .flagsChanged else { return }

        let heldModifierKeys = PushToTalkModifierKey.heldModifierKeys(eventFlagsRawValue: event.flags.rawValue)
        handleShortcutInputEvent(.modifierKeysChanged(heldModifierKeys: heldModifierKeys))
    }

    // MARK: - With a key: Carbon hot key

    /// Registers the hot key and a handler for its press and release events
    /// on the application's event target (delivered on the main thread).
    private func installCarbonHotKey() -> ActiveShortcutListener? {
        let hotKeyReference: EventHotKeyRef
        switch Self.registerCarbonHotKey(for: pushToTalkShortcut) {
        case .success(let registeredHotKeyReference):
            hotKeyReference = registeredHotKeyReference
        case .failure(let rejection):
            // Possible when another app took the shortcut after it was saved.
            print("⚠️ Global push-to-talk: couldn't register the hot key: \(rejection)")
            listeningFailureExplanation = rejection.explanation
            return nil
        }

        let hotKeyEventHandler: EventHandlerUPP = { _, carbonEvent, userData in
            guard let carbonEvent, let userData else { return OSStatus(eventNotHandledErr) }

            var pressedHotKeyIdentifier = EventHotKeyID()
            let parameterStatus = GetEventParameter(
                carbonEvent,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &pressedHotKeyIdentifier
            )
            guard parameterStatus == noErr,
                  pressedHotKeyIdentifier.signature == GlobalPushToTalkShortcutMonitor.carbonHotKeyIdentifier.signature,
                  pressedHotKeyIdentifier.id == GlobalPushToTalkShortcutMonitor.carbonHotKeyIdentifier.id else {
                return OSStatus(eventNotHandledErr)
            }

            let isHotKeyPressed = GetEventKind(carbonEvent) == UInt32(kEventHotKeyPressed)
            // Carbon delivers application-target events on the main thread.
            MainActor.assumeIsolated {
                let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                    .fromOpaque(userData)
                    .takeUnretainedValue()
                globalPushToTalkShortcutMonitor.handleShortcutInputEvent(isHotKeyPressed ? .hotKeyPressed : .hotKeyReleased)
            }
            return noErr
        }

        let hotKeyEventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        var eventHandlerReference: EventHandlerRef?
        let installHandlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            hotKeyEventTypes.count,
            hotKeyEventTypes,
            Unmanaged.passUnretained(self).toOpaque(),
            &eventHandlerReference
        )
        guard installHandlerStatus == noErr, let eventHandlerReference else {
            UnregisterEventHotKey(hotKeyReference)
            print("⚠️ Global push-to-talk: couldn't install the hot key handler (\(installHandlerStatus))")
            listeningFailureExplanation = "Couldn't listen for the shortcut (error \(installHandlerStatus))."
            return nil
        }

        return .carbonHotKey(hotKeyReference: hotKeyReference, eventHandlerReference: eventHandlerReference)
    }

    /// Registers the shortcut's key and modifiers exclusively, so other apps'
    /// registrations of the same keys don't also fire while OpenClicky holds
    /// it, and so an app that already holds it exclusively is reported as
    /// `usedByAnotherApp` (`eventHotKeyExistsErr`). An app that registered it
    /// without exclusivity can't be detected; OpenClicky then takes it over.
    private static func registerCarbonHotKey(for pushToTalkShortcut: PushToTalkShortcut) -> Result<EventHotKeyRef, PushToTalkShortcutRejection> {
        guard let keyCode = pushToTalkShortcut.keyCode else {
            return .failure(.hotKeyRegistrationFailed(status: OSStatus(paramErr)))
        }

        var hotKeyReference: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(keyCode),
            pushToTalkShortcut.carbonModifiers,
            carbonHotKeyIdentifier,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyExclusive),
            &hotKeyReference
        )
        if registerStatus == OSStatus(eventHotKeyExistsErr) {
            return .failure(.usedByAnotherApp)
        }
        guard registerStatus == noErr, let hotKeyReference else {
            return .failure(.hotKeyRegistrationFailed(status: registerStatus))
        }
        return .success(hotKeyReference)
    }

    /// macOS's own enabled shortcuts (Spotlight, screenshots, Mission Control
    /// and so on), read fresh each time because the user can change them in
    /// System Settings at any time. If they can't be read, nothing is refused
    /// for this reason.
    private static func enabledMacOSKeyboardShortcuts() -> [SystemKeyboardShortcut] {
        var symbolicHotKeysArray: Unmanaged<CFArray>?
        let copyStatus = CopySymbolicHotKeys(&symbolicHotKeysArray)
        guard copyStatus == noErr, let symbolicHotKeysArray else {
            print("⚠️ Global push-to-talk: couldn't read macOS shortcuts (\(copyStatus))")
            return []
        }
        let symbolicHotKeyDictionaries = symbolicHotKeysArray.takeRetainedValue() as? [[String: Any]] ?? []
        return SystemKeyboardShortcut.enabledShortcuts(fromSymbolicHotKeyDictionaries: symbolicHotKeyDictionaries)
    }

    // MARK: - Saved shortcut

    /// The saved shortcut, or the default (ctrl + option) when nothing is saved
    /// or what's saved can't be read or is no longer allowed.
    private static func loadSavedPushToTalkShortcut() -> PushToTalkShortcut {
        guard let savedShortcutData = UserDefaults.standard.data(forKey: pushToTalkShortcutDefaultsKey) else {
            return .defaultShortcut
        }
        do {
            let savedPushToTalkShortcut = try JSONDecoder().decode(PushToTalkShortcut.self, from: savedShortcutData)
            if let shapeRejection = savedPushToTalkShortcut.shapeRejection {
                print("⚠️ Global push-to-talk: saved shortcut isn't allowed (\(shapeRejection)); using the default")
                return .defaultShortcut
            }
            return savedPushToTalkShortcut
        } catch {
            print("⚠️ Global push-to-talk: couldn't read the saved shortcut (\(error)); using the default")
            return .defaultShortcut
        }
    }

    /// The default is stored as "nothing saved", so a later change to the
    /// default reaches everyone who never picked their own.
    private func savePushToTalkShortcut(_ pushToTalkShortcut: PushToTalkShortcut) {
        guard pushToTalkShortcut != .defaultShortcut else {
            UserDefaults.standard.removeObject(forKey: Self.pushToTalkShortcutDefaultsKey)
            return
        }
        do {
            let encodedShortcut = try JSONEncoder().encode(pushToTalkShortcut)
            UserDefaults.standard.set(encodedShortcut, forKey: Self.pushToTalkShortcutDefaultsKey)
        } catch {
            print("⚠️ Global push-to-talk: couldn't save the shortcut (\(error))")
        }
    }
}
