//
//  GlobalShortcutMonitor.swift
//  OpenClicky
//
//  The one place that listens system-wide for OpenClicky's shortcuts and
//  owns which shortcut each purpose uses (saved in UserDefaults): push to
//  talk now, and dictation, which stays unbound until the user records one.
//  One listen-only CGEvent tap serves every modifier-only shortcut, because
//  Carbon hot keys need a key; each shortcut with a key is its own Carbon hot
//  key, which reports press and release and keeps the key from reaching the
//  app in front. Changing one purpose's shortcut changes only the listeners
//  that differ.
//

import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import Foundation
import OpenClickyCore

/// One gesture of one purpose's shortcut, as `GlobalShortcutMonitor` publishes it.
struct ShortcutGestureEvent {
    let shortcutPurpose: ShortcutPurpose
    let shortcutGesture: ShortcutGesture
}

final class GlobalShortcutMonitor: ObservableObject {
    /// Every press of a bound shortcut, as gestures: each press starts with
    /// `pressBegan` or `doubleTapped` and ends with `tapped`, `holdConfirmed`
    /// or `cancelled`. Only one purpose's press is reported at a time: while
    /// one is held, another purpose's press is cancelled before it's
    /// reported, so push to talk and dictation never share the microphone
    /// (the first press wins).
    let shortcutGesturePublisher = PassthroughSubject<ShortcutGestureEvent, Never>()

