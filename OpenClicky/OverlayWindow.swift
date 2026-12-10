//
//  OverlayWindow.swift
//  OpenClicky
//
//  System-wide transparent overlay window for blue glowing cursor.
//  One OverlayWindow is created per screen so the cursor buddy
//  seamlessly follows the cursor across multiple monitors.
//

import AppKit
import Combine
import OpenClickyCore
import SwiftUI

class OverlayWindow: NSWindow {
    /// Covers exactly `screenFrame`, one screen's frame in AppKit's global
    /// coordinates.
    init(screenFrame: CGRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        // Make window transparent and non-interactive
        self.isOpaque = false
        self.backgroundColor = .clear
        self.level = .screenSaver  // Always on top, above submenus and popups
        self.ignoresMouseEvents = true  // Click-through
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        self.isReleasedWhenClosed = false
        self.hasShadow = false

        // Important: Allow the window to appear even when app is not active
        self.hidesOnDeactivate = false

        // Cover the entire screen
        self.setFrame(screenFrame, display: true)
    }

    // Prevent window from becoming key (no focus stealing)
    override var canBecomeKey: Bool {
        return false
    }

    override var canBecomeMain: Bool {
        return false
    }
}

// Cursor-like triangle shape (equilateral)
struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let size = min(rect.width, rect.height)
        let height = size * sqrt(3.0) / 2.0

        // Top vertex
        path.move(to: CGPoint(x: rect.midX, y: rect.midY - height / 1.5))
        // Bottom left vertex
        path.addLine(to: CGPoint(x: rect.midX - size / 2, y: rect.midY + height / 3))
        // Bottom right vertex
        path.addLine(to: CGPoint(x: rect.midX + size / 2, y: rect.midY + height / 3))
        path.closeSubpath()
        return path
    }
}

// PreferenceKey for tracking bubble size
struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct NavigationBubbleSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

/// The buddy's behavioral mode. Controls whether it follows the cursor,
/// is flying toward a detected UI element, or is pointing at an element.
enum BuddyNavigationMode {
    /// Default — buddy follows the mouse cursor with spring animation
    case followingCursor
    /// Buddy is animating toward a detected UI element location
    case navigatingToTarget
    /// Buddy has arrived at the target and is pointing at it with a speech bubble
    case pointingAtTarget
}

// SwiftUI view for the blue glowing cursor pointer.
// Each screen gets its own BlueCursorView. The view checks whether
// the cursor is currently on THIS screen and only shows the buddy
// triangle when it is. During voice interaction, the triangle is
// replaced by a waveform (listening), spinner (processing), or
// streaming text bubble (responding).
struct BlueCursorView: View {
    let screenFrame: CGRect
    /// Set when this overlay was built for an onboarding run: the view the
    /// cursor starts on plays the welcome bubble and reports back to
    /// CompanionManager with this identifier. Nil for a plain overlay.
    let onboardingSequenceIdentifier: UUID?
    @ObservedObject var companionManager: CompanionManager

    @State private var cursorPosition: CGPoint
    @State private var isCursorOnThisScreen: Bool

    init(screenFrame: CGRect, onboardingSequenceIdentifier: UUID?, companionManager: CompanionManager) {
        self.screenFrame = screenFrame
        self.onboardingSequenceIdentifier = onboardingSequenceIdentifier
        self.companionManager = companionManager

        // Seed the cursor position from the current mouse location so the
        // buddy doesn't flash at (0,0) before onAppear fires.
        let mouseLocation = NSEvent.mouseLocation
        let localX = mouseLocation.x - screenFrame.origin.x
        let localY = screenFrame.height - (mouseLocation.y - screenFrame.origin.y)
        _cursorPosition = State(initialValue: CGPoint(x: localX + 35, y: localY + 25))
        _isCursorOnThisScreen = State(initialValue: screenFrame.contains(mouseLocation))
    }
    @State private var timer: Timer?
    /// Types the welcome bubble one character at a time. Invalidated when
    /// typing finishes or the view disappears.
    @State private var welcomeTypingTimer: Timer?
    @State private var welcomeText: String = ""
    @State private var showWelcome: Bool = true
    @State private var bubbleSize: CGSize = .zero
    @State private var bubbleOpacity: Double = 1.0
    @State private var cursorOpacity: Double = 0.0

    // MARK: - Buddy Navigation State

    /// The buddy's current behavioral mode (following cursor, navigating, or pointing).
    @State private var buddyNavigationMode: BuddyNavigationMode = .followingCursor

    /// The rotation angle of the triangle in degrees. Default is -35° (cursor-like).
    /// Changes to face the direction of travel when navigating to a target.
    @State private var triangleRotationDegrees: Double = -35.0

    /// Speech bubble text shown when pointing at a detected element.
    @State private var navigationBubbleText: String = ""
    @State private var navigationBubbleOpacity: Double = 0.0
    @State private var navigationBubbleSize: CGSize = .zero

    /// The cursor position at the moment navigation started, used to detect
    /// if the user moves the cursor enough to cancel the navigation.
    @State private var cursorPositionWhenNavigationStarted: CGPoint = .zero

    /// Timer driving the frame-by-frame bezier arc flight animation.
    /// Invalidated when the flight completes, is canceled, or the view disappears.
    @State private var navigationAnimationTimer: Timer?

    /// Scale factor applied to the buddy triangle during flight. Grows to ~1.3x
    /// at the midpoint of the arc and shrinks back to 1.0x on landing, creating
    /// an energetic "swooping" feel.
    @State private var buddyFlightScale: CGFloat = 1.0

    /// Scale factor for the navigation speech bubble's pop-in entrance.
    /// Starts at 0.5 and springs to 1.0 when the first character appears.
    @State private var navigationBubbleScale: CGFloat = 1.0

    /// True when the buddy is flying BACK to the cursor after pointing.
    /// Only during the return flight can cursor movement cancel the animation.
    @State private var isReturningToCursor: Bool = false

