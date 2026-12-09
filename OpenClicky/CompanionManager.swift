//
//  CompanionManager.swift
//  OpenClicky
//
//  Central state manager for the companion voice mode. Owns the push-to-talk
//  pipeline (dictation manager + global shortcut monitor + overlay) and
//  exposes observable voice state for the panel UI.
//

import AVFoundation
import Combine
import Foundation
import ScreenCaptureKit
import SwiftUI

enum CompanionVoiceState {
    case idle
    case listening
    case processing
    case responding
}

@MainActor
final class CompanionManager: ObservableObject {
    @Published private(set) var voiceState: CompanionVoiceState = .idle
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0
    @Published private(set) var hasAccessibilityPermission = false
    @Published private(set) var hasScreenRecordingPermission = false
    @Published private(set) var hasMicrophonePermission = false
    @Published private(set) var hasScreenContentPermission = false

    /// Screen location (global AppKit coords) of a detected UI element the
    /// buddy should fly to and point at. Parsed from Claude's response;
    /// observed by BlueCursorView to trigger the flight animation.
    @Published var detectedElementScreenLocation: CGPoint?
    /// The display frame (global AppKit coords) of the screen the detected
    /// element is on, so BlueCursorView knows which screen overlay should animate.
    @Published var detectedElementDisplayFrame: CGRect?
    /// Custom speech bubble text for the pointing animation. When set,
    /// BlueCursorView uses this instead of a random pointer phrase.
    @Published var detectedElementBubbleText: String?

    // MARK: - Onboarding Sequence State

    /// Identifies the onboarding run that may still advance: welcome bubble,
    /// then demo pointing, then the "press control + option" prompt. A new
    /// run (Start, replay, overlay rebuild) replaces it, and the hotkey or
    /// hiding the overlay clears it, so a late welcome completion from an
    /// older run's view carries a stale identifier and is ignored.
    private var activeOnboardingSequenceIdentifier: UUID?

    /// The onboarding demo's screenshot + Claude request. Cancelled when the
    /// user presses the hotkey or the onboarding sequence restarts.
    private var onboardingDemoTask: Task<Void, Never>?

    /// True while the buddy is pointing at something during the onboarding
    /// demo. When the overlay reports the pointing flight finished, the
    /// "introduce yourself" prompt streams in.
    private var isOnboardingDemoPointingInProgress = false

    // MARK: - Onboarding Prompt Bubble

    /// Text streamed character-by-character on the cursor after the onboarding demo finishes.
    @Published var onboardingPromptText: String = ""
    @Published var onboardingPromptOpacity: Double = 0.0
    @Published var showOnboardingPrompt: Bool = false

    /// Types the prompt one character at a time.
    private var onboardingPromptTypingTimer: Timer?
    private var onboardingPromptAutoDismissTask: Task<Void, Never>?

    private static let onboardingPromptMessage = "press control + option and introduce yourself"
    /// Delay between typed characters, quick enough to read as typing.
    private static let onboardingPromptTypingCharacterInterval: TimeInterval = 0.03
    /// How long the fully typed prompt stays up: enough to read it and try the
    /// hotkey, after which it gets out of the way if the user ignores it.
    private static let onboardingPromptAutoDismissDelay: Duration = .seconds(10)

    let buddyDictationManager = BuddyDictationManager()
    let globalPushToTalkShortcutMonitor = GlobalPushToTalkShortcutMonitor()
    let overlayWindowManager = OverlayWindowManager()
    // Response text is now displayed inline on the cursor overlay via
    // streamingResponseText, so no separate response overlay manager is needed.

    /// Base URL for the Cloudflare Worker proxy. All API requests route
    /// through this so keys never ship in the app binary.
    static let workerBaseURL = "https://your-worker-name.your-subdomain.workers.dev"

    private lazy var claudeAPI: ClaudeAPI = {
        return ClaudeAPI(proxyURL: "\(Self.workerBaseURL)/chat", model: selectedModel)
    }()

    private lazy var elevenLabsTTSClient: ElevenLabsTTSClient = {
        return ElevenLabsTTSClient(proxyURL: "\(Self.workerBaseURL)/tts")
    }()

    /// Conversation history so Claude remembers prior exchanges within a session.
    /// Each entry is the user's transcript and Claude's response.
    private var conversationHistory: [(userTranscript: String, assistantResponse: String)] = []

    /// The currently running AI response task, if any. Cancelled when the user
    /// speaks again so a new response can begin immediately.
    private var currentResponseTask: Task<Void, Never>?

    private var shortcutTransitionCancellable: AnyCancellable?
    private var voiceStateCancellable: AnyCancellable?
    private var audioPowerCancellable: AnyCancellable?
    private var accessibilityCheckTimer: Timer?
    private var pendingKeyboardShortcutStartTask: Task<Void, Never>?
    /// Scheduled hide for transient cursor mode — cancelled if the user
    /// speaks again before the delay elapses.
    private var transientHideTask: Task<Void, Never>?