    /// The shortcut each bound purpose uses. Only `changeShortcut(for:to:)`
    /// changes it, after checking it, so every entry is one that was
    /// accepted. Push to talk is always bound; dictation has no entry until
    /// the user records one.
    @Published private(set) var shortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut]

    /// Why a purpose's shortcut isn't being listened for. No entry while it
    /// is (or while listening is off). Shown under the shortcut in Settings.
    @Published private(set) var listeningFailureExplanationsByPurpose: [ShortcutPurpose: String] = [:]

    /// Set while the event tap can see modifier changes but not key presses,
    /// so holding a modifier-only shortcut with another key (⌃⌥ plus an
    /// arrow) still starts it. Shown in the menu bar panel.
    @Published private(set) var keyPressObservationUnavailableExplanation: String?

    var pushToTalkShortcut: PushToTalkShortcut {
        shortcutsByPurpose[.pushToTalk] ?? .defaultShortcut
    }

    var pushToTalkListeningFailureExplanation: String? {
        listeningFailureExplanationsByPurpose[.pushToTalk]
    }

    /// The tap for every modifier-only shortcut. `observesKeyPresses` says
    /// whether it got `keyDown` too (see `installModifierOnlyEventTap`).
    private struct ModifierOnlyEventTap {
        let eventTap: CFMachPort
        let eventTapRunLoopSource: CFRunLoopSource
        let observesKeyPresses: Bool
    }

    /// A registered Carbon hot key and the shortcut it was registered for,
    /// so a change to another purpose leaves it alone.
    private struct CarbonHotKeyRegistration {
        let registeredShortcut: PushToTalkShortcut
        let hotKeyReference: EventHotKeyRef
    }

    /// One purpose's press bookkeeping. Recreated whenever that purpose's
    /// listened-for shortcut changes, so a press can't carry over from an old
    /// shortcut to a new one.
    private struct ShortcutPressState {
        var pressTracker: PushToTalkShortcutPressTracker
        var tapGestureDetector = ShortcutTapGestureDetector()
    }

    private var modifierOnlyEventTap: ModifierOnlyEventTap?
    /// Why the tap couldn't be created, while a modifier-only shortcut is
    /// listened for.
    private var modifierOnlyEventTapFailureExplanation: String?
    /// One handler on the application target receives every hot key's
    /// events; it exists while at least one hot key is registered.
    private var carbonHotKeyEventHandlerReference: EventHandlerRef?
    private var carbonHotKeyRegistrationsByPurpose: [ShortcutPurpose: CarbonHotKeyRegistration] = [:]
    private var carbonHotKeyFailureExplanationsByPurpose: [ShortcutPurpose: String] = [:]
    private var pressStatesByPurpose: [ShortcutPurpose: ShortcutPressState] = [:]
    /// The purpose whose press is being reported right now, if any.
    private var purposeHoldingThePress: ShortcutPurpose?

    /// True between `start()` and `stop()`: CompanionManager starts listening
    /// once Accessibility is granted and stops when it's revoked or on quit.
    private var isListeningEnabled = false
    /// True while Settings records a new shortcut, so the old one can't start
    /// dictation while the user is pressing keys.
    private var isSuspendedForShortcutRecording = false

    /// Identifies OpenClicky's hot keys in Carbon's events ("OCPT", OpenClicky
    /// push-to-talk); the id says which purpose. Read by the Carbon callback,
    /// which isn't isolated to the main actor.
    nonisolated private static let carbonHotKeySignature: OSType = 0x4F43_5054

    init() {
        shortcutsByPurpose = Self.loadSavedShortcuts()
    }

    /// Starts listening. Called on every permission poll while Accessibility
    /// is granted, so it does nothing once started (restarting would cancel a
    /// press in progress).
    func start() {
        guard !isListeningEnabled else { return }
        isListeningEnabled = true
        updateListeners()
    }

    func stop() {
        isListeningEnabled = false
        updateListeners()
    }

    /// Settings calls this when recording starts and `resumeAfterShortcutRecording()`
    /// when it ends, whether or not a new shortcut was saved.
    func suspendForShortcutRecording() {
        isSuspendedForShortcutRecording = true
        updateListeners()
    }

    func resumeAfterShortcutRecording() {
        isSuspendedForShortcutRecording = false
        updateListeners()
    }

    /// Checks `candidateShortcut` for `shortcutPurpose` and, if nothing
    /// refuses it, saves it and listens for it instead of the old one.
    /// Returns why it was refused (the old shortcut stays), or nil if it's
    /// now in use.
    func changeShortcut(for shortcutPurpose: ShortcutPurpose, to candidateShortcut: PushToTalkShortcut) -> PushToTalkShortcutRejection? {
        guard candidateShortcut != shortcutsByPurpose[shortcutPurpose] else { return nil }

        if let rejection = candidateShortcut.rejection(systemKeyboardShortcuts: Self.enabledMacOSKeyboardShortcuts()) {
            return rejection
        }
        for (otherPurpose, otherShortcut) in shortcutsByPurpose where otherPurpose != shortcutPurpose {
            if let conflictRejection = candidateShortcut.conflictRejection(withShortcut: otherShortcut, usedFor: otherPurpose) {
                return conflictRejection
            }
        }

        // Another app's exclusive hot key only shows up by trying to register
        // the same one. The trial registration is removed straight away;
        // `updateListeners` registers it for real when listening is on.
        if !candidateShortcut.isModifierOnly {
            switch Self.registerCarbonHotKey(for: candidateShortcut, purpose: shortcutPurpose) {
            case .success(let trialHotKeyReference):
                UnregisterEventHotKey(trialHotKeyReference)
            case .failure(let rejection):
                return rejection
            }
        }

        Self.saveShortcut(candidateShortcut, for: shortcutPurpose)
        shortcutsByPurpose[shortcutPurpose] = candidateShortcut
        updateListeners()
        return nil
    }

    // MARK: - Listener lifecycle

    /// Brings the listeners in line with the bound shortcuts and whether
    /// listening is on, changing only what differs: a purpose whose shortcut
    /// didn't change keeps its press state and hot key, and the shared tap
    /// stays while any modifier-only shortcut is listened for. So repeated
    /// `start()` calls, or a change to dictation, don't interrupt a push to
    /// talk press.
    private func updateListeners() {
        let shouldListen = isListeningEnabled && !isSuspendedForShortcutRecording
        let listenedShortcutsByPurpose = shouldListen ? shortcutsByPurpose : [:]

        for shortcutPurpose in ShortcutPurpose.allCases {
            let listenedShortcut = listenedShortcutsByPurpose[shortcutPurpose]
            guard pressStatesByPurpose[shortcutPurpose]?.pressTracker.pushToTalkShortcut != listenedShortcut else { continue }
            // A press in progress is cancelled first, so a recording that
            // started with the old listener can't be left running with
            // nothing to end it.
            cancelPressInProgress(for: shortcutPurpose)
            pressStatesByPurpose[shortcutPurpose] = listenedShortcut.map {
                ShortcutPressState(pressTracker: PushToTalkShortcutPressTracker(pushToTalkShortcut: $0))
            }
        }

        updateModifierOnlyEventTap(isNeeded: listenedShortcutsByPurpose.values.contains { $0.isModifierOnly })
        updateCarbonHotKeys(listenedShortcutsByPurpose: listenedShortcutsByPurpose)
        updateListeningFailureExplanations(listenedShortcutsByPurpose: listenedShortcutsByPurpose)
    }

    private func updateModifierOnlyEventTap(isNeeded isEventTapNeeded: Bool) {
        if isEventTapNeeded, modifierOnlyEventTap == nil {
            installModifierOnlyEventTap()
        } else if !isEventTapNeeded {
            removeModifierOnlyEventTap()
            modifierOnlyEventTapFailureExplanation = nil
        }
        let newKeyPressObservationUnavailableExplanation = (modifierOnlyEventTap?.observesKeyPresses == false)
            ? "Can't see other key presses, so holding the shortcut with another key still starts it."
            : nil
        if keyPressObservationUnavailableExplanation != newKeyPressObservationUnavailableExplanation {
            keyPressObservationUnavailableExplanation = newKeyPressObservationUnavailableExplanation
        }
    }

    /// Unregisters every hot key whose purpose now has a different shortcut
    /// (or none) and registers the ones missing. A registration that failed
    /// is tried again the next time anything changes.
    private func updateCarbonHotKeys(listenedShortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut]) {
        let keyShortcutsByPurpose = listenedShortcutsByPurpose.filter { !$0.value.isModifierOnly }

        for (shortcutPurpose, carbonHotKeyRegistration) in carbonHotKeyRegistrationsByPurpose
        where keyShortcutsByPurpose[shortcutPurpose] != carbonHotKeyRegistration.registeredShortcut {
            UnregisterEventHotKey(carbonHotKeyRegistration.hotKeyReference)
            carbonHotKeyRegistrationsByPurpose[shortcutPurpose] = nil
        }
        carbonHotKeyFailureExplanationsByPurpose = carbonHotKeyFailureExplanationsByPurpose.filter {
            keyShortcutsByPurpose[$0.key] != nil
        }

        let unregisteredKeyShortcutsByPurpose = keyShortcutsByPurpose.filter {
            carbonHotKeyRegistrationsByPurpose[$0.key] == nil
        }
        if !unregisteredKeyShortcutsByPurpose.isEmpty, carbonHotKeyEventHandlerReference == nil {
            if let handlerFailureExplanation = installCarbonHotKeyEventHandler() {
                for shortcutPurpose in unregisteredKeyShortcutsByPurpose.keys {
                    carbonHotKeyFailureExplanationsByPurpose[shortcutPurpose] = handlerFailureExplanation
                }
                return
            }
        }

        for (shortcutPurpose, keyShortcut) in unregisteredKeyShortcutsByPurpose {
            switch Self.registerCarbonHotKey(for: keyShortcut, purpose: shortcutPurpose) {
            case .success(let hotKeyReference):
                carbonHotKeyRegistrationsByPurpose[shortcutPurpose] = CarbonHotKeyRegistration(
                    registeredShortcut: keyShortcut,
                    hotKeyReference: hotKeyReference
                )
                carbonHotKeyFailureExplanationsByPurpose[shortcutPurpose] = nil
            case .failure(let rejection):
                // Possible when another app took the shortcut after it was saved.
                print("⚠️ Global shortcuts: couldn't register the \(shortcutPurpose.displayName) hot key: \(rejection)")
                carbonHotKeyFailureExplanationsByPurpose[shortcutPurpose] = rejection.explanation
            }
        }

        if carbonHotKeyRegistrationsByPurpose.isEmpty, let carbonHotKeyEventHandlerReference {
            RemoveEventHandler(carbonHotKeyEventHandlerReference)
            self.carbonHotKeyEventHandlerReference = nil
        }
    }

    private func updateListeningFailureExplanations(listenedShortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut]) {
        var newListeningFailureExplanationsByPurpose: [ShortcutPurpose: String] = [:]
        for (shortcutPurpose, listenedShortcut) in listenedShortcutsByPurpose {
            newListeningFailureExplanationsByPurpose[shortcutPurpose] = listenedShortcut.isModifierOnly
                ? modifierOnlyEventTapFailureExplanation
                : carbonHotKeyFailureExplanationsByPurpose[shortcutPurpose]
        }
        // Assigned only on change: every write re-renders Settings and the panel.
        if listeningFailureExplanationsByPurpose != newListeningFailureExplanationsByPurpose {
            listeningFailureExplanationsByPurpose = newListeningFailureExplanationsByPurpose
        }
    }

    // MARK: - Presses and gestures

    private func handleShortcutInputEvent(
        _ shortcutInputEvent: PushToTalkShortcutInputEvent,
        at shortcutEventTime: ShortcutEventTime,
        for shortcutPurpose: ShortcutPurpose
    ) {
        guard var pressState = pressStatesByPurpose[shortcutPurpose] else { return }
        let shortcutGesture: ShortcutGesture?
        switch pressState.pressTracker.handle(shortcutInputEvent) {
        case .pressed:
            // Read at every press: the user can change their double-click
            // speed in System Settings at any time.
            shortcutGesture = pressState.tapGestureDetector.shortcutPressed(
                at: shortcutEventTime,
                doubleTapInterval: NSEvent.doubleClickInterval
            )
        case .released:
            shortcutGesture = pressState.tapGestureDetector.shortcutReleased(at: shortcutEventTime)
        case .none:
            shortcutGesture = nil
        }
        pressStatesByPurpose[shortcutPurpose] = pressState
        publish(shortcutGesture, for: shortcutPurpose)
    }

    /// A key went down somewhere. Only modifier-only shortcuts are told:
    /// their press is cancelled (the user is typing a longer shortcut), and a
    /// double tap in progress is broken. A shortcut with a key is matched
    /// exactly by Carbon, so other keys say nothing about it.
    private func handleOtherKeyPressed() {
        for (shortcutPurpose, pressState) in pressStatesByPurpose where pressState.pressTracker.pushToTalkShortcut.isModifierOnly {
            var updatedPressState = pressState
            let shortcutGesture = updatedPressState.tapGestureDetector.otherKeyPressed()
            pressStatesByPurpose[shortcutPurpose] = updatedPressState
            publish(shortcutGesture, for: shortcutPurpose)
        }
    }

    private func cancelPressInProgress(for shortcutPurpose: ShortcutPurpose) {
        guard var pressState = pressStatesByPurpose[shortcutPurpose] else { return }
        let shortcutGesture = pressState.tapGestureDetector.cancelPressInProgress()
        pressStatesByPurpose[shortcutPurpose] = pressState
        publish(shortcutGesture, for: shortcutPurpose)
    }

    /// Passes a gesture on, keeping to one purpose's press at a time: a
    /// press that begins while another purpose's press is held is cancelled
    /// in its detector without being reported, so its release is ignored too.
    private func publish(_ shortcutGesture: ShortcutGesture?, for shortcutPurpose: ShortcutPurpose) {
        guard let shortcutGesture else { return }
        switch shortcutGesture {
        case .pressBegan, .doubleTapped:
            if let purposeHoldingThePress, purposeHoldingThePress != shortcutPurpose {
                _ = pressStatesByPurpose[shortcutPurpose]?.tapGestureDetector.cancelPressInProgress()
                return
            }
            purposeHoldingThePress = shortcutPurpose
        case .tapped, .holdConfirmed, .cancelled:
            if purposeHoldingThePress == shortcutPurpose {
                purposeHoldingThePress = nil
            }
        }
        shortcutGesturePublisher.send(ShortcutGestureEvent(shortcutPurpose: shortcutPurpose, shortcutGesture: shortcutGesture))
    }

    // MARK: - Modifier-only: listen-only CGEvent tap

    /// A listen-only tap sees modifier changes system-wide (an AppKit global
    /// monitor misses some while other apps are in front) and never blocks or
    /// changes an event, so the keys still reach the app in front.
    ///
    /// It also asks for `keyDown`, only to learn that a key went down while a
    /// modifier-only shortcut is held: the key code and characters are never
    /// read. If macOS won't give a tap key presses (`tapCreate` returns nil
    /// with `keyDown` in the mask, as without Input Monitoring or
    /// Accessibility), it falls back to `flagsChanged` alone, so push to talk
    /// still works and only the cancellation is lost; the panel says so.
    /// Under secure input (a password field, or an app that turned it on) a
    /// listen-only tap still sees `flagsChanged` but no `keyDown` (measured),
    /// so there a shortcut held with another key isn't cancelled.
    private func installModifierOnlyEventTap() {
        let flagsChangedEventMask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let keyDownEventMask = CGEventMask(1) << CGEventType.keyDown.rawValue

        if let eventTap = createListenOnlyEventTap(eventMask: flagsChangedEventMask | keyDownEventMask) {
            addModifierOnlyEventTap(eventTap, observesKeyPresses: true)
            return
        }
        print("⚠️ Global shortcuts: couldn't create an event tap for key presses (listen access preflight: \(CGPreflightListenEventAccess())); watching modifiers only")
        if let eventTap = createListenOnlyEventTap(eventMask: flagsChangedEventMask) {
            addModifierOnlyEventTap(eventTap, observesKeyPresses: false)
            return
        }
        print("⚠️ Global shortcuts: couldn't create CGEvent tap")
        modifierOnlyEventTapFailureExplanation = "Couldn't listen for the shortcut. Check Accessibility in System Settings."
    }

    private func createListenOnlyEventTap(eventMask: CGEventMask) -> CFMachPort? {
        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            // The tap's run loop source is on the main run loop, so this
            // always runs on the main thread.
            MainActor.assumeIsolated {
                let globalShortcutMonitor = Unmanaged<GlobalShortcutMonitor>
                    .fromOpaque(userInfo)
                    .takeUnretainedValue()
                globalShortcutMonitor.handleModifierOnlyEventTapEvent(eventType: eventType, event: event)
            }
            return Unmanaged.passUnretained(event)
        }

        return CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
    }

    private func addModifierOnlyEventTap(_ eventTap: CFMachPort, observesKeyPresses: Bool) {
        guard let eventTapRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            print("⚠️ Global shortcuts: couldn't create event tap run loop source")
            modifierOnlyEventTapFailureExplanation = "Couldn't listen for the shortcut."
            return
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        modifierOnlyEventTap = ModifierOnlyEventTap(
            eventTap: eventTap,
            eventTapRunLoopSource: eventTapRunLoopSource,
            observesKeyPresses: observesKeyPresses
        )
        modifierOnlyEventTapFailureExplanation = nil
    }

    private func removeModifierOnlyEventTap() {
        guard let modifierOnlyEventTap else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), modifierOnlyEventTap.eventTapRunLoopSource, .commonModes)
        CFMachPortInvalidate(modifierOnlyEventTap.eventTap)
        self.modifierOnlyEventTap = nil
    }

    private func handleModifierOnlyEventTapEvent(eventType: CGEventType, event: CGEvent) {
        switch eventType {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let modifierOnlyEventTap {
                CGEvent.tapEnable(tap: modifierOnlyEventTap.eventTap, enable: true)
            }
        case .flagsChanged:
            let heldModifierKeys = PushToTalkModifierKey.heldModifierKeys(eventFlagsRawValue: event.flags.rawValue)
            let shortcutEventTime = ShortcutEventTime(cgEventTimestampNanoseconds: event.timestamp)
            for (shortcutPurpose, pressState) in pressStatesByPurpose where pressState.pressTracker.pushToTalkShortcut.isModifierOnly {
                handleShortcutInputEvent(
                    .modifierKeysChanged(heldModifierKeys: heldModifierKeys),
                    at: shortcutEventTime,
                    for: shortcutPurpose
                )
            }
        case .keyDown:
            handleOtherKeyPressed()
        default:
            break
        }
    }

    // MARK: - With a key: Carbon hot keys

    /// Installs the one handler for every hot key's press and release events
    /// on the application's event target (delivered on the main thread).
    /// Returns why it failed, or nil once installed.
    private func installCarbonHotKeyEventHandler() -> String? {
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
                  pressedHotKeyIdentifier.signature == GlobalShortcutMonitor.carbonHotKeySignature,
                  let shortcutPurpose = GlobalShortcutMonitor.shortcutPurpose(forCarbonHotKeyNumber: pressedHotKeyIdentifier.id) else {
                return OSStatus(eventNotHandledErr)
            }

            let isHotKeyPressed = GetEventKind(carbonEvent) == UInt32(kEventHotKeyPressed)
            let shortcutEventTime = ShortcutEventTime(carbonEventTimeSeconds: GetEventTime(carbonEvent))
            // Carbon delivers application-target events on the main thread.
            MainActor.assumeIsolated {
                let globalShortcutMonitor = Unmanaged<GlobalShortcutMonitor>
                    .fromOpaque(userData)
                    .takeUnretainedValue()
                globalShortcutMonitor.handleShortcutInputEvent(
                    isHotKeyPressed ? .hotKeyPressed : .hotKeyReleased,
                    at: shortcutEventTime,
                    for: shortcutPurpose
                )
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
            print("⚠️ Global shortcuts: couldn't install the hot key handler (\(installHandlerStatus))")
            return "Couldn't listen for the shortcut (error \(installHandlerStatus))."
        }
        carbonHotKeyEventHandlerReference = eventHandlerReference
        return nil
    }

    /// The number in each purpose's hot key id, which is how the shared
    /// handler tells their events apart.
    nonisolated private static func carbonHotKeyNumber(for shortcutPurpose: ShortcutPurpose) -> UInt32 {
        switch shortcutPurpose {
        case .pushToTalk: return 1
        case .dictation: return 2
        }
    }

    nonisolated private static func shortcutPurpose(forCarbonHotKeyNumber carbonHotKeyNumber: UInt32) -> ShortcutPurpose? {
        ShortcutPurpose.allCases.first { self.carbonHotKeyNumber(for: $0) == carbonHotKeyNumber }
    }

    /// Registers the shortcut's key and modifiers exclusively, so other apps'
    /// registrations of the same keys don't also fire while OpenClicky holds
    /// it, and so an app that already holds it exclusively is reported as
    /// `usedByAnotherApp` (`eventHotKeyExistsErr`). An app that registered it
    /// without exclusivity can't be detected; OpenClicky then takes it over.
    private static func registerCarbonHotKey(for keyShortcut: PushToTalkShortcut, purpose shortcutPurpose: ShortcutPurpose) -> Result<EventHotKeyRef, PushToTalkShortcutRejection> {
        guard let keyCode = keyShortcut.keyCode else {
            return .failure(.hotKeyRegistrationFailed(status: OSStatus(paramErr)))
        }

        var hotKeyReference: EventHotKeyRef?
        let registerStatus = RegisterEventHotKey(
            UInt32(keyCode),
            keyShortcut.carbonModifiers,
            EventHotKeyID(signature: carbonHotKeySignature, id: carbonHotKeyNumber(for: shortcutPurpose)),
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
            print("⚠️ Global shortcuts: couldn't read macOS shortcuts (\(copyStatus))")
            return []
        }
        let symbolicHotKeyDictionaries = symbolicHotKeysArray.takeRetainedValue() as? [[String: Any]] ?? []
        return SystemKeyboardShortcut.enabledShortcuts(fromSymbolicHotKeyDictionaries: symbolicHotKeyDictionaries)
    }

    // MARK: - Saved shortcuts

    /// Push to talk keeps the key it has always used.
    private static func userDefaultsKey(for shortcutPurpose: ShortcutPurpose) -> String {
        switch shortcutPurpose {
        case .pushToTalk: return "pushToTalkShortcut"
        case .dictation: return "dictationShortcut"
        }
    }

    /// Each purpose's saved shortcut, or its default when nothing is saved or
    /// what's saved can't be read, is no longer allowed, or clashes with a
    /// purpose read before it (push to talk is read first, so it wins).
    private static func loadSavedShortcuts() -> [ShortcutPurpose: PushToTalkShortcut] {
        var loadedShortcutsByPurpose: [ShortcutPurpose: PushToTalkShortcut] = [:]
        for shortcutPurpose in ShortcutPurpose.allCases {
            let savedShortcut = loadSavedShortcut(for: shortcutPurpose)
            let clashingPurpose = loadedShortcutsByPurpose.first { otherPurpose, otherShortcut in
                savedShortcut?.conflictRejection(withShortcut: otherShortcut, usedFor: otherPurpose) != nil
            }?.key
            if let clashingPurpose {
                print("⚠️ Global shortcuts: the saved \(shortcutPurpose.displayName) shortcut clashes with \(clashingPurpose.displayName); using the default")
                loadedShortcutsByPurpose[shortcutPurpose] = shortcutPurpose.defaultShortcut
            } else {
                loadedShortcutsByPurpose[shortcutPurpose] = savedShortcut
            }
        }
        return loadedShortcutsByPurpose
    }

    private static func loadSavedShortcut(for shortcutPurpose: ShortcutPurpose) -> PushToTalkShortcut? {
        guard let savedShortcutData = UserDefaults.standard.data(forKey: userDefaultsKey(for: shortcutPurpose)) else {
            return shortcutPurpose.defaultShortcut
        }
        do {
            let savedShortcut = try JSONDecoder().decode(PushToTalkShortcut.self, from: savedShortcutData)
            if let shapeRejection = savedShortcut.shapeRejection {
                print("⚠️ Global shortcuts: saved \(shortcutPurpose.displayName) shortcut isn't allowed (\(shapeRejection)); using the default")
                return shortcutPurpose.defaultShortcut
            }
            return savedShortcut
        } catch {
            print("⚠️ Global shortcuts: couldn't read the saved \(shortcutPurpose.displayName) shortcut (\(error)); using the default")
            return shortcutPurpose.defaultShortcut
        }
    }

    /// The default is stored as "nothing saved", so a later change to the
    /// default reaches everyone who never picked their own.
    private static func saveShortcut(_ shortcut: PushToTalkShortcut, for shortcutPurpose: ShortcutPurpose) {
        let defaultsKey = userDefaultsKey(for: shortcutPurpose)
        guard shortcut != shortcutPurpose.defaultShortcut else {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return
        }
        do {
            let encodedShortcut = try JSONEncoder().encode(shortcut)
            UserDefaults.standard.set(encodedShortcut, forKey: defaultsKey)
        } catch {
            print("⚠️ Global shortcuts: couldn't save the \(shortcutPurpose.displayName) shortcut (\(error))")
        }
    }
}