    private let fullWelcomeMessage = "hey! i'm openclicky"

    /// Puts the dictation pen just clear of the waveform's right edge (five
    /// 2 pt bars with 2 pt gaps, about 18 pt wide, centred on the cursor).
    private static let dictationPenOffsetFromWaveform: CGFloat = 16

    private var isShowingWaveform: Bool {
        companionManager.voiceState == .listening
            || companionManager.voiceState == .dictating
            || companionManager.voiceState == .dictatingHandsFree
    }

    /// The cursor fades in slowly on onboarding so the user notices it
    /// before the welcome bubble starts typing.
    private static let welcomeCursorFadeInDuration: TimeInterval = 2.0
    /// Delay between typed welcome characters, quick enough to read as typing.
    private static let welcomeTypingCharacterInterval: TimeInterval = 0.03
    /// How long the fully typed welcome stays up before fading: long enough
    /// to read the short greeting before the pointing demo takes over.
    private static let welcomeBubbleHoldDurationBeforeFade: TimeInterval = 2.0
    private static let welcomeBubbleFadeOutDuration: TimeInterval = 0.5

    private let navigationPointerPhrases = [
        "right here!",
        "this one!",
        "over here!",
        "click this!",
        "here it is!",
        "found it!"
    ]

    var body: some View {
        ZStack {
            // Nearly transparent background (helps with compositing)
            Color.black.opacity(0.001)

            // Welcome speech bubble (first launch only)
            if isCursorOnThisScreen && showWelcome && !welcomeText.isEmpty {
                Text(welcomeText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorBlue)
                            .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.5), radius: 6, x: 0, y: 0)
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: SizePreferenceKey.self, value: geo.size)
                        }
                    )
                    // bubbleOpacity is animated explicitly by the welcome
                    // sequence; an implicit animation here would override its
                    // hold delay and completion timing.
                    .opacity(bubbleOpacity)
                    .position(x: cursorPosition.x + 10 + (bubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .onPreferenceChange(SizePreferenceKey.self) { newSize in
                        bubbleSize = newSize
                    }
            }

            // Onboarding prompt — "press <shortcut> and introduce yourself" streamed after the onboarding demo
            if isCursorOnThisScreen && companionManager.showOnboardingPrompt && !companionManager.onboardingPromptText.isEmpty {
                Text(companionManager.onboardingPromptText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorBlue)
                            .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.5), radius: 6, x: 0, y: 0)
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: SizePreferenceKey.self, value: geo.size)
                        }
                    )
                    .opacity(companionManager.onboardingPromptOpacity)
                    .position(x: cursorPosition.x + 10 + (bubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .animation(.easeOut(duration: 0.4), value: companionManager.onboardingPromptOpacity)
                    .onPreferenceChange(SizePreferenceKey.self) { newSize in
                        bubbleSize = newSize
                    }
            }

            // Navigation pointer bubble — shown when buddy arrives at a detected element.
            // Pops in with a scale-bounce (0.5x → 1.0x spring) and a bright initial
            // glow that settles, creating a "materializing" effect.
            if buddyNavigationMode == .pointingAtTarget && !navigationBubbleText.isEmpty {
                Text(navigationBubbleText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorBlue)
                            .shadow(
                                color: DS.Colors.overlayCursorBlue.opacity(0.5 + (1.0 - navigationBubbleScale) * 1.0),
                                radius: 6 + (1.0 - navigationBubbleScale) * 16,
                                x: 0, y: 0
                            )
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geo in
                            Color.clear
                                .preference(key: NavigationBubbleSizePreferenceKey.self, value: geo.size)
                        }
                    )
                    .scaleEffect(navigationBubbleScale)
                    .opacity(navigationBubbleOpacity)
                    .position(x: cursorPosition.x + 10 + (navigationBubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .animation(.spring(response: 0.4, dampingFraction: 0.6), value: navigationBubbleScale)
                    .animation(.easeOut(duration: 0.5), value: navigationBubbleOpacity)
                    .onPreferenceChange(NavigationBubbleSizePreferenceKey.self) { newSize in
                        navigationBubbleSize = newSize
                    }
            }

            // Blue triangle cursor — shown when idle or while the answer is being spoken (responding).
            // All three states (triangle, waveform, spinner) stay in the view tree
            // permanently and cross-fade via opacity so SwiftUI doesn't remove/re-insert
            // them (which caused a visible cursor "pop").
            //
            // During cursor following: fast spring animation for snappy tracking.
            // During navigation: NO implicit animation — the frame-by-frame bezier
            // timer controls position directly at 60fps for a smooth arc flight.
            Triangle()
                .fill(DS.Colors.overlayCursorBlue)
                .frame(width: 16, height: 16)
                .rotationEffect(.degrees(triangleRotationDegrees))
                .shadow(color: DS.Colors.overlayCursorBlue, radius: 8 + (buddyFlightScale - 1.0) * 20, x: 0, y: 0)
                .scaleEffect(buddyFlightScale)
                .opacity(buddyIsVisibleOnThisScreen && (companionManager.voiceState == .idle || companionManager.voiceState == .responding) ? cursorOpacity : 0)
                .position(cursorPosition)
                .animation(
                    buddyNavigationMode == .followingCursor
                        ? .spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0)
                        : nil,
                    value: cursorPosition
                )
                .animation(.easeIn(duration: 0.25), value: companionManager.voiceState)
                .animation(
                    buddyNavigationMode == .navigatingToTarget ? nil : .easeInOut(duration: 0.3),
                    value: triangleRotationDegrees
                )

            // Blue waveform — replaces the triangle while listening or dictating
            BlueCursorWaveformView(audioPowerLevel: companionManager.currentAudioPowerLevel)
                .opacity(buddyIsVisibleOnThisScreen && isShowingWaveform ? cursorOpacity : 0)
                .position(cursorPosition)
                .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                .animation(.easeIn(duration: 0.15), value: companionManager.voiceState)

            // Pen beside the waveform while dictating, so typing into the
            // focused field reads differently from asking OpenClicky.
            Image(systemName: "pencil")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(DS.Colors.overlayCursorBlue)
                .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.6), radius: 6, x: 0, y: 0)
                .opacity(buddyIsVisibleOnThisScreen && companionManager.voiceState == .dictating ? cursorOpacity : 0)
                .position(x: cursorPosition.x + Self.dictationPenOffsetFromWaveform, y: cursorPosition.y)
                .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                .animation(.easeIn(duration: 0.15), value: companionManager.voiceState)
                .accessibilityHidden(true)

            // A circled pen during hands-free dictation: it keeps recording
            // with no key held, so it must not look like a hold. VoiceOver
            // hears it from DictationController's announcement instead.
            Image(systemName: "pencil.circle.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(DS.Colors.overlayCursorBlue)
                .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.6), radius: 6, x: 0, y: 0)
                .opacity(buddyIsVisibleOnThisScreen && companionManager.voiceState == .dictatingHandsFree ? cursorOpacity : 0)
                .position(x: cursorPosition.x + Self.dictationPenOffsetFromWaveform, y: cursorPosition.y)
                .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                .animation(.easeIn(duration: 0.15), value: companionManager.voiceState)
                .accessibilityHidden(true)

            // A dictation notice ("Copied. Press ⌘V to paste") by the cursor.
            if buddyIsVisibleOnThisScreen {
                DictationNoticeBubbleView(
                    dictationController: companionManager.dictationController,
                    cursorPosition: cursorPosition
                )
            }

            // Blue spinner — shown while processing: finishing the transcript, then waiting for the agent until its first sentence is spoken
            BlueCursorSpinnerView()
                .opacity(buddyIsVisibleOnThisScreen && companionManager.voiceState == .processing ? cursorOpacity : 0)
                .position(cursorPosition)
                .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                .animation(.easeIn(duration: 0.15), value: companionManager.voiceState)

            // Caption of the sentence being spoken (with Captions on), or of
            // an answer shown instead of spoken during a call (always), at the
            // bottom centre of the screen the buddy is on (where it's
            // pointing, during a flight to another screen), so only one
            // screen shows it.
            if buddyIsVisibleOnThisScreen {
                SpeechCaptionView(
                    localSpeechSynthesizer: companionManager.localSpeechSynthesizer,
                    answerSpeechRouter: companionManager.answerSpeechRouter,
                    isCaptionsEnabled: companionManager.isCaptionsEnabled,
                    screenFrame: screenFrame
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }

        }
        .frame(width: screenFrame.width, height: screenFrame.height)
        .ignoresSafeArea()
        .onAppear {
            // Set initial cursor position immediately before starting animation
            let mouseLocation = NSEvent.mouseLocation
            isCursorOnThisScreen = screenFrame.contains(mouseLocation)

            let swiftUIPosition = convertScreenPointToSwiftUICoordinates(mouseLocation)
            self.cursorPosition = CGPoint(x: swiftUIPosition.x + 35, y: swiftUIPosition.y + 25)

            startTrackingCursor()

            // Only play the welcome during onboarding, and only on the
            // screen the cursor starts on.
            if let onboardingSequenceIdentifier, isCursorOnThisScreen {
                self.bubbleOpacity = 0.0
                withAnimation(.easeIn(duration: Self.welcomeCursorFadeInDuration)) {
                    self.cursorOpacity = 1.0
                } completion: {
                    startWelcomeAnimation(onboardingSequenceIdentifier: onboardingSequenceIdentifier)
                }
            } else {
                self.cursorOpacity = 1.0
            }
        }
        .onDisappear {
            timer?.invalidate()
            welcomeTypingTimer?.invalidate()
            navigationAnimationTimer?.invalidate()
        }
        .onChange(of: companionManager.detectedElementScreenLocation) { newLocation in
            // When a UI element location is detected, navigate the buddy to
            // that position so it points at the element.
            guard let screenLocation = newLocation,
                  let displayFrame = companionManager.detectedElementDisplayFrame else {
                return
            }

            // Only navigate if the target is on THIS screen
            guard screenFrame.contains(CGPoint(x: displayFrame.midX, y: displayFrame.midY))
                  || displayFrame == screenFrame else {
                return
            }

            startNavigatingToElement(screenLocation: screenLocation)
        }
    }

    /// Whether the buddy triangle should be visible on this screen.
    /// True when cursor is on this screen during normal following, or
    /// when navigating/pointing at a target on this screen. When another
    /// screen is navigating (detectedElementScreenLocation is set but this
    /// screen isn't the one animating), hide the cursor so only one buddy
    /// is ever visible at a time.
    private var buddyIsVisibleOnThisScreen: Bool {
        switch buddyNavigationMode {
        case .followingCursor:
            // If another screen's BlueCursorView is navigating to an element,
            // hide the cursor on this screen to prevent a duplicate buddy
            if companionManager.detectedElementScreenLocation != nil {
                return false
            }
            return isCursorOnThisScreen
        case .navigatingToTarget, .pointingAtTarget:
            return true
        }
    }

    // MARK: - Cursor Tracking

    private func startTrackingCursor() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.016, repeats: true) { _ in
            // Runs at 60 Hz per screen, so only write state when it changes.
            let mouseLocation = NSEvent.mouseLocation
            let isMouseOnThisScreen = self.screenFrame.contains(mouseLocation)
            if self.isCursorOnThisScreen != isMouseOnThisScreen {
                self.isCursorOnThisScreen = isMouseOnThisScreen
            }

            // During forward flight or pointing, the buddy is NOT interrupted by
            // mouse movement — it completes its full animation and return flight.
            // Only during the RETURN flight do we allow cursor movement to cancel
            // (so the buddy snaps to following if the user moves while it's flying back).
            if self.buddyNavigationMode == .navigatingToTarget && self.isReturningToCursor {
                let currentMouseInSwiftUI = self.convertScreenPointToSwiftUICoordinates(mouseLocation)
                let distanceFromNavigationStart = hypot(
                    currentMouseInSwiftUI.x - self.cursorPositionWhenNavigationStarted.x,
                    currentMouseInSwiftUI.y - self.cursorPositionWhenNavigationStarted.y
                )
                if distanceFromNavigationStart > 100 {
                    cancelNavigationAndResumeFollowing()
                }
                return
            }

            // During forward navigation or pointing, just skip cursor tracking
            if self.buddyNavigationMode != .followingCursor {
                return
            }

            // Normal cursor following
            let swiftUIPosition = self.convertScreenPointToSwiftUICoordinates(mouseLocation)
            let buddyX = swiftUIPosition.x + 35
            let buddyY = swiftUIPosition.y + 25
            let newCursorPosition = CGPoint(x: buddyX, y: buddyY)
            if self.cursorPosition != newCursorPosition {
                self.cursorPosition = newCursorPosition
            }
        }
    }

    /// Converts a macOS screen point (AppKit, bottom-left origin) to SwiftUI
    /// coordinates (top-left origin) relative to this screen's overlay window.
    private func convertScreenPointToSwiftUICoordinates(_ screenPoint: CGPoint) -> CGPoint {
        let x = screenPoint.x - screenFrame.origin.x
        let y = (screenFrame.origin.y + screenFrame.height) - screenPoint.y
        return CGPoint(x: x, y: y)
    }

    // MARK: - Element Navigation

    /// Starts animating the buddy toward a detected UI element location.
    private func startNavigatingToElement(screenLocation: CGPoint) {
        // Don't interrupt the welcome animation. The target is dropped, so
        // clear it: while it stays set, every screen hides the buddy waiting
        // for a flight that will never happen.
        guard !showWelcome || welcomeText.isEmpty else {
            companionManager.clearDetectedElementLocation()
            return
        }

        // Convert the AppKit screen location to SwiftUI coordinates for this screen
        let targetInSwiftUI = convertScreenPointToSwiftUICoordinates(screenLocation)

        // Offset the target so the buddy sits beside the element rather than
        // directly on top of it — 8px to the right, 12px below.
        let offsetTarget = CGPoint(
            x: targetInSwiftUI.x + 8,
            y: targetInSwiftUI.y + 12
        )

        // Clamp target to screen bounds with padding
        let clampedTarget = CGPoint(
            x: max(20, min(offsetTarget.x, screenFrame.width - 20)),
            y: max(20, min(offsetTarget.y, screenFrame.height - 20))
        )

        // Record the current cursor position so we can detect if the user
        // moves the mouse enough to cancel the return flight
        let mouseLocation = NSEvent.mouseLocation
        cursorPositionWhenNavigationStarted = convertScreenPointToSwiftUICoordinates(mouseLocation)

        // Enter navigation mode — stop cursor following
        buddyNavigationMode = .navigatingToTarget
        isReturningToCursor = false

        animateBezierFlightArc(to: clampedTarget) {
            guard self.buddyNavigationMode == .navigatingToTarget else { return }
            self.startPointingAtElement()
        }
    }

    /// Animates the buddy along a quadratic bezier arc from its current position
    /// to the specified destination. The triangle rotates to face its direction
    /// of travel (tangent to the curve) each frame, scales up at the midpoint
    /// for a "swooping" feel, and the glow intensifies during flight.
    private func animateBezierFlightArc(
        to destination: CGPoint,
        onComplete: @escaping () -> Void
    ) {
        navigationAnimationTimer?.invalidate()

        let startPosition = cursorPosition
        let endPosition = destination

        let deltaX = endPosition.x - startPosition.x
        let deltaY = endPosition.y - startPosition.y
        let distance = hypot(deltaX, deltaY)

        // Flight duration scales with distance: short hops are quick, long
        // flights are more dramatic. Clamped to 0.6s–1.4s.
        let flightDurationSeconds = min(max(distance / 800.0, 0.6), 1.4)
        let frameInterval: Double = 1.0 / 60.0
        let totalFrames = Int(flightDurationSeconds / frameInterval)
        var currentFrame = 0

        // Control point for the quadratic bezier arc. Offset the midpoint
        // upward (negative Y in SwiftUI) so the buddy flies in a parabolic arc.
        let midPoint = CGPoint(
            x: (startPosition.x + endPosition.x) / 2.0,
            y: (startPosition.y + endPosition.y) / 2.0
        )
        let arcHeight = min(distance * 0.2, 80.0)
        let controlPoint = CGPoint(x: midPoint.x, y: midPoint.y - arcHeight)

        navigationAnimationTimer = Timer.scheduledTimer(withTimeInterval: frameInterval, repeats: true) { _ in
            currentFrame += 1

            if currentFrame > totalFrames {
                self.navigationAnimationTimer?.invalidate()
                self.navigationAnimationTimer = nil
                self.cursorPosition = endPosition
                self.buddyFlightScale = 1.0
                onComplete()
                return
            }

            // Linear progress 0→1 over the flight duration
            let linearProgress = Double(currentFrame) / Double(totalFrames)

            // Smoothstep easeInOut: 3t² - 2t³ (Hermite interpolation)
            let t = linearProgress * linearProgress * (3.0 - 2.0 * linearProgress)

            // Quadratic bezier: B(t) = (1-t)²·P0 + 2(1-t)t·P1 + t²·P2
            let oneMinusT = 1.0 - t
            let bezierX = oneMinusT * oneMinusT * startPosition.x
                        + 2.0 * oneMinusT * t * controlPoint.x
                        + t * t * endPosition.x
            let bezierY = oneMinusT * oneMinusT * startPosition.y
                        + 2.0 * oneMinusT * t * controlPoint.y
                        + t * t * endPosition.y

            self.cursorPosition = CGPoint(x: bezierX, y: bezierY)

            // Rotation: face the direction of travel by computing the tangent
            // to the bezier curve. B'(t) = 2(1-t)(P1-P0) + 2t(P2-P1)
            let tangentX = 2.0 * oneMinusT * (controlPoint.x - startPosition.x)
                         + 2.0 * t * (endPosition.x - controlPoint.x)
            let tangentY = 2.0 * oneMinusT * (controlPoint.y - startPosition.y)
                         + 2.0 * t * (endPosition.y - controlPoint.y)
            // +90° offset because the triangle's "tip" points up at 0° rotation,
            // and atan2 returns 0° for rightward movement
            self.triangleRotationDegrees = atan2(tangentY, tangentX) * (180.0 / .pi) + 90.0

            // Scale pulse: sin curve peaks at midpoint of the flight.
            // Buddy grows to ~1.3x at the apex, then shrinks back to 1.0x on landing.
            let scalePulse = sin(linearProgress * .pi)
            self.buddyFlightScale = 1.0 + scalePulse * 0.3
        }
    }

    /// Transitions to pointing mode — shows a speech bubble with a bouncy
    /// scale-in entrance and variable-speed character streaming.
    private func startPointingAtElement() {
        buddyNavigationMode = .pointingAtTarget

        // Rotate back to default pointer angle now that we've arrived
        triangleRotationDegrees = -35.0

        // Reset navigation bubble state — start small for the scale-bounce entrance
        navigationBubbleText = ""
        navigationBubbleOpacity = 1.0
        navigationBubbleSize = .zero
        navigationBubbleScale = 0.5

        // Use custom bubble text from the companion manager (e.g. onboarding demo)
        // if available, otherwise fall back to a random pointer phrase
        let pointerPhrase = companionManager.detectedElementBubbleText
            ?? navigationPointerPhrases.randomElement()
            ?? "right here!"

        streamNavigationBubbleCharacter(phrase: pointerPhrase, characterIndex: 0) {
            // All characters streamed — hold for 3 seconds, then fly back
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                guard self.buddyNavigationMode == .pointingAtTarget else { return }
                self.navigationBubbleOpacity = 0.0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard self.buddyNavigationMode == .pointingAtTarget else { return }
                    self.startFlyingBackToCursor()
                }
            }
        }
    }

    /// Streams the navigation bubble text one character at a time with variable
    /// delays (30–60ms) for a natural "speaking" rhythm.
    private func streamNavigationBubbleCharacter(
        phrase: String,
        characterIndex: Int,
        onComplete: @escaping () -> Void
    ) {
        guard buddyNavigationMode == .pointingAtTarget else { return }
        guard characterIndex < phrase.count else {
            onComplete()
            return
        }

        let charIndex = phrase.index(phrase.startIndex, offsetBy: characterIndex)
        navigationBubbleText.append(phrase[charIndex])

        // On the first character, trigger the scale-bounce entrance
        if characterIndex == 0 {
            navigationBubbleScale = 1.0
        }

        let characterDelay = Double.random(in: 0.03...0.06)
        DispatchQueue.main.asyncAfter(deadline: .now() + characterDelay) {
            self.streamNavigationBubbleCharacter(
                phrase: phrase,
                characterIndex: characterIndex + 1,
                onComplete: onComplete
            )
        }
    }

    /// Flies the buddy back to the current cursor position after pointing is done.
    private func startFlyingBackToCursor() {
        let mouseLocation = NSEvent.mouseLocation
        let cursorInSwiftUI = convertScreenPointToSwiftUICoordinates(mouseLocation)
        let cursorWithTrackingOffset = CGPoint(x: cursorInSwiftUI.x + 35, y: cursorInSwiftUI.y + 25)

        cursorPositionWhenNavigationStarted = cursorInSwiftUI

        buddyNavigationMode = .navigatingToTarget
        isReturningToCursor = true

        animateBezierFlightArc(to: cursorWithTrackingOffset) {
            self.finishNavigationAndResumeFollowing()
        }
    }

    /// Cancels an in-progress navigation because the user moved the cursor.
    private func cancelNavigationAndResumeFollowing() {
        navigationAnimationTimer?.invalidate()
        navigationAnimationTimer = nil
        navigationBubbleText = ""
        navigationBubbleOpacity = 0.0
        navigationBubbleScale = 1.0
        buddyFlightScale = 1.0
        finishNavigationAndResumeFollowing()
    }

    /// Returns the buddy to normal cursor-following mode after navigation completes.
    private func finishNavigationAndResumeFollowing() {
        navigationAnimationTimer?.invalidate()
        navigationAnimationTimer = nil
        buddyNavigationMode = .followingCursor
        isReturningToCursor = false
        triangleRotationDegrees = -35.0
        buddyFlightScale = 1.0
        navigationBubbleText = ""
        navigationBubbleOpacity = 0.0
        navigationBubbleScale = 1.0
        companionManager.detectedElementPointingDidFinish()
    }

    // MARK: - Welcome Animation

    /// Types "hey! i'm openclicky", holds it, fades it out, then tells
    /// CompanionManager the welcome is done so the pointing demo can start.
    private func startWelcomeAnimation(onboardingSequenceIdentifier: UUID) {
        withAnimation(.easeIn(duration: 0.4)) {
            self.bubbleOpacity = 1.0
        }

        welcomeTypingTimer?.invalidate()
        welcomeTypingTimer = Timer.scheduledTimer(
            withTimeInterval: Self.welcomeTypingCharacterInterval,
            repeats: true
        ) { _ in
            // Scheduled on the main run loop, so this always fires on the main actor.
            MainActor.assumeIsolated {
                typeNextWelcomeCharacter(onboardingSequenceIdentifier: onboardingSequenceIdentifier)
            }
        }
    }

    private func typeNextWelcomeCharacter(onboardingSequenceIdentifier: UUID) {
        let typedCharacterCount = welcomeText.count
        guard typedCharacterCount < fullWelcomeMessage.count else {
            finishWelcomeAnimation(onboardingSequenceIdentifier: onboardingSequenceIdentifier)
            return
        }
        let nextCharacterIndex = fullWelcomeMessage.index(fullWelcomeMessage.startIndex, offsetBy: typedCharacterCount)
        welcomeText.append(fullWelcomeMessage[nextCharacterIndex])
    }

    private func finishWelcomeAnimation(onboardingSequenceIdentifier: UUID) {
        welcomeTypingTimer?.invalidate()
        welcomeTypingTimer = nil

        // The hold is the fade's delay, so the completion fires once the
        // bubble is actually gone rather than after a separately timed guess.
        let holdThenFadeOutAnimation = Animation
            .easeOut(duration: Self.welcomeBubbleFadeOutDuration)
            .delay(Self.welcomeBubbleHoldDurationBeforeFade)
        withAnimation(holdThenFadeOutAnimation) {
            self.bubbleOpacity = 0.0
        } completion: {
            self.showWelcome = false
            companionManager.onboardingWelcomeAnimationDidFinish(onboardingSequenceIdentifier: onboardingSequenceIdentifier)
        }
    }
}