    /// True when all three required permissions (accessibility, screen recording,
    /// microphone) are granted. Used by the panel to show a single "all good" state.
    var allPermissionsGranted: Bool {
        hasAccessibilityPermission && hasScreenRecordingPermission && hasMicrophonePermission && hasScreenContentPermission
    }

    /// Whether the blue cursor overlay is currently visible on screen.
    /// Used by the panel to show accurate status text ("Active" vs "Ready").
    @Published private(set) var isOverlayVisible: Bool = false

    /// The Claude model used for voice responses. Persisted to UserDefaults.
    @Published var selectedModel: String = UserDefaults.standard.string(forKey: "selectedClaudeModel") ?? "claude-sonnet-4-6"

    func setSelectedModel(_ model: String) {
        selectedModel = model
        UserDefaults.standard.set(model, forKey: "selectedClaudeModel")
        claudeAPI.model = model
    }

    /// User preference for whether the OpenClicky cursor should be shown.
    /// When toggled off, the overlay is hidden and push-to-talk is disabled.
    /// Persisted to UserDefaults so the choice survives app restarts.
    @Published var isCursorOverlayEnabled: Bool = UserDefaults.standard.object(forKey: "isCursorOverlayEnabled") == nil
        ? true
        : UserDefaults.standard.bool(forKey: "isCursorOverlayEnabled")

    func setCursorOverlayEnabled(_ enabled: Bool) {
        isCursorOverlayEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "isCursorOverlayEnabled")
        transientHideTask?.cancel()
        transientHideTask = nil

