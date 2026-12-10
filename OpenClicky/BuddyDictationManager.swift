//
//  BuddyDictationManager.swift
//  OpenClicky
//
//  Push-to-talk dictation manager.
//  Captures microphone audio with AVAudioEngine, routes it into on-device
//  Apple speech recognition, and hands the final transcript back to the caller.
//

import AppKit
import AVFoundation
import Combine
import Foundation
import OpenClickyCore
import Speech

/// Why push-to-talk couldn't start listening, or stopped listening. Reported to
/// the caller so the hotkey is never a silent no-op; the panel shows the same
/// problem. `audioCaptureFailed` is also reported mid-recording when the
/// microphone goes away, and `speechRecognitionFailed` only mid-recording.
enum DictationStartFailure: Equatable {
    case microphoneOrSpeechRecognitionPermissionMissing
    case onDeviceRecognitionUnavailable
    case audioCaptureFailed
    case speechRecognitionFailed
}

/// Why the microphone's input format can't be tapped. Dictation reports it as
/// `audioCaptureFailed`; the level meter shows the description.
private enum MicrophoneInputFormatError: LocalizedError {
    case noUsableInput
    case sampleRateMismatch(hardwareSampleRate: Double, tapSampleRate: Double)

    var errorDescription: String? {
        switch self {
        case .noUsableInput:
            return "it reports no audio input"
        case .sampleRateMismatch(let hardwareSampleRate, let tapSampleRate):
            return "its sample rate changed while it was being set up (\(Int(hardwareSampleRate)) Hz, expected \(Int(tapSampleRate)) Hz)"
        }
    }
}

private struct BuddyDictationDraftCallbacks {
    let updateDraftText: (String) -> Void
    let submitDraftText: (String) -> Void
    let reportDictationFailure: (DictationStartFailure) -> Void
    let reportNothingHeard: () -> Void
}

@MainActor
final class BuddyDictationManager: NSObject, ObservableObject {
    /// After the shortcut is released the recognizer normally reports the
    /// final transcript within a few hundred milliseconds. If it never does,
    /// the session finishes with the latest partial transcript after this
    /// long, so a stuck recognizer can't leave push-to-talk unusable.
    private static let finalTranscriptFallbackDelaySeconds: TimeInterval = 1.8

    @Published private(set) var isRecordingFromKeyboardShortcut = false
    @Published private(set) var isFinalizingTranscript = false
    /// Changing it re-checks the microphone level meter, which must not hold
    /// the microphone while push-to-talk does.
    @Published private(set) var isPreparingToRecord = false {
        didSet { if oldValue != isPreparingToRecord { updateMicrophoneLevelMeterEngine() } }
    }
    @Published private(set) var currentAudioPowerLevel: CGFloat = 0

    /// The live level of the chosen microphone for the meter in Settings ›
    /// Voice, from 0 to 1. Zero while the meter isn't running.
    @Published private(set) var microphoneLevelMeterAudioLevel: CGFloat = 0
    /// Why the level meter couldn't start, or nil. Shown under the
    /// Microphone row.
    @Published private(set) var microphoneLevelMeterFailureExplanation: String?

    /// Sends when one of OpenClicky's own microphone engines (dictation or
    /// the level meter) stops. `MicrophoneUseMonitor` re-reads then, because
    /// another app that stopped recording while OpenClicky's engine ran left
    /// the device running, and Core Audio reported nothing (measured).
    let ownMicrophoneCaptureStopped = PassthroughSubject<Void, Never>()

    var isDictationInProgress: Bool {
        isPreparingToRecord || isRecordingFromKeyboardShortcut || isFinalizingTranscript
    }