// MARK: - Blue Cursor Waveform

/// A small blue waveform that replaces the triangle cursor while
/// the user is holding the push-to-talk shortcut and speaking.
private struct BlueCursorWaveformView: View {
    let audioPowerLevel: CGFloat

    private let barCount = 5
    private let listeningBarProfile: [CGFloat] = [0.4, 0.7, 1.0, 0.7, 0.4]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 36.0)) { timelineContext in
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<barCount, id: \.self) { barIndex in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(DS.Colors.overlayCursorBlue)
                        .frame(
                            width: 2,
                            height: barHeight(
                                for: barIndex,
                                timelineDate: timelineContext.date
                            )
                        )
                }
            }
            .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.6), radius: 6, x: 0, y: 0)
            .animation(.linear(duration: 0.08), value: audioPowerLevel)
        }
    }

    private func barHeight(for barIndex: Int, timelineDate: Date) -> CGFloat {
        let animationPhase = CGFloat(timelineDate.timeIntervalSinceReferenceDate * 3.6) + CGFloat(barIndex) * 0.35
        let normalizedAudioPowerLevel = max(audioPowerLevel - 0.008, 0)
        let easedAudioPowerLevel = pow(min(normalizedAudioPowerLevel * 2.85, 1), 0.76)
        let reactiveHeight = easedAudioPowerLevel * 10 * listeningBarProfile[barIndex]
        let idlePulse = (sin(animationPhase) + 1) / 2 * 1.5
        return 3 + reactiveHeight + idlePulse
    }
}