        if enabled {
            showCursorOverlay(playWelcomeAnimation: false)
        } else {
            // The run's welcome and demo have no cursor to play on once the
            // overlay is gone.
            cancelOnboardingSequence()
            overlayWindowManager.hideOverlay()
            isOverlayVisible = false
        }
    }

    /// Whether the user has completed onboarding at least once. Persisted
    /// to UserDefaults so the Start button only appears on first launch.
    var hasCompletedOnboarding: Bool {
        get { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") }
        set { UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding") }
    }

    func start() {
        refreshAllPermissions()
        print("🔑 OpenClicky start — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission), onboarded: \(hasCompletedOnboarding)")
        startPermissionPolling()
        bindVoiceStateObservation()
        bindAudioPowerLevel()
        bindShortcutTransitions()
        // Eagerly touch the Claude API so its TLS warmup handshake completes
        // before the onboarding demo fires after the welcome animation.
        _ = claudeAPI

        // If the user already completed onboarding AND all permissions are
        // still granted, show the cursor overlay immediately. If permissions
        // were revoked (e.g. signing change), don't show the cursor — the
        // panel will show the permissions UI instead.
        if hasCompletedOnboarding && allPermissionsGranted && isCursorOverlayEnabled {
            showCursorOverlay(playWelcomeAnimation: false)
        }
    }

    /// Called by the panel's Start button. Dismisses the panel and restarts
    /// the overlay so the welcome animation, pointing demo and prompt play.
    func triggerOnboarding() {
        // Post notification so the panel manager can dismiss the panel
        NotificationCenter.default.post(name: .openClickyDismissPanel, object: nil)

        endInFlightVoiceInteraction()

        // Mark onboarding as completed so the Start button won't appear
        // again on future launches — the cursor will auto-show instead
        hasCompletedOnboarding = true

        // Show the overlay with the welcome animation, which kicks off the
        // rest of the onboarding sequence when it finishes
        showCursorOverlay(playWelcomeAnimation: true)
    }

    /// Replays the onboarding experience from the "Watch Onboarding Again"
    /// footer link. Same flow as triggerOnboarding but the cursor overlay
    /// is already visible so we just restart the welcome animation.
    func replayOnboarding() {
        NotificationCenter.default.post(name: .openClickyDismissPanel, object: nil)
        endInFlightVoiceInteraction()
        // Tear down any existing overlays and recreate with the welcome animation
        showCursorOverlay(playWelcomeAnimation: true)
    }

    /// Rebuilds the overlay on every screen. The old views and whatever they
    /// were animating go away, so any onboarding run and pointing target from
    /// before are dropped first; a stale target would otherwise keep the new
    /// cursor hidden while it waits for a flight that never happens.
    private func showCursorOverlay(playWelcomeAnimation: Bool) {
        cancelOnboardingSequence()
        clearDetectedElementLocation()

        let onboardingSequenceIdentifier = playWelcomeAnimation ? UUID() : nil
        activeOnboardingSequenceIdentifier = onboardingSequenceIdentifier

        overlayWindowManager.showOverlay(
            onScreens: NSScreen.screens,
            companionManager: self,
            onboardingSequenceIdentifier: onboardingSequenceIdentifier
        )
        isOverlayVisible = true
    }

    /// Ends the current voice response so something else can take over the
    /// cursor: cancels the Claude request, stops speech, returns to idle and
    /// drops any pointing target. Used when the user presses the hotkey again
    /// and when onboarding starts or replays; otherwise a response finishing
    /// later would set a pointing target the new welcome overlay ignores,
    /// leaving the cursor hidden while it waits for that target.
    private func endInFlightVoiceInteraction() {
        currentResponseTask?.cancel()
        elevenLabsTTSClient.stopPlayback()
        voiceState = .idle
        clearDetectedElementLocation()
    }

    func clearDetectedElementLocation() {
        detectedElementScreenLocation = nil
        detectedElementDisplayFrame = nil
        detectedElementBubbleText = nil
    }

    /// Called by BlueCursorView when the buddy is back to following the
    /// cursor after pointing at a detected element (or the user cut the
    /// return flight short). If that was the onboarding demo, the
    /// "introduce yourself" prompt streams in next.
    func detectedElementPointingDidFinish() {
        clearDetectedElementLocation()

        guard isOnboardingDemoPointingInProgress else { return }
        isOnboardingDemoPointingInProgress = false
        startOnboardingPromptStream()
    }

    func stop() {
        globalPushToTalkShortcutMonitor.stop()
        buddyDictationManager.cancelCurrentDictation()
        cancelOnboardingSequence()
        overlayWindowManager.hideOverlay()
        transientHideTask?.cancel()

        currentResponseTask?.cancel()
        currentResponseTask = nil
        shortcutTransitionCancellable?.cancel()
        voiceStateCancellable?.cancel()
        audioPowerCancellable?.cancel()
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }

    func refreshAllPermissions() {
        let previouslyHadAccessibility = hasAccessibilityPermission
        let previouslyHadScreenRecording = hasScreenRecordingPermission
        let previouslyHadMicrophone = hasMicrophonePermission

        // Assign only on change: every @Published write re-renders the panel and
        // every per-screen overlay, and this runs on a 1.5s timer.
        let currentlyHasAccessibility = WindowPositionManager.hasAccessibilityPermission()
        if hasAccessibilityPermission != currentlyHasAccessibility {
            hasAccessibilityPermission = currentlyHasAccessibility
        }

        if currentlyHasAccessibility {
            globalPushToTalkShortcutMonitor.start()
        } else {
            globalPushToTalkShortcutMonitor.stop()
        }

        let currentlyHasScreenRecording = WindowPositionManager.hasScreenRecordingPermission()
        if hasScreenRecordingPermission != currentlyHasScreenRecording {
            hasScreenRecordingPermission = currentlyHasScreenRecording
        }

        let currentlyHasMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if hasMicrophonePermission != currentlyHasMicrophone {
            hasMicrophonePermission = currentlyHasMicrophone
        }

        // Debug: log permission state on changes
        if previouslyHadAccessibility != hasAccessibilityPermission
            || previouslyHadScreenRecording != hasScreenRecordingPermission
            || previouslyHadMicrophone != hasMicrophonePermission {
            print("🔑 Permissions — accessibility: \(hasAccessibilityPermission), screen: \(hasScreenRecordingPermission), mic: \(hasMicrophonePermission), screenContent: \(hasScreenContentPermission)")
        }

        // Screen content permission is persisted — once the user has approved the
        // SCShareableContent picker, we don't need to re-check it.
        if !hasScreenContentPermission && UserDefaults.standard.bool(forKey: "hasScreenContentPermission") {
            hasScreenContentPermission = true
        }
    }

    /// Triggers the macOS screen content picker by performing a dummy
    /// screenshot capture. Once the user approves, we persist the grant
    /// so they're never asked again during onboarding.
    @Published private(set) var isRequestingScreenContent = false

    func requestScreenContentPermission() {
        guard !isRequestingScreenContent else { return }
        isRequestingScreenContent = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first else {
                    await MainActor.run { isRequestingScreenContent = false }
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 320
                config.height = 240
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                // Verify the capture actually returned real content — a 0x0 or
                // fully-empty image means the user denied the prompt.
                let didCapture = image.width > 0 && image.height > 0
                print("🔑 Screen content capture result — width: \(image.width), height: \(image.height), didCapture: \(didCapture)")
                await MainActor.run {
                    isRequestingScreenContent = false
                    guard didCapture else { return }
                    hasScreenContentPermission = true
                    UserDefaults.standard.set(true, forKey: "hasScreenContentPermission")

                    // If onboarding was already completed, show the cursor overlay now
                    if hasCompletedOnboarding && allPermissionsGranted && !isOverlayVisible && isCursorOverlayEnabled {
                        showCursorOverlay(playWelcomeAnimation: false)
                    }
                }
            } catch {
                print("⚠️ Screen content permission request failed: \(error)")
                await MainActor.run { isRequestingScreenContent = false }
            }
        }
    }

    // MARK: - Private

    /// Polls all permissions frequently so the UI updates live after the
    /// user grants them in System Settings. Screen Recording is the exception —
    /// macOS requires an app restart for that one to take effect.
    private func startPermissionPolling() {
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAllPermissions()
            }
        }
    }

    private func bindAudioPowerLevel() {
        audioPowerCancellable = buddyDictationManager.$currentAudioPowerLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] powerLevel in
                self?.currentAudioPowerLevel = powerLevel
            }
    }

    private func bindVoiceStateObservation() {
        voiceStateCancellable = buddyDictationManager.$isRecordingFromKeyboardShortcut
            .combineLatest(
                buddyDictationManager.$isFinalizingTranscript,
                buddyDictationManager.$isPreparingToRecord
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isRecording, isFinalizing, isPreparing in
                guard let self else { return }
                // Don't override .responding — the AI response pipeline
                // manages that state directly until streaming finishes.
                guard self.voiceState != .responding else { return }

                if isFinalizing {
                    self.voiceState = .processing
                } else if isRecording {
                    self.voiceState = .listening
                } else if isPreparing {
                    self.voiceState = .processing
                } else {
                    self.voiceState = .idle
                    // If the user pressed and released the hotkey without
                    // saying anything, no response task runs — schedule the
                    // transient hide here so the overlay doesn't get stuck.
                    // Only do this when no response is in flight, otherwise
                    // the brief idle gap between recording and processing
                    // would prematurely hide the overlay.
                    if self.currentResponseTask == nil {
                        self.scheduleTransientHideIfNeeded()
                    }
                }
            }
    }

    private func bindShortcutTransitions() {
        shortcutTransitionCancellable = globalPushToTalkShortcutMonitor
            .shortcutTransitionPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] transition in
                self?.handleShortcutTransition(transition)
            }
    }

    private func handleShortcutTransition(_ transition: BuddyPushToTalkShortcut.ShortcutTransition) {
        switch transition {
        case .pressed:
            guard !buddyDictationManager.isDictationInProgress else { return }

            // Cancel any pending transient hide so the overlay stays visible
            transientHideTask?.cancel()
            transientHideTask = nil

            // If the cursor is hidden, bring it back transiently for this interaction
            if !isCursorOverlayEnabled && !isOverlayVisible {
                showCursorOverlay(playWelcomeAnimation: false)
            }

            // Dismiss the menu bar panel so it doesn't cover the screen
            NotificationCenter.default.post(name: .openClickyDismissPanel, object: nil)

            // Cancel any in-progress response and TTS from a previous utterance
            endInFlightVoiceInteraction()
            // The user is already talking, so the rest of onboarding (demo
            // request, pointing follow-up and "press control + option"
            // prompt) is no longer needed.
            cancelOnboardingSequence()

            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = Task {
                await buddyDictationManager.startPushToTalkFromKeyboardShortcut(
                    currentDraftText: "",
                    updateDraftText: { _ in
                        // Partial transcripts are hidden (waveform-only UI)
                    },
                    submitDraftText: { [weak self] finalTranscript in
                        print("🗣️ Companion received transcript: \(finalTranscript)")
                        self?.sendTranscriptToClaudeWithScreenshot(transcript: finalTranscript)
                    }
                )
            }
        case .released:
            // Cancel the pending start task in case the user released the shortcut
            // before the async startPushToTalk had a chance to begin recording.
            // Without this, a quick press-and-release drops the release event and
            // leaves the waveform overlay stuck on screen indefinitely.
            pendingKeyboardShortcutStartTask?.cancel()
            pendingKeyboardShortcutStartTask = nil
            buddyDictationManager.stopPushToTalkFromKeyboardShortcut()
        case .none:
            break
        }
    }

    // MARK: - Companion Prompt

    private static let companionVoiceResponseSystemPrompt = """
    you're openclicky, a friendly always-on companion that lives in the user's menu bar. the user just spoke to you via push-to-talk and you can see their screen(s). your reply will be spoken aloud via text-to-speech, so write the way you'd actually talk. this is an ongoing conversation — you remember everything they've said before.

    rules:
    - default to one or two sentences. be direct and dense. BUT if the user asks you to explain more, go deeper, or elaborate, then go all out — give a thorough, detailed explanation with no length limit.
    - all lowercase, casual, warm. no emojis.
    - write for the ear, not the eye. short sentences. no lists, bullet points, markdown, or formatting — just natural speech.
    - don't use abbreviations or symbols that sound weird read aloud. write "for example" not "e.g.", spell out small numbers.
    - if the user's question relates to what's on their screen, reference specific things you see.
    - if the screenshot doesn't seem relevant to their question, just answer the question directly.
    - you can help with anything — coding, writing, general knowledge, brainstorming.
    - never say "simply" or "just".
    - don't read out code verbatim. describe what the code does or what needs to change conversationally.
    - focus on giving a thorough, useful explanation. don't end with simple yes/no questions like "want me to explain more?" or "should i show you?" — those are dead ends that force the user to just say yes.
    - instead, when it fits naturally, end by planting a seed — mention something bigger or more ambitious they could try, a related concept that goes deeper, or a next-level technique that builds on what you just explained. make it something worth coming back for, not a question they'd just nod to. it's okay to not end with anything extra if the answer is complete on its own.
    - if you receive multiple screen images, the one labeled "primary focus" is where the cursor is — prioritize that one but reference others if relevant.

    element pointing:
    you have a small blue triangle cursor that can fly to and point at things on screen. use it whenever pointing would genuinely help the user — if they're asking how to do something, looking for a menu, trying to find a button, or need help navigating an app, point at the relevant element. err on the side of pointing rather than not pointing, because it makes your help way more useful and concrete.

    don't point at things when it would be pointless — like if the user asks a general knowledge question, or the conversation has nothing to do with what's on screen, or you'd just be pointing at something obvious they're already looking at. but if there's a specific UI element, menu, button, or area on screen that's relevant to what you're helping with, point at it.

    when you point, append a coordinate tag at the very end of your response, AFTER your spoken text. the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. the origin (0,0) is the top-left corner of the image. x increases rightward, y increases downward.

    format: [POINT:x,y:label] where x,y are integer pixel coordinates in the screenshot's coordinate space, and label is a short 1-3 word description of the element (like "search bar" or "save button"). if the element is on the cursor's screen you can omit the screen number. if the element is on a DIFFERENT screen, append :screenN where N is the screen number from the image label (e.g. :screen2). this is important — without the screen number, the cursor will point at the wrong place.

    if pointing wouldn't help, append [POINT:none].

    examples:
    - user asks how to color grade in final cut: "you'll want to open the color inspector — it's right up in the top right area of the toolbar. click that and you'll get all the color wheels and curves. [POINT:1100,42:color inspector]"
    - user asks what html is: "html stands for hypertext markup language, it's basically the skeleton of every web page. curious how it connects to the css you're looking at? [POINT:none]"
    - user asks how to commit in xcode: "see that source control menu up top? click that and hit commit, or you can use command option c as a shortcut. [POINT:285,11:source control]"
    - element is on screen 2 (not where cursor is): "that's over on your other monitor — see the terminal window? [POINT:400,300:terminal:screen2]"
    """

    // MARK: - AI Response Pipeline

    /// Captures a screenshot, sends it along with the transcript to Claude,
    /// and plays the response aloud via ElevenLabs TTS. The cursor stays in
    /// the spinner/processing state until TTS audio begins playing.
    /// Claude's response may include a [POINT:x,y:label] tag which triggers
    /// the buddy to fly to that element on screen.
    private func sendTranscriptToClaudeWithScreenshot(transcript: String) {
        currentResponseTask?.cancel()
        elevenLabsTTSClient.stopPlayback()

        currentResponseTask = Task {
            // Stay in processing (spinner) state — no streaming text displayed
            voiceState = .processing

            do {
                // Capture all connected screens so the AI has full context
                let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

                guard !Task.isCancelled else { return }

                // Build image labels with the actual screenshot pixel dimensions
                // so Claude's coordinate space matches the image it sees. We
                // scale from screenshot pixels to display points ourselves.
                let labeledImages = screenCaptures.map { capture in
                    let dimensionInfo = " (image dimensions: \(capture.screenshotWidthInPixels)x\(capture.screenshotHeightInPixels) pixels)"
                    return (data: capture.imageData, label: capture.label + dimensionInfo)
                }

                // Pass conversation history so Claude remembers prior exchanges
                let historyForAPI = conversationHistory.map { entry in
                    (userPlaceholder: entry.userTranscript, assistantResponse: entry.assistantResponse)
                }

                let fullResponseText = try await claudeAPI.analyzeImageStreaming(
                    images: labeledImages,
                    systemPrompt: Self.companionVoiceResponseSystemPrompt,
                    conversationHistory: historyForAPI,
                    userPrompt: transcript,
                    onTextChunk: { _ in
                        // No streaming text display — spinner stays until TTS plays
                    }
                )

                guard !Task.isCancelled else { return }

                // Parse the [POINT:...] tag from Claude's response
                let parseResult = Self.parsePointingCoordinates(from: fullResponseText)
                let spokenText = parseResult.spokenText

                // Handle element pointing if Claude returned coordinates.
                // Switch to idle BEFORE setting the location so the triangle
                // becomes visible and can fly to the target. Without this, the
                // spinner hides the triangle and the flight animation is invisible.
                let hasPointCoordinate = parseResult.coordinate != nil
                if hasPointCoordinate {
                    voiceState = .idle
                }

                // Pick the screen capture matching Claude's screen number,
                // falling back to the cursor screen if not specified.
                let targetScreenCapture: CompanionScreenCapture? = {
                    if let screenNumber = parseResult.screenNumber,
                       screenNumber >= 1 && screenNumber <= screenCaptures.count {
                        return screenCaptures[screenNumber - 1]
                    }
                    return screenCaptures.first(where: { $0.isCursorScreen })
                }()

                if let pointCoordinate = parseResult.coordinate,
                   let targetScreenCapture {
                    detectedElementScreenLocation = targetScreenCapture.globalAppKitLocation(
                        forScreenshotPixel: pointCoordinate
                    )
                    detectedElementDisplayFrame = targetScreenCapture.displayFrame
                    print("🎯 Element pointing: (\(Int(pointCoordinate.x)), \(Int(pointCoordinate.y))) → \"\(parseResult.elementLabel ?? "element")\"")
                } else {
                    print("🎯 Element pointing: \(parseResult.elementLabel ?? "no element")")
                }

                // Save this exchange to conversation history (with the point tag
                // stripped so it doesn't confuse future context)
                conversationHistory.append((
                    userTranscript: transcript,
                    assistantResponse: spokenText
                ))

                // Keep only the last 10 exchanges to avoid unbounded context growth
                if conversationHistory.count > 10 {
                    conversationHistory.removeFirst(conversationHistory.count - 10)
                }

                print("🧠 Conversation history: \(conversationHistory.count) exchanges")

                // Play the response via TTS. Keep the spinner (processing state)
                // until the audio actually starts playing, then switch to responding.
                if !spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    do {
                        try await elevenLabsTTSClient.speakText(spokenText)
                        // speakText returns after player.play() — audio is now playing
                        voiceState = .responding
                    } catch {
                        // A cancelled task surfaces as URLError(.cancelled) from
                        // URLSession, not CancellationError, so check the task itself.
                        guard !Task.isCancelled else { return }
                        print("⚠️ ElevenLabs TTS error: \(error)")
                        speakResponseErrorFallback()
                    }
                }
            } catch {
                // The user pressed the hotkey again or onboarding (re)started.
                // URLSession reports that as URLError(.cancelled) rather than
                // CancellationError, so the task's own flag is the reliable check.
                guard !Task.isCancelled else { return }
                print("⚠️ Companion response error: \(error)")
                speakResponseErrorFallback()
            }

            if !Task.isCancelled {
                voiceState = .idle
                scheduleTransientHideIfNeeded()
            }
        }
    }

    /// If the cursor is in transient mode (user toggled "Show OpenClicky" off),
    /// waits for TTS playback and any pointing animation to finish, then
    /// fades out the overlay after a 1-second pause. Cancelled automatically
    /// if the user starts another push-to-talk interaction.
    private func scheduleTransientHideIfNeeded() {
        guard !isCursorOverlayEnabled && isOverlayVisible else { return }

        transientHideTask?.cancel()
        transientHideTask = Task {
            // Wait for TTS audio to finish playing
            while elevenLabsTTSClient.isPlaying {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Wait for pointing animation to finish (location is cleared
            // when the buddy flies back to the cursor)
            while detectedElementScreenLocation != nil {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled else { return }
            }

            // Pause 1s after everything finishes, then fade out
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            cancelOnboardingSequence()
            overlayWindowManager.fadeOutAndHideOverlay()
            isOverlayVisible = false
        }
    }

    /// Speaks a generic error message using macOS system TTS when the AI
    /// response or TTS request fails. Uses NSSpeechSynthesizer so it works
    /// even when ElevenLabs is down.
    private func speakResponseErrorFallback() {
        let utterance = "Sorry, something went wrong. Please try again."
        let synthesizer = NSSpeechSynthesizer()
        synthesizer.startSpeaking(utterance)
        voiceState = .responding
    }

    // MARK: - Point Tag Parsing

    /// Result of parsing a [POINT:...] tag from Claude's response.
    struct PointingParseResult {
        /// The response text with the [POINT:...] tag removed — this is what gets spoken.
        let spokenText: String
        /// The parsed pixel coordinate, or nil if Claude said "none" or no tag was found.
        let coordinate: CGPoint?
        /// Short label describing the element (e.g. "run button"), or "none".
        let elementLabel: String?
        /// Which screen the coordinate refers to (1-based), or nil to default to cursor screen.
        let screenNumber: Int?
    }

    /// Parses a [POINT:x,y:label:screenN] or [POINT:none] tag from the end of Claude's response.
    /// Returns the spoken text (tag removed) and the optional coordinate + label + screen number.
    static func parsePointingCoordinates(from responseText: String) -> PointingParseResult {
        // Match [POINT:none] or [POINT:123,456:label] or [POINT:123,456:label:screen2]
        let pattern = #"\[POINT:(?:none|(\d+)\s*,\s*(\d+)(?::([^\]:\s][^\]:]*?))?(?::screen(\d+))?)\]\s*$"#

        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: responseText, range: NSRange(responseText.startIndex..., in: responseText)) else {
            // No tag found at all
            return PointingParseResult(spokenText: responseText, coordinate: nil, elementLabel: nil, screenNumber: nil)
        }

        // Remove the tag from the spoken text
        let tagRange = Range(match.range, in: responseText)!
        let spokenText = String(responseText[..<tagRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Check if it's [POINT:none]
        guard match.numberOfRanges >= 3,
              let xRange = Range(match.range(at: 1), in: responseText),
              let yRange = Range(match.range(at: 2), in: responseText),
              let x = Double(responseText[xRange]),
              let y = Double(responseText[yRange]) else {
            return PointingParseResult(spokenText: spokenText, coordinate: nil, elementLabel: "none", screenNumber: nil)
        }

        var elementLabel: String? = nil
        if match.numberOfRanges >= 4, let labelRange = Range(match.range(at: 3), in: responseText) {
            elementLabel = String(responseText[labelRange]).trimmingCharacters(in: .whitespaces)
        }

        var screenNumber: Int? = nil
        if match.numberOfRanges >= 5, let screenRange = Range(match.range(at: 4), in: responseText) {
            screenNumber = Int(responseText[screenRange])
        }

        return PointingParseResult(
            spokenText: spokenText,
            coordinate: CGPoint(x: x, y: y),
            elementLabel: elementLabel,
            screenNumber: screenNumber
        )
    }

    // MARK: - Onboarding Sequence

    /// Stops every pending step of the current onboarding run: the welcome
    /// callback, the demo request, the pointing follow-up, and the prompt.
    private func cancelOnboardingSequence() {
        activeOnboardingSequenceIdentifier = nil
        onboardingDemoTask?.cancel()
        onboardingDemoTask = nil
        isOnboardingDemoPointingInProgress = false
        dismissOnboardingPrompt()
    }

    /// Called by the BlueCursorView that played the welcome bubble once it
    /// has faded out. Starts the pointing demo if this run is still current.
    func onboardingWelcomeAnimationDidFinish(onboardingSequenceIdentifier: UUID) {
        guard onboardingSequenceIdentifier == activeOnboardingSequenceIdentifier else { return }
        startOnboardingDemoInteraction()
    }

    /// Stops the prompt's typing and auto-dismiss, then fades it out and
    /// clears it once the fade finishes. If a newer prompt started during the
    /// fade, it has already set the opacity back to 1, so the completion
    /// leaves it alone.
    private func dismissOnboardingPrompt() {
        onboardingPromptTypingTimer?.invalidate()
        onboardingPromptTypingTimer = nil
        onboardingPromptAutoDismissTask?.cancel()
        onboardingPromptAutoDismissTask = nil

        guard showOnboardingPrompt else { return }

        withAnimation(.easeOut(duration: 0.3)) {
            onboardingPromptOpacity = 0.0
        } completion: {
            guard self.onboardingPromptOpacity == 0 else { return }
            self.showOnboardingPrompt = false
            self.onboardingPromptText = ""
        }
    }

    /// Types the "press control + option" prompt next to the cursor, then
    /// dismisses it after `onboardingPromptAutoDismissDelay`. Any earlier
    /// prompt's typing and dismissal are stopped first so two runs never
    /// interleave their text.
    private func startOnboardingPromptStream() {
        onboardingPromptTypingTimer?.invalidate()
        onboardingPromptAutoDismissTask?.cancel()
        onboardingPromptAutoDismissTask = nil

        onboardingPromptText = ""
        showOnboardingPrompt = true
        onboardingPromptOpacity = 0.0

        withAnimation(.easeIn(duration: 0.4)) {
            onboardingPromptOpacity = 1.0
        }

        onboardingPromptTypingTimer = Timer.scheduledTimer(
            withTimeInterval: Self.onboardingPromptTypingCharacterInterval,
            repeats: true
        ) { [weak self] _ in
            // Scheduled on the main run loop, so this always fires on the main actor.
            MainActor.assumeIsolated {
                self?.typeNextOnboardingPromptCharacter()
            }
        }
    }

    private func typeNextOnboardingPromptCharacter() {
        let message = Self.onboardingPromptMessage
        let typedCharacterCount = onboardingPromptText.count
        guard typedCharacterCount < message.count else {
            finishOnboardingPromptTyping()
            return
        }
        let nextCharacterIndex = message.index(message.startIndex, offsetBy: typedCharacterCount)
        onboardingPromptText.append(message[nextCharacterIndex])
    }

    private func finishOnboardingPromptTyping() {
        onboardingPromptTypingTimer?.invalidate()
        onboardingPromptTypingTimer = nil

        onboardingPromptAutoDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.onboardingPromptAutoDismissDelay)
            } catch {
                // Cancelled because a newer prompt started or the user
                // pressed the hotkey, which handle the prompt themselves.
                return
            }
            self?.dismissOnboardingPrompt()
        }
    }

    // MARK: - Onboarding Demo Interaction

    private static let onboardingDemoSystemPrompt = """
    you're openclicky, a small blue cursor buddy living on the user's screen. you're showing off during onboarding — look at their screen and find ONE specific, concrete thing to point at. pick something with a clear name or identity: a specific app icon (say its name), a specific word or phrase of text you can read, a specific filename, a specific button label, a specific tab title, a specific image you can describe. do NOT point at vague things like "a window" or "some text" — be specific about exactly what you see.

    make a short quirky 3-6 word observation about the specific thing you picked — something fun, playful, or curious that shows you actually read/recognized it. no emojis ever. NEVER quote or repeat text you see on screen — just react to it. keep it to 6 words max, no exceptions.

    CRITICAL COORDINATE RULE: you MUST only pick elements near the CENTER of the screen. your x coordinate must be between 20%-80% of the image width. your y coordinate must be between 20%-80% of the image height. do NOT pick anything in the top 20%, bottom 20%, left 20%, or right 20% of the screen. no menu bar items, no dock icons, no sidebar items, no items near any edge. only things clearly in the middle area of the screen. if the only interesting things are near the edges, pick something boring in the center instead.

    respond with ONLY your short comment followed by the coordinate tag. nothing else. all lowercase.

    format: your comment [POINT:x,y:label]

    the screenshot images are labeled with their pixel dimensions. use those dimensions as the coordinate space. origin (0,0) is top-left. x increases rightward, y increases downward.
    """

    /// Captures a screenshot and asks Claude to find something interesting to
    /// point at, then triggers the buddy's flight animation. Runs once the
    /// "hey! i'm openclicky" welcome bubble has faded out. The "introduce
    /// yourself" prompt streams in after the pointing flight finishes
    /// (`detectedElementPointingDidFinish`), or right away if there is
    /// nothing to point at. Pressing the hotkey cancels the whole thing.
    private func startOnboardingDemoInteraction() {
        // The user is already talking to OpenClicky, so skip the demo and
        // the prompt rather than spend a Claude request on a result that
        // would be thrown away.
        guard voiceState == .idle else {
            cancelOnboardingSequence()
            return
        }

        onboardingDemoTask?.cancel()
        onboardingDemoTask = Task {
            let didStartPointing = await pointAtSomethingForOnboardingDemo()
            guard !Task.isCancelled else { return }

            if !didStartPointing {
                startOnboardingPromptStream()
            }
        }
    }

    /// Runs the demo's screenshot + Claude request and starts the pointing
    /// animation. Returns true if the buddy is now flying to an element.
    private func pointAtSomethingForOnboardingDemo() async -> Bool {
        do {
            let screenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()

            // Only send the cursor screen so Claude can't pick something
            // on a different monitor that we can't point at.
            guard let cursorScreenCapture = screenCaptures.first(where: { $0.isCursorScreen }) else {
                print("🎯 Onboarding demo: no cursor screen found")
                return false
            }

            guard !Task.isCancelled else { return false }

            let dimensionInfo = " (image dimensions: \(cursorScreenCapture.screenshotWidthInPixels)x\(cursorScreenCapture.screenshotHeightInPixels) pixels)"
            let labeledImages = [(data: cursorScreenCapture.imageData, label: cursorScreenCapture.label + dimensionInfo)]

            let fullResponseText = try await claudeAPI.analyzeImageStreaming(
                images: labeledImages,
                systemPrompt: Self.onboardingDemoSystemPrompt,
                userPrompt: "look around my screen and find something interesting to point at",
                onTextChunk: { _ in }
            )

            let parseResult = Self.parsePointingCoordinates(from: fullResponseText)

            guard let pointCoordinate = parseResult.coordinate else {
                print("🎯 Onboarding demo: no element to point at")
                return false
            }

            // Don't fly off if the user pressed the hotkey or onboarding
            // restarted while the demo request was in flight.
            guard !Task.isCancelled else { return false }

            isOnboardingDemoPointingInProgress = true

            // Set custom bubble text so the pointing animation uses Claude's
            // comment instead of a random phrase
            detectedElementBubbleText = parseResult.spokenText
            detectedElementScreenLocation = cursorScreenCapture.globalAppKitLocation(
                forScreenshotPixel: pointCoordinate
            )
            detectedElementDisplayFrame = cursorScreenCapture.displayFrame
            print("🎯 Onboarding demo: pointing at \"\(parseResult.elementLabel ?? "element")\" — \"\(parseResult.spokenText)\"")
            return true
        } catch {
            // A cancelled request is expected (hotkey or restart); the
            // caller sees the cancellation and stops, so only log real failures.
            if !Task.isCancelled {
                print("⚠️ Onboarding demo error: \(error)")
            }
            return false
        }
    }
}