    /// `isDictationInProgress` as it changes. Each `@Published` sends its new
    /// value before the property holds it, so the values are combined here
    /// rather than read back from the properties.
    var isDictationInProgressPublisher: AnyPublisher<Bool, Never> {
        Publishers.CombineLatest3($isPreparingToRecord, $isRecordingFromKeyboardShortcut, $isFinalizingTranscript)
            .map { isPreparingToRecord, isRecordingFromKeyboardShortcut, isFinalizingTranscript in
                isPreparingToRecord || isRecordingFromKeyboardShortcut || isFinalizingTranscript
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// The tap's buffer size in frames: about 20 ms at 48 kHz, small enough
    /// for a responsive waveform and meter.
    private static let microphoneTapBufferSize: AVAudioFrameCount = 1024

    /// A speaking voice's root mean square is a small fraction of full scale,
    /// so it's multiplied up to fill most of the 0 to 1 range. Clicky's
    /// original tuning for the cursor waveform, kept so the waveform and the
    /// Settings meter read alike.
    private nonisolated static let audioLevelBoostFactor: Float = 10.2

    /// The share of the previous level kept for each new buffer when the
    /// level falls. With a buffer every ~21 ms, a peak fades below 5% in ten
    /// buffers (0.72^10 ≈ 0.04), about 0.2 s: smooth, but still following
    /// speech.
    private static let audioLevelDecayPerBuffer: CGFloat = 0.72

    private let audioDeviceCatalog: AudioDeviceCatalog
    /// The listening language and the words the recognizer is biased towards.
    private let speechRecognitionSettings: SpeechRecognitionSettings

    /// The engine push-to-talk records with, bound to the microphone in
    /// `dictationAudioEngineInputDevice`. Kept between recordings, and
    /// replaced by a fresh one when the chosen microphone changes or the
    /// engine stops by itself, so its input format is always read after the
    /// device was set (a reused engine can report the old device's format).
    private var dictationAudioEngine: AVAudioEngine?
    private var dictationAudioEngineInputDevice: AudioDevice?
    private var dictationAudioEngineConfigurationObserver: NSObjectProtocol?

    /// The level meter's own short-lived engine, running only while the
    /// Voice tab is on screen and push-to-talk isn't using the microphone.
    private var microphoneLevelMeterAudioEngine: AVAudioEngine?
    private var microphoneLevelMeterConfigurationObserver: NSObjectProtocol?
    private var isMicrophoneLevelMeterWanted = false
    private var microphoneResolutionCancellable: AnyCancellable?

    private var activeTranscriptionSession: AppleSpeechTranscriptionSession?
    /// Changing it re-checks the microphone level meter (see
    /// `isPreparingToRecord`).
    private var hasActiveDictationSession = false {
        didSet { if oldValue != hasActiveDictationSession { updateMicrophoneLevelMeterEngine() } }
    }
    private var draftCallbacks: BuddyDictationDraftCallbacks?
    private var draftTextBeforeCurrentDictation = ""
    private var latestRecognizedText = ""
    private var shouldAutomaticallySubmitFinalDraft = false
    private var hasFinishedCurrentDictationSession = false
    /// Set for hands-free dictation (`keepHeardTextIfRecordingStops`): if
    /// the microphone stops or recognition fails mid-recording, what was
    /// heard so far is submitted before the failure is reported, rather
    /// than thrown away with up to five minutes of words.
    private var isKeepingHeardTextIfRecordingStops = false
    private var finalizeFallbackWorkItem: DispatchWorkItem?
    private var pendingStartRequestIdentifier = UUID()
    private var activePermissionRequestTask: Task<Bool, Never>?

    init(audioDeviceCatalog: AudioDeviceCatalog, speechRecognitionSettings: SpeechRecognitionSettings) {
        self.audioDeviceCatalog = audioDeviceCatalog
        self.speechRecognitionSettings = speechRecognitionSettings
        super.init()
        // The sink receives the new value before the catalog's property holds
        // it, so the value is passed along rather than read back (as the
        // speech synthesizer does for the speaker).
        microphoneResolutionCancellable = audioDeviceCatalog.$microphoneResolution
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newMicrophoneResolution in
                self?.restartMicrophoneLevelMeter(on: newMicrophoneResolution.deviceToUse)
            }
    }

    /// Starts recording for a press. It ends with exactly one of
    /// `submitDraftText` (something was heard), `reportDictationStartFailure`
    /// (it couldn't start, or stopped mid-recording) or `reportNothingHeard`,
    /// unless the caller ends it first: a stop before recording began, or
    /// `cancelCurrentDictation`, reports nothing, since the caller knows.
    func startPushToTalkFromKeyboardShortcut(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void,
        reportDictationStartFailure: @escaping (DictationStartFailure) -> Void,
        reportNothingHeard: @escaping () -> Void = {}
    ) async {
        await startPushToTalk(
            currentDraftText: currentDraftText,
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            reportDictationStartFailure: reportDictationStartFailure,
            reportNothingHeard: reportNothingHeard,
            shouldAutomaticallySubmitFinalDraftOnStop: currentDraftText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )
    }

    func stopPushToTalkFromKeyboardShortcut() {
        pendingStartRequestIdentifier = UUID()

        guard hasActiveDictationSession else {
            isPreparingToRecord = false
            return
        }
        guard !isFinalizingTranscript else { return }

        print("🎙️ BuddyDictationManager: stop requested")

        isRecordingFromKeyboardShortcut = false
        isFinalizingTranscript = true

        stopDictationAudioCapture()
        activeTranscriptionSession?.requestFinalTranscript()

        finalizeFallbackWorkItem?.cancel()
        let shouldSubmitFinalDraftWhenFallbackTriggers = shouldAutomaticallySubmitFinalDraft
        let fallbackWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.finishCurrentDictationSessionIfNeeded(
                    shouldSubmitFinalDraft: shouldSubmitFinalDraftWhenFallbackTriggers
                )
            }
        }
        finalizeFallbackWorkItem = fallbackWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.finalTranscriptFallbackDelaySeconds,
            execute: fallbackWorkItem
        )
    }

    /// From now until the recording ends, a microphone stopping or a
    /// recognition error mid-recording submits what was heard so far (as the
    /// final-transcript fallback does), then reports the failure. Hands-free
    /// dictation asks for this once it is confirmed: a hold's failure waits
    /// for the release and is short, but hands-free can run for minutes.
    func keepHeardTextIfRecordingStops() {
        isKeepingHeardTextIfRecordingStops = true
    }

    /// When `keepHeardTextIfRecordingStops` was asked for and something was
    /// heard: submits it, then reports `dictationFailure`. Returns whether it
    /// did, so the caller cancels and reports as usual otherwise.
    private func submitHeardTextThenReportFailureIfKept(_ dictationFailure: DictationStartFailure) -> Bool {
        guard isKeepingHeardTextIfRecordingStops,
              !latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let reportDictationFailure = draftCallbacks?.reportDictationFailure
        finishCurrentDictationSessionIfNeeded(shouldSubmitFinalDraft: true)
        reportDictationFailure?(dictationFailure)
        return true
    }

    func cancelCurrentDictation(preserveDraftText: Bool = true) {
        pendingStartRequestIdentifier = UUID()

        guard isDictationInProgress else { return }

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        if preserveDraftText {
            let currentDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
            draftCallbacks?.updateDraftText(currentDraftText)
        }

        stopDictationAudioCapture()
        activeTranscriptionSession?.cancel()

        resetSessionState()
    }

    private func startPushToTalk(
        currentDraftText: String,
        updateDraftText: @escaping (String) -> Void,
        submitDraftText: @escaping (String) -> Void,
        reportDictationStartFailure: @escaping (DictationStartFailure) -> Void,
        reportNothingHeard: @escaping () -> Void,
        shouldAutomaticallySubmitFinalDraftOnStop: Bool
    ) async {
        guard !isDictationInProgress else { return }

        print("🎙️ BuddyDictationManager: start requested")

        // The microphone and speech recognition prompts are not windows of
        // this app: macOS's privacy service (TCC) shows them as system alerts,
        // which is why command-line tools with no UI at all get them too. So
        // OpenClicky doesn't need to come to the front before asking.
        let startRequestIdentifier = UUID()
        pendingStartRequestIdentifier = startRequestIdentifier

        isPreparingToRecord = true

        guard await requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() else {
            print("🎙️ BuddyDictationManager: permissions missing or denied")
            isPreparingToRecord = false
            reportDictationStartFailure(.microphoneOrSpeechRecognitionPermissionMissing)
            return
        }
        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released during permission check)")
            isPreparingToRecord = false
            return
        }
        guard pendingStartRequestIdentifier == startRequestIdentifier else {
            print("🎙️ BuddyDictationManager: start request superseded")
            isPreparingToRecord = false
            return
        }

        draftTextBeforeCurrentDictation = currentDraftText
        latestRecognizedText = ""
        draftCallbacks = BuddyDictationDraftCallbacks(
            updateDraftText: updateDraftText,
            submitDraftText: submitDraftText,
            reportDictationFailure: reportDictationStartFailure,
            reportNothingHeard: reportNothingHeard
        )
        hasActiveDictationSession = true
        shouldAutomaticallySubmitFinalDraft = shouldAutomaticallySubmitFinalDraftOnStop
        hasFinishedCurrentDictationSession = false
        isFinalizingTranscript = false
        isRecordingFromKeyboardShortcut = true
        currentAudioPowerLevel = 0

        guard !Task.isCancelled else {
            print("🎙️ BuddyDictationManager: start cancelled (shortcut released before recording began)")
            resetSessionState()
            return
        }

        // For the panel and the next press: this press uses the language
        // resolved so far (see `startRecognitionSessionInListeningLanguage`).
        speechRecognitionSettings.refreshOnDeviceListeningLanguages()

        do {
            try startRecognitionSessionInListeningLanguage()
            guard !Task.isCancelled else {
                print("🎙️ BuddyDictationManager: start cancelled (shortcut released during session start)")
                stopDictationAudioCapture()
                activeTranscriptionSession?.cancel()
                resetSessionState()
                return
            }
            isPreparingToRecord = false
            print("🎙️ BuddyDictationManager: recognition session started")
        } catch let AppleSpeechTranscriptionProviderError.onDeviceRecognitionUnavailable(localeIdentifier) {
            print("❌ BuddyDictationManager: on-device speech recognition is unavailable for \(localeIdentifier)")
            resetSessionState()
            reportDictationStartFailure(.onDeviceRecognitionUnavailable)
        } catch {
            print("❌ BuddyDictationManager: failed to start recognition session: \(error)")
            stopDictationAudioCapture()
            activeTranscriptionSession?.cancel()
            resetSessionState()
            reportDictationStartFailure(.audioCaptureFailed)
        }
    }

    /// Starts recording in the language resolved so far. If the user removed
    /// their chosen language in System Settings since the last read, the
    /// resolution still names it until the read this press started finishes,
    /// and its recognizer refuses it. The read would then switch to the
    /// system language, so this press listens in the system language straight
    /// away instead of saying "Turn on Dictation" on a Mac where dictation
    /// works; it fails only if the system language can't be recognised
    /// either. The retry is one more recognizer made right here, without
    /// waiting for the read, so the press is no slower.
    private func startRecognitionSessionInListeningLanguage() throws {
        do {
            try startRecognitionSession(listeningLocale: speechRecognitionSettings.listeningLocale)
        } catch let AppleSpeechTranscriptionProviderError.onDeviceRecognitionUnavailable(unavailableLocaleIdentifier)
            where !speechRecognitionSettings.listeningLocaleResolution.isUsingSystemLanguage {
            print("🎙️ BuddyDictationManager: \(unavailableLocaleIdentifier) isn't on-device any more, listening in the system language")
            try startRecognitionSession(listeningLocale: .autoupdatingCurrent)
        }
    }

    private func startRecognitionSession(listeningLocale: Locale) throws {
        activeTranscriptionSession?.cancel()
        activeTranscriptionSession = nil

        let activeTranscriptionSession = try AppleSpeechTranscriptionProvider.startStreamingSession(
            listeningLocale: listeningLocale,
            contextualStrings: speechRecognitionSettings.contextualStrings,
            onTranscriptUpdate: { [weak self] transcriptText in
                Task { @MainActor in
                    self?.latestRecognizedText = transcriptText
                }
            },
            onFinalTranscriptReady: { [weak self] transcriptText in
                Task { @MainActor in
                    guard let self else { return }
                    self.latestRecognizedText = transcriptText

                    if self.isFinalizingTranscript {
                        self.finishCurrentDictationSessionIfNeeded(
                            shouldSubmitFinalDraft: self.shouldAutomaticallySubmitFinalDraft
                        )
                    }
                }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    self?.handleRecognitionError(error)
                }
            }
        )

        self.activeTranscriptionSession = activeTranscriptionSession
        print("🎙️ BuddyDictationManager: recognizer ready, starting audio engine")

        let audioEngine = try dictationAudioEngineBoundToChosenMicrophone()
        let inputNode = audioEngine.inputNode
        let inputFormat: AVAudioFormat
        do {
            inputFormat = try Self.validatedMicrophoneTapFormat(of: inputNode)
        } catch {
            // Its formats can't be trusted, so the next press starts afresh.
            discardDictationAudioEngine()
            throw error
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: Self.microphoneTapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.activeTranscriptionSession?.appendAudioBuffer(buffer)
            self?.updateAudioPowerLevel(from: buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
    }

    // MARK: - Microphone device

    /// The dictation engine, bound to the microphone chosen right now. A new
    /// engine is made when the choice differs from the one the current engine
    /// was bound to (a reconnected device counts as different: it has a new
    /// `AudioObjectID`).
    private func dictationAudioEngineBoundToChosenMicrophone() throws -> AVAudioEngine {
        let microphoneToUse = audioDeviceCatalog.microphoneResolution.deviceToUse
        if let dictationAudioEngine, dictationAudioEngineInputDevice == microphoneToUse {
            return dictationAudioEngine
        }
        discardDictationAudioEngine()

        let audioEngine = try Self.makeInputAudioEngine(boundTo: microphoneToUse)
        dictationAudioEngine = audioEngine
        dictationAudioEngineInputDevice = microphoneToUse
        dictationAudioEngineConfigurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self, weak audioEngine] _ in
            MainActor.assumeIsolated {
                guard let audioEngine else { return }
                self?.dictationAudioEngineConfigurationDidChange(audioEngine)
            }
        }
        return audioEngine
    }

    private func stopDictationAudioCapture() {
        guard let dictationAudioEngine else { return }
        let wasCapturing = dictationAudioEngine.isRunning
        dictationAudioEngine.stop()
        dictationAudioEngine.inputNode.removeTap(onBus: 0)
        if wasCapturing {
            ownMicrophoneCaptureStopped.send()
        }
    }

    private func discardDictationAudioEngine() {
        stopDictationAudioCapture()
        if let dictationAudioEngineConfigurationObserver {
            NotificationCenter.default.removeObserver(dictationAudioEngineConfigurationObserver)
        }
        dictationAudioEngineConfigurationObserver = nil
        dictationAudioEngine = nil
        dictationAudioEngineInputDevice = nil
    }

    /// The engine stops itself when its microphone goes away or changes format
    /// (unplugged, AirPods switching to their call profile). A recording in
    /// progress then ends with the same spoken capture failure as a microphone
    /// that couldn't start, rather than going silently deaf. Binding the device
    /// also posts this notification, but the engine keeps running through it
    /// (measured), so a running engine is left alone. A stopped one is
    /// discarded either way, so the next recording starts on a fresh engine.
    private func dictationAudioEngineConfigurationDidChange(_ audioEngine: AVAudioEngine) {
        guard audioEngine === dictationAudioEngine, !audioEngine.isRunning else { return }
        let wasRecording = isRecordingFromKeyboardShortcut
        let reportDictationFailure = draftCallbacks?.reportDictationFailure
        discardDictationAudioEngine()
        guard wasRecording else { return }

        print("❌ BuddyDictationManager: the microphone stopped mid-recording after an audio configuration change")
        if submitHeardTextThenReportFailureIfKept(.audioCaptureFailed) { return }
        cancelCurrentDictation(preserveDraftText: false)
        reportDictationFailure?(.audioCaptureFailed)
    }

    /// A new engine whose input unit is bound to `microphone` (or left on the
    /// system default when Core Audio reports no device). Used by dictation and
    /// the level meter; callers read the input format only after this.
    private static func makeInputAudioEngine(boundTo microphone: AudioDevice?) throws -> AVAudioEngine {
        let audioEngine = AVAudioEngine()
        if let microphone {
            try AudioDeviceCatalog.bindAudioUnit(audioEngine.inputNode.audioUnit, to: microphone)
        }
        return audioEngine
    }

    /// The format to tap `inputNode` with, read after the device was bound.
    /// `installTap` raises an Objective-C exception, which Swift can't catch,
    /// when the tap format's sample rate differs from the input hardware's;
    /// and a node with no usable input reports 0 Hz. Both are thrown instead,
    /// so dictation speaks its capture failure and the meter explains it.
    /// On this Mac every microphone ran at 48 kHz, so a mismatch was never
    /// seen; reading the formats on a reused engine is the known way to get
    /// one, which is why each microphone change builds a fresh engine.
    private static func validatedMicrophoneTapFormat(of inputNode: AVAudioInputNode) throws -> AVAudioFormat {
        let hardwareInputFormat = inputNode.inputFormat(forBus: 0)
        let tapFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareInputFormat.sampleRate > 0, hardwareInputFormat.channelCount > 0,
              tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw MicrophoneInputFormatError.noUsableInput
        }
        guard tapFormat.sampleRate == hardwareInputFormat.sampleRate else {
            throw MicrophoneInputFormatError.sampleRateMismatch(
                hardwareSampleRate: hardwareInputFormat.sampleRate,
                tapSampleRate: tapFormat.sampleRate
            )
        }
        return tapFormat
    }

    // MARK: - Microphone level meter

    /// Called while the Voice tab of Settings is on screen. The meter runs on
    /// its own engine so the user can see the chosen microphone working.
    func startMicrophoneLevelMeter() {
        isMicrophoneLevelMeterWanted = true
        updateMicrophoneLevelMeterEngine()
    }

    func stopMicrophoneLevelMeter() {
        isMicrophoneLevelMeterWanted = false
        updateMicrophoneLevelMeterEngine()
    }

    /// Whether the meter should run: wanted, and push-to-talk isn't using the
    /// microphone. It is only wanted while microphone access is granted
    /// (SettingsWindowController's one gate), so it never shows the permission
    /// prompt; the panel does. The two never hold the microphone together: a
    /// press stops the meter before dictation starts its own engine, and the
    /// meter comes back once the dictation session is over.
    private var shouldMicrophoneLevelMeterRun: Bool {
        isMicrophoneLevelMeterWanted
            && !isPreparingToRecord
            && !hasActiveDictationSession
    }

    private func updateMicrophoneLevelMeterEngine() {
        updateMicrophoneLevelMeterEngine(on: audioDeviceCatalog.microphoneResolution.deviceToUse)
    }

    private func updateMicrophoneLevelMeterEngine(on microphoneToUse: AudioDevice?) {
        guard shouldMicrophoneLevelMeterRun else {
            stopMicrophoneLevelMeterEngine()
            return
        }
        guard microphoneLevelMeterAudioEngine == nil else { return }

        do {
            let audioEngine = try Self.makeInputAudioEngine(boundTo: microphoneToUse)
            let inputNode = audioEngine.inputNode
            let inputFormat = try Self.validatedMicrophoneTapFormat(of: inputNode)
            inputNode.installTap(onBus: 0, bufferSize: Self.microphoneTapBufferSize, format: inputFormat) { [weak self] buffer, _ in
                let audioPowerLevel = Self.audioPowerLevel(of: buffer)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.microphoneLevelMeterAudioEngine != nil else { return }
                    self.microphoneLevelMeterAudioLevel = Self.smoothedAudioPowerLevel(
                        newLevel: audioPowerLevel,
                        previousLevel: self.microphoneLevelMeterAudioLevel
                    )
                }
            }
            audioEngine.prepare()
            try audioEngine.start()

            microphoneLevelMeterAudioEngine = audioEngine
            microphoneLevelMeterConfigurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: audioEngine,
                queue: .main
            ) { [weak self, weak audioEngine] _ in
                MainActor.assumeIsolated {
                    guard let self, let audioEngine, audioEngine === self.microphoneLevelMeterAudioEngine else { return }
                    // Same rule as dictation: only a stopped engine means the
                    // microphone really changed. It's rebuilt on whatever
                    // microphone is chosen now.
                    guard !audioEngine.isRunning else { return }
                    self.restartMicrophoneLevelMeter(on: self.audioDeviceCatalog.microphoneResolution.deviceToUse)
                }
            }
            if microphoneLevelMeterFailureExplanation != nil {
                microphoneLevelMeterFailureExplanation = nil
            }
        } catch {
            // The device name stays out of the log; the Microphone row shows it.
            let microphoneName = microphoneToUse?.name ?? "the microphone"
            print("❌ BuddyDictationManager: couldn't start the level meter on the chosen microphone: \(error.localizedDescription)")
            microphoneLevelMeterFailureExplanation = "Couldn't listen to \(microphoneName): \(error.localizedDescription)"
        }
    }

    private func stopMicrophoneLevelMeterEngine() {
        if let microphoneLevelMeterAudioEngine {
            microphoneLevelMeterAudioEngine.stop()
            microphoneLevelMeterAudioEngine.inputNode.removeTap(onBus: 0)
            ownMicrophoneCaptureStopped.send()
        }
        if let microphoneLevelMeterConfigurationObserver {
            NotificationCenter.default.removeObserver(microphoneLevelMeterConfigurationObserver)
        }
        microphoneLevelMeterConfigurationObserver = nil
        microphoneLevelMeterAudioEngine = nil
        if microphoneLevelMeterAudioLevel != 0 {
            microphoneLevelMeterAudioLevel = 0
        }
    }

    private func restartMicrophoneLevelMeter(on microphoneToUse: AudioDevice?) {
        stopMicrophoneLevelMeterEngine()
        updateMicrophoneLevelMeterEngine(on: microphoneToUse)
    }

    private func handleRecognitionError(_ error: Error) {
        if hasFinishedCurrentDictationSession {
            return
        }

        if isFinalizingTranscript && !latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finishCurrentDictationSessionIfNeeded(
                shouldSubmitFinalDraft: shouldAutomaticallySubmitFinalDraft
            )
        } else {
            print("❌ Buddy dictation error: \(error)")
            // While the shortcut is still held the recording stopped under
            // the user, so it's reported like a microphone that went away.
            // After the release with nothing heard there's nothing to say.
            let wasRecording = isRecordingFromKeyboardShortcut
            if wasRecording && submitHeardTextThenReportFailureIfKept(.speechRecognitionFailed) { return }
            let currentDraftCallbacks = draftCallbacks
            cancelCurrentDictation(preserveDraftText: false)
            if wasRecording {
                currentDraftCallbacks?.reportDictationFailure(.speechRecognitionFailed)
            } else {
                currentDraftCallbacks?.reportNothingHeard()
            }
        }
    }

    private func finishCurrentDictationSessionIfNeeded(shouldSubmitFinalDraft: Bool) {
        guard !hasFinishedCurrentDictationSession else { return }
        hasFinishedCurrentDictationSession = true

        finalizeFallbackWorkItem?.cancel()
        finalizeFallbackWorkItem = nil

        let finalDraftText = composeDraftText(withTranscribedText: latestRecognizedText)
        let finalTranscriptText = latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentDraftCallbacks = draftCallbacks

        if !shouldSubmitFinalDraft && !finalDraftText.isEmpty {
            currentDraftCallbacks?.updateDraftText(finalDraftText)
        }

        stopDictationAudioCapture()
        activeTranscriptionSession?.cancel()

        resetSessionState()

        guard shouldSubmitFinalDraft, !finalTranscriptText.isEmpty else {
            currentDraftCallbacks?.reportNothingHeard()
            return
        }

        currentDraftCallbacks?.submitDraftText(finalDraftText)
    }

    private func composeDraftText(withTranscribedText transcribedText: String) -> String {
        let trimmedTranscriptText = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedTranscriptText.isEmpty else {
            return draftTextBeforeCurrentDictation
        }

        let trimmedExistingDraftText = draftTextBeforeCurrentDictation
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedExistingDraftText.isEmpty else {
            return trimmedTranscriptText
        }

        if draftTextBeforeCurrentDictation.hasSuffix(" ") || draftTextBeforeCurrentDictation.hasSuffix("\n") {
            return draftTextBeforeCurrentDictation + trimmedTranscriptText
        }

        return draftTextBeforeCurrentDictation + " " + trimmedTranscriptText
    }

    private func resetSessionState() {
        pendingStartRequestIdentifier = UUID()
        activeTranscriptionSession = nil
        draftCallbacks = nil
        hasActiveDictationSession = false
        draftTextBeforeCurrentDictation = ""
        latestRecognizedText = ""
        shouldAutomaticallySubmitFinalDraft = false
        hasFinishedCurrentDictationSession = false
        isKeepingHeardTextIfRecordingStops = false
        isPreparingToRecord = false
        isRecordingFromKeyboardShortcut = false
        isFinalizingTranscript = false
        currentAudioPowerLevel = 0
    }

    private func updateAudioPowerLevel(from audioBuffer: AVAudioPCMBuffer) {
        let audioPowerLevel = Self.audioPowerLevel(of: audioBuffer)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.currentAudioPowerLevel = Self.smoothedAudioPowerLevel(
                newLevel: audioPowerLevel,
                previousLevel: self.currentAudioPowerLevel
            )
        }
    }

    /// The buffer's loudness from 0 to 1: the first channel's root mean
    /// square, boosted so ordinary speech fills most of the range. Shared by
    /// the cursor's waveform and the Settings level meter.
    private nonisolated static func audioPowerLevel(of audioBuffer: AVAudioPCMBuffer) -> CGFloat {
        guard let channelData = audioBuffer.floatChannelData else { return 0 }

        let channelSamples = channelData[0]
        let frameCount = Int(audioBuffer.frameLength)
        guard frameCount > 0 else { return 0 }

        var summedSquares: Float = 0
        for sampleIndex in 0..<frameCount {
            let sample = channelSamples[sampleIndex]
            summedSquares += sample * sample
        }

        let rootMeanSquare = sqrt(summedSquares / Float(frameCount))
        return CGFloat(min(max(rootMeanSquare * audioLevelBoostFactor, 0), 1))
    }

    /// Rises at once and falls off gradually, so the level reads as a smooth
    /// meter rather than flickering with every buffer.
    private static func smoothedAudioPowerLevel(newLevel: CGFloat, previousLevel: CGFloat) -> CGFloat {
        max(newLevel, previousLevel * audioLevelDecayPerBuffer)
    }

    private func requestMicrophoneAndSpeechPermissionsIfNeeded() async -> Bool {
        let hasMicrophonePermission = await Self.requestMicrophonePermissionIfNeeded()
        guard hasMicrophonePermission else { return false }
        return await Self.requestSpeechRecognitionPermissionIfNeeded()
    }

    /// Rapid repeat presses while a prompt is still on screen all await the
    /// one in-flight request instead of asking again. Once the user has
    /// answered, asking again shows nothing: the system returns the stored
    /// answer, so no cooldown is needed after the request completes.
    private func requestMicrophoneAndSpeechPermissionsWithoutDuplicatePrompts() async -> Bool {
        if let activePermissionRequestTask {
            return await activePermissionRequestTask.value
        }

        let permissionRequestTask = Task { @MainActor in
            await self.requestMicrophoneAndSpeechPermissionsIfNeeded()
        }

        activePermissionRequestTask = permissionRequestTask

        let hasPermissions = await permissionRequestTask.value
        activePermissionRequestTask = nil
        return hasPermissions
    }

    /// Shows the system microphone prompt if the user hasn't answered it yet.
    /// Also used by the panel's Microphone row.
    static func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { isGranted in
                    continuation.resume(returning: isGranted)
                }
            }
        default:
            return false
        }
    }

    /// Shows the system speech recognition prompt if the user hasn't answered
    /// it yet. Also used by the panel's Speech Recognition row.
    static func requestSpeechRecognitionPermissionIfNeeded() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { authorizationStatus in
                    continuation.resume(returning: authorizationStatus == .authorized)
                }
            }
        default:
            return false
        }
    }
}