// MARK: - Dictation Notice

/// One line from dictation next to the cursor, in the same blue bubble as
/// the cursor's other messages: why it refused ("Can't dictate into password
/// fields"), or that the text went to the clipboard. DictationController
/// clears it after a few seconds and also announces it to VoiceOver, so the
/// bubble itself is hidden from VoiceOver. The overlay ignores the mouse, so
/// it has no hover or pointer behaviour.
private struct DictationNoticeBubbleView: View {
    @ObservedObject var dictationController: DictationController
    let cursorPosition: CGPoint

    @State private var noticeBubbleSize: CGSize = .zero

    var body: some View {
        ZStack {
            if let overlayNoticeText = dictationController.overlayNoticeText {
                Text(overlayNoticeText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(DS.Colors.overlayCursorBlue)
                            .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.5), radius: 6, x: 0, y: 0)
                    )
                    .fixedSize()
                    .overlay(
                        GeometryReader { geometry in
                            Color.clear
                                .preference(key: SizePreferenceKey.self, value: geometry.size)
                        }
                    )
                    .position(x: cursorPosition.x + 10 + (noticeBubbleSize.width / 2), y: cursorPosition.y + 18)
                    .animation(.spring(response: 0.2, dampingFraction: 0.6, blendDuration: 0), value: cursorPosition)
                    .onPreferenceChange(SizePreferenceKey.self) { newSize in
                        noticeBubbleSize = newSize
                    }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: dictationController.overlayNoticeText)
        .accessibilityHidden(true)
    }
}

