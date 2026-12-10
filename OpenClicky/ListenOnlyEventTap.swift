//
//  ListenOnlyEventTap.swift
//  OpenClicky
//
//  A listen-only CGEvent tap on the main run loop, shared by the global
//  shortcut monitor and dictation's text insertion.
//

import CoreGraphics
import Foundation

/// Why a listen-only tap couldn't be made.
enum ListenOnlyEventTapFailure: Error {
    /// `CGEvent.tapCreate` returned nil: macOS refused the tap (no
    /// Accessibility, or no Input Monitoring for key presses).
    case tapCreationRefused
    /// The tap was made but couldn't be put on a run loop.
    case runLoopSourceUnavailable
}

/// Sees the events in `eventMask` system-wide, without blocking or changing
/// them, so they still reach the app in front. The handler runs on the main
/// thread. The tap runs until `invalidate()`, which every owner calls when
/// it's done; macOS disabling it (a slow handler, or secure input changes)
/// is undone at once.
final class ListenOnlyEventTap {
    /// What the C callback reaches through its user info pointer. The tap
    /// holds it retained until `invalidate()`, so the callback can never
    /// reach a freed object, even if an owner forgot to invalidate.
    private final class EventTapCallbackTarget {
        let eventHandler: (CGEventType, CGEvent) -> Void
        var eventTap: CFMachPort?

        init(eventHandler: @escaping (CGEventType, CGEvent) -> Void) {
            self.eventHandler = eventHandler
        }
    }

    private let eventTap: CFMachPort
    private let eventTapRunLoopSource: CFRunLoopSource
    private let eventTapCallbackTarget: EventTapCallbackTarget
    private var isInvalidated = false

    init(eventMask: CGEventMask, eventHandler: @escaping (CGEventType, CGEvent) -> Void) throws(ListenOnlyEventTapFailure) {
        let eventTapCallbackTarget = EventTapCallbackTarget(eventHandler: eventHandler)
        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            // The tap's run loop source is on the main run loop, so this
            // always runs on the main thread.
            MainActor.assumeIsolated {
                let eventTapCallbackTarget = Unmanaged<EventTapCallbackTarget>
                    .fromOpaque(userInfo)
                    .takeUnretainedValue()
                switch eventType {
                case .tapDisabledByTimeout, .tapDisabledByUserInput:
                    if let eventTap = eventTapCallbackTarget.eventTap {
                        CGEvent.tapEnable(tap: eventTap, enable: true)
                    }
                default:
                    eventTapCallbackTarget.eventHandler(eventType, event)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passRetained(eventTapCallbackTarget).toOpaque()
        ) else {
            Unmanaged.passUnretained(eventTapCallbackTarget).release()
            throw .tapCreationRefused
        }
        guard let eventTapRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            Unmanaged.passUnretained(eventTapCallbackTarget).release()
            throw .runLoopSourceUnavailable
        }
        eventTapCallbackTarget.eventTap = eventTap
        CFRunLoopAddSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)

        self.eventTap = eventTap
        self.eventTapRunLoopSource = eventTapRunLoopSource
        self.eventTapCallbackTarget = eventTapCallbackTarget
    }

    /// An event mask with the bit for each of `eventTypes`.
    static func eventMask(for eventTypes: [CGEventType]) -> CGEventMask {
        eventTypes.reduce(CGEventMask(0)) { eventMask, eventType in
            eventMask | (CGEventMask(1) << eventType.rawValue)
        }
    }

    /// Stops the tap. No events are handled afterwards.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        CFMachPortInvalidate(eventTap)
        eventTapCallbackTarget.eventTap = nil
        // Balances the retain passed to `tapCreate`; the invalidated tap
        // delivers nothing more.
        Unmanaged.passUnretained(eventTapCallbackTarget).release()
    }
}