// MARK: - Speech Caption

/// What OpenClicky is saying, as a caption: light text on a nearly opaque
/// dark plate with a hairline border, so it stays legible over any
/// background, light or dark. Two sources, never both at once:
/// - With Captions on, the sentence being heard, from the moment it's heard
///   until the next one is, gone once speech stops or the queue empties
///   (`LocalSpeechSynthesizer.sentenceBeingSpoken`).
/// - During a call, whatever the Captions setting, the answer shown instead
///   of spoken (`AnswerSpeechRouter.silentAnswerText`), until the next
///   interaction or a click. A long answer scrolls inside a capped plate,
///   pinned to its newest text.
///
/// Hidden from VoiceOver: spoken sentences are already heard, and announcing
/// them would talk over the speech; a silent answer's sentences are
/// announced by the router as they arrive. The overlay ignores the mouse, so
/// the caption has no hover or pointer behaviour.
private struct SpeechCaptionView: View {
    @ObservedObject var localSpeechSynthesizer: LocalSpeechSynthesizer
    @ObservedObject var answerSpeechRouter: AnswerSpeechRouter
    let isCaptionsEnabled: Bool
    /// The frame of the screen this caption is drawn on.
    let screenFrame: CGRect

    /// Keeps the caption in the middle of the screen rather than stretched
    /// edge to edge on a narrow display.
    static let maximumWidthFractionOfScreen: CGFloat = 0.6
    /// About 75 characters a line at the caption's font size, a comfortable
    /// reading length on a wide display.
    static let maximumReadableWidth: CGFloat = 640
    /// Gap between the caption and the bottom of the screen (or the Dock).
    static let bottomMargin: CGFloat = 48
    /// Large enough to read at a glance from normal viewing distance, and
    /// the size `maximumReadableWidth`'s line length is measured at.
    static let captionFontSize: CGFloat = 15
    /// Nearly opaque, so light text stays legible even over a white page,
    /// while a hint of what's behind keeps the plate from feeling like a hole.
    static let plateBackgroundOpacity: Double = 0.9
    /// A silent answer can run to paragraphs; the plate grows to about this
    /// many lines, so it never covers most of the screen, and then scrolls.
    static let maximumCaptionLineCount = 8
    /// The plate's height cap: `maximumCaptionLineCount` lines of the
    /// caption's font.
    static let maximumCaptionHeight = CGFloat(maximumCaptionLineCount)
        * NSLayoutManager().defaultLineHeight(for: .systemFont(ofSize: captionFontSize, weight: .medium))

    private var captionText: String? {
        if let silentAnswerText = answerSpeechRouter.silentAnswerText {
            return silentAnswerText
        }
        return isCaptionsEnabled ? localSpeechSynthesizer.sentenceBeingSpoken : nil
    }

    private var maximumCaptionWidth: CGFloat {
        min(screenFrame.width * Self.maximumWidthFractionOfScreen, Self.maximumReadableWidth)
    }

    /// Space below the caption: the Dock's height when it sits at the bottom
    /// of this screen, plus a margin. Read from the live screen on every
    /// layout (the body re-runs for each new sentence), so moving, resizing
    /// or hiding the Dock is picked up without a screen-change listener.
    private var captionBottomInset: CGFloat {
        let screenVisibleFrame = NSScreen.screens.first { $0.frame == screenFrame }?.visibleFrame ?? screenFrame
        let dockHeightAtBottom = screenVisibleFrame.minY - screenFrame.minY
        return dockHeightAtBottom + Self.bottomMargin
    }

    var body: some View {
        ZStack {
            if let captionText {
                // A hidden copy of the text sizes the plate: as wide as the
                // wrapped text and as tall, up to `maximumCaptionHeight`
                // (a scroll view alone would fill all the space offered).
                // The scroll view on top shows the text. The overlay ignores
                // the mouse, so the user can't scroll it; it stays pinned to
                // the newest text instead.
                captionTextView(captionText)
                    .hidden()
                    .frame(maxHeight: Self.maximumCaptionHeight)
                    .fixedSize(horizontal: false, vertical: true)
                    .overlay {
                        ScrollViewReader { captionScrollViewProxy in
                            ScrollView(.vertical) {
                                captionTextView(captionText)
                                    .id(Self.captionTextScrollIdentifier)
                            }
                            // The overlay ignores the mouse, so a scroll bar
                            // (shown when "Show scroll bars" is Always, or a
                            // mouse is attached) would do nothing and narrow
                            // the text against the sizing copy.
                            .scrollIndicators(.never)
                            // Opens at the bottom when the text first overflows,
                            // and keeps the bottom in view as it grows (measured
                            // on macOS 27).
                            .defaultScrollAnchor(.bottom)
                            // Following growth only got its own anchor role in
                            // macOS 15 (`ScrollAnchorRole.sizeChanges`) and wasn't
                            // measured on macOS 14, so each new sentence also
                            // scrolls to the bottom explicitly.
                            .onChange(of: captionText) {
                                captionScrollViewProxy.scrollTo(Self.captionTextScrollIdentifier, anchor: .bottom)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                            .fill(DS.Colors.background.opacity(Self.plateBackgroundOpacity))
                            .overlay(
                                RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.8)
                            )
                            .shadow(color: .black.opacity(0.35), radius: 10, x: 0, y: 4)
                    )
                    .frame(maxWidth: maximumCaptionWidth)
                    .transition(.opacity)
            }
        }
        .padding(.bottom, captionBottomInset)
        .animation(.easeOut(duration: 0.15), value: captionText)
        .accessibilityHidden(true)
    }

    private static let captionTextScrollIdentifier = "captionText"

    private func captionTextView(_ captionText: String) -> some View {
        Text(captionText)
            .font(.system(size: Self.captionFontSize, weight: .medium))
            .foregroundColor(DS.Colors.textPrimary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Blue Cursor Spinner

/// A small blue spinning indicator that replaces the triangle cursor
/// while the AI is processing a voice input.
private struct BlueCursorSpinnerView: View {
    @State private var isSpinning = false

    var body: some View {
        Circle()
            .trim(from: 0.15, to: 0.85)
            .stroke(
                AngularGradient(
                    colors: [
                        DS.Colors.overlayCursorBlue.opacity(0.0),
                        DS.Colors.overlayCursorBlue
                    ],
                    center: .center
                ),
                style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
            )
            .frame(width: 14, height: 14)
            .rotationEffect(.degrees(isSpinning ? 360 : 0))
            .shadow(color: DS.Colors.overlayCursorBlue.opacity(0.6), radius: 6, x: 0, y: 0)
            .onAppear {
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) {
                    isSpinning = true
                }
            }
    }
}

// Manager for overlay windows — creates one per screen so the cursor
// buddy seamlessly follows the cursor across multiple monitors.
@MainActor
class OverlayWindowManager {
    /// One overlay window and the screen it was built for. The window's view
    /// maps every point with that frame, so the window is only ever kept for
    /// the same display at the same frame.
    private struct ScreenOverlayWindow {
        let overlayScreen: OverlayScreen
        let window: OverlayWindow
        /// Built with an onboarding run's identifier, so it may be the one
        /// playing that run's welcome. Windows added for screen changes never
        /// are.
        let isBuiltForOnboardingWelcome: Bool
    }

    private var screenOverlayWindows: [ScreenOverlayWindow] = []
    /// Set while the overlay is shown, from `showOverlay` until `hideOverlay`
    /// or `fadeOutAndHideOverlay`. Kept apart from the window list because the
    /// overlay can be shown with no screens at all (the lid closed with no
    /// display attached) and must still get windows when screens come back.
    /// Weak: `CompanionManager` owns this manager.
    private weak var companionManagerWhileShown: CompanionManager?
    private var screenRecordingVisibilityCancellable: AnyCancellable?

    /// The settings window can change "Show in screen recordings" while
    /// overlays are on screen, so they follow every change, the same way the
    /// menu bar panel does. `@Published` emits before the property changes,
    /// hence the emitted value is used. Overlays created later read the
    /// current value when they're made.
    init(isShownInScreenRecordingsPublisher: Published<Bool>.Publisher) {
        screenRecordingVisibilityCancellable = isShownInScreenRecordingsPublisher
            .sink { [weak self] isShownInScreenRecordings in
                let windowSharingType = CompanionManager.windowSharingType(
                    isShownInScreenRecordings: isShownInScreenRecordings
                )
                for screenOverlayWindow in self?.screenOverlayWindows ?? [] {
                    screenOverlayWindow.window.sharingType = windowSharingType
                }
            }
    }

    /// The screens as the overlay sees them now, in `NSScreen.screens` order.
    static func currentOverlayScreens() -> [OverlayScreen] {
        NSScreen.screens.map(Self.overlayScreen(for:))
    }

    /// The display ID is read without `NSScreen.displayID`'s fallback to 0,
    /// so a screen whose ID can't be read is never mistaken for another one
    /// that also has none.
    private static func overlayScreen(for screen: NSScreen) -> OverlayScreen {
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return OverlayScreen(displayID: displayID, frame: screen.frame)
    }

    /// Whether an overlay window is shown for a screen with exactly this
    /// frame, so a pointing target on that display has a view to fly in.
    func hasOverlayWindow(forScreenFrame screenFrame: CGRect) -> Bool {
        screenOverlayWindows.contains { $0.overlayScreen.frame == screenFrame }
    }

    /// Replaces any existing overlays with one per screen. Pass an
    /// `onboardingSequenceIdentifier` to play the onboarding welcome sequence
    /// for that run, or nil for a plain overlay.
    func showOverlay(onScreens screens: [NSScreen], companionManager: CompanionManager, onboardingSequenceIdentifier: UUID?) {
        // Hide any existing overlays
        hideOverlay()
        companionManagerWhileShown = companionManager

        for screen in screens {
            addOverlayWindow(
                for: Self.overlayScreen(for: screen),
                companionManager: companionManager,
                onboardingSequenceIdentifier: onboardingSequenceIdentifier
            )
        }
    }

    /// What `applyScreenReconciliation` would do for the screens as they are
    /// now, or nil while the overlay isn't shown (hidden, or fading out), so
    /// a screen change never brings a hidden overlay back.
    func reconciliationWithCurrentScreens() -> OverlayScreenReconciliation? {
        guard companionManagerWhileShown != nil else { return nil }
        return OverlayScreenReconciliation.reconciling(
            screensWithWindows: screenOverlayWindows.map(\.overlayScreen),
            with: Self.currentOverlayScreens()
        )
    }

    /// Whether applying `reconciliation` would take away a window built for
    /// an onboarding welcome. A plain window added for a new display and
    /// then rebuilt as its frame settles (macOS often posts a second change
    /// after a plug-in) doesn't count.
    func removesAnyOnboardingWelcomeWindow(_ reconciliation: OverlayScreenReconciliation) -> Bool {
        screenOverlayWindows.contains { screenOverlayWindow in
            screenOverlayWindow.isBuiltForOnboardingWelcome
                && reconciliation.screensToRemove.contains(screenOverlayWindow.overlayScreen)
        }
    }

    /// Removes the windows of displays that are gone or changed frame and
    /// adds plain windows (never an onboarding welcome) for new or changed
    /// displays. Windows of unchanged displays are left alone, so their
    /// cursor state carries on.
    func applyScreenReconciliation(_ reconciliation: OverlayScreenReconciliation) {
        guard let companionManager = companionManagerWhileShown else { return }

        for screenToRemove in reconciliation.screensToRemove {
            guard let removedIndex = screenOverlayWindows.firstIndex(where: { $0.overlayScreen == screenToRemove }) else {
                continue
            }
            let removedWindow = screenOverlayWindows.remove(at: removedIndex).window
            removedWindow.orderOut(nil)
            removedWindow.contentView = nil
        }
        for screenToAdd in reconciliation.screensToAdd {
            addOverlayWindow(for: screenToAdd, companionManager: companionManager, onboardingSequenceIdentifier: nil)
        }
    }

    private func addOverlayWindow(for overlayScreen: OverlayScreen, companionManager: CompanionManager, onboardingSequenceIdentifier: UUID?) {
        let window = OverlayWindow(screenFrame: overlayScreen.frame)
        window.sharingType = CompanionManager.windowSharingType(
            isShownInScreenRecordings: companionManager.isShownInScreenRecordings
        )

        let contentView = BlueCursorView(
            screenFrame: overlayScreen.frame,
            onboardingSequenceIdentifier: onboardingSequenceIdentifier,
            companionManager: companionManager
        )

        let hostingView = NSHostingView(rootView: contentView)
        hostingView.frame = overlayScreen.frame
        window.contentView = hostingView

        screenOverlayWindows.append(ScreenOverlayWindow(
            overlayScreen: overlayScreen,
            window: window,
            isBuiltForOnboardingWelcome: onboardingSequenceIdentifier != nil
        ))
        window.orderFrontRegardless()
    }

    func hideOverlay() {
        companionManagerWhileShown = nil
        for screenOverlayWindow in screenOverlayWindows {
            screenOverlayWindow.window.orderOut(nil)
            screenOverlayWindow.window.contentView = nil
        }
        screenOverlayWindows.removeAll()
    }

    /// Fades out overlay windows over `duration` seconds, then removes them.
    /// The overlay counts as hidden from the start of the fade, so a screen
    /// change during it adds nothing.
    func fadeOutAndHideOverlay(duration: TimeInterval = 0.4) {
        let windowsToFade = screenOverlayWindows.map(\.window)
        screenOverlayWindows.removeAll()
        companionManagerWhileShown = nil

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            for window in windowsToFade {
                window.animator().alphaValue = 0
            }
        }, completionHandler: {
            for window in windowsToFade {
                window.orderOut(nil)
                window.contentView = nil
            }
        })
    }
}
