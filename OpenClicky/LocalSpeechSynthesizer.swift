//
//  LocalSpeechSynthesizer.swift
//  OpenClicky
//
//  Speaks OpenClicky's answers with the voices installed on this Mac. Nothing
//  is sent anywhere: AVSpeechSynthesizer renders the audio on-device, and
//  OpenClicky plays it on the speaker picked in Settings › Voice.
//

import AVFoundation
import Combine
import Foundation
import OpenClickyCore

/// Owns the one long-lived `AVSpeechSynthesizer`, the audio engine that plays
/// what it renders, and the user's voice and speed choices.
///
/// Sentences are queued with `speak(_:)` as they stream in, without waiting
/// for earlier ones. The synthesizer renders each one into audio buffers
/// (`write(_:toBufferCallback:)`) instead of playing it itself, because only
/// an engine OpenClicky owns can play on a chosen speaker. The buffers go to
/// an `AVAudioPlayerNode` whose engine's output unit is bound to the speaker
/// from `AudioDeviceCatalog`. `SpeechPlaybackQueue` (OpenClickyCore) does the
/// bookkeeping and says what to do next; this class only performs it. The
/// synthesizer's delegate reports when each utterance has finished rendering.
///
/// `isSpeaking` turns on when the first audio of a run of speech is rendered
/// and off when the last queued sentence has played, or at once when
/// `stopSpeaking()` empties the queue, so observers (the cursor's speaking
/// state, the transient overlay's hide) react to events instead of polling.
///
/// `pausePlayback()` holds speech while the user presses push to talk, so the
/// microphone doesn't hear it; `resumePlayback()` carries on where it was if
/// the press turns out to be another shortcut. While paused, speech counts as
/// in progress: `isSpeaking` and `hasQueuedSpeech` keep their values, and
/// sentences queued meanwhile render and wait.
@MainActor
final class LocalSpeechSynthesizer: NSObject, ObservableObject {
    /// One installed voice the user can pick, grouped by quality in the panel.
    struct VoiceOption: Identifiable, Equatable {
        let id: String
        let name: String
        let regionName: String?
        let quality: AVSpeechSynthesisVoiceQuality

        /// "Karen (Australia)", or just the name when the region is unknown.
        var displayName: String {
            guard let regionName else { return name }
            return "\(name) (\(regionName))"
        }
    }

    private typealias PlaybackQueue = SpeechPlaybackQueue<AVSpeechUtterance, AVAudioPCMBuffer, AVAudioFormat>

    private static let chosenVoiceIdentifierUserDefaultsKey = "selectedSpeechVoiceIdentifier"
    private static let chosenSpeechRateUserDefaultsKey = "selectedSpeechRate"

    /// The speech speeds the user can choose from: AVSpeechUtterance's whole
    /// supported range.
    static let selectableSpeechRateRange = AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate

    @Published private(set) var isSpeaking = false

    /// Sends each time everything queued has been played or was stopped,
    /// so `hasQueuedSpeech` is now false. `isSpeaking` can't say so: speech
    /// stopped before its first audio never turned it on. `JobAnnouncer`
    /// waits on this to play the next announcement.
    var speechQueueEmptied: AnyPublisher<Void, Never> {
        speechQueueEmptiedSubject.eraseToAnyPublisher()
    }
    private let speechQueueEmptiedSubject = PassthroughSubject<Void, Never>()

    /// The sentence the listener is hearing right now, for captions. Set when
    /// its audio starts playing (not when it renders, which runs ahead), and
    /// cleared when the queue empties or speech is stopped. Between two
    /// sentences it keeps the earlier one until the next is heard, so a
    /// caption doesn't flicker off for the gap.
    @Published private(set) var sentenceBeingSpoken: String?

    /// Why speech last couldn't play on the chosen speaker, shown under the
    /// Speaker row; cleared once speech plays again.
    @Published private(set) var speechPlaybackFailureExplanation: String?

    /// Installed voices for the language push-to-talk listens in, its own
    /// region's first, then best quality first; see `SpeechVoiceSelection`. Novelty voices (Bubbles, Zarvox…) are left out. Refreshed when macOS reports that
    /// voices were installed or removed, and when the listening language
    /// changes.
    @Published private(set) var availableVoiceOptions: [VoiceOption] = []

    /// The voice the user picked in Settings, if any. Stored by identifier;
    /// when that voice is no longer installed, or isn't offered for the
    /// listening language, the best offered one is used instead.
    @Published private var userChosenVoiceIdentifier: String? = UserDefaults.standard.string(forKey: chosenVoiceIdentifierUserDefaultsKey)

    /// The voice answers are spoken with: the user's choice while it's
    /// offered, otherwise the first offered voice (the best one for the
    /// listening region when it has one). A choice that
    /// isn't offered is kept rather than cleared, so a user who picked an
    /// English voice, switched to French and back gets their English voice
    /// again without picking it twice.
    var selectedVoiceOption: VoiceOption? {
        availableVoiceOptions.first { $0.id == userChosenVoiceIdentifier } ?? availableVoiceOptions.first
    }

    /// The speech speed the user picked in Settings, or nil for the system
    /// default. Persisted to UserDefaults.
    @Published private(set) var userChosenSpeechRate: Float? = (UserDefaults.standard.object(forKey: chosenSpeechRateUserDefaultsKey) as? NSNumber)?.floatValue

    /// The speed answers are spoken at: the user's choice, otherwise the
    /// system default.
    var speechRate: Float {
        userChosenSpeechRate ?? AVSpeechUtteranceDefaultSpeechRate
    }

    private let audioDeviceCatalog: AudioDeviceCatalog
    private let speechRecognitionSettings: SpeechRecognitionSettings
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var speechPlaybackQueue = PlaybackQueue()

    /// The utterance handed to `write` most recently and its ticket, so the
    /// delegate's `didFinish`, which names only the utterance, can be turned
    /// into `finishRendering(ticket)`. A stopped utterance keeps rendering and
    /// reports `didFinish` after the next one was written; it no longer
    /// matches, so it's ignored.
    private var renderingUtteranceAndTicket: (utterance: AVSpeechUtterance, ticket: PlaybackQueue.UtteranceTicket)?

    /// True between `pausePlayback()` and `resumePlayback()`. Only those two
    /// change it, so stopping speech mid-pause (the speaker changed) doesn't
    /// let the next sentence play while the user is still talking.
    private var isPlaybackPaused = false

    /// True once speech queued before or during a pause was thrown away
    /// while paused (the system stopped the speaker, as AirPods do when the
    /// microphone starts, or the speaker changed). Resuming would then play
    /// the rest of the answer with its middle missing, so a cancelled
    /// push-to-talk press ends the answer instead. Cleared by `resumePlayback()`.
    private(set) var wasQueuedSpeechDroppedWhilePaused = false

    /// Stops speech because the output lost it (the system stopped the engine,
    /// the speaker changed, or playback failed), not because OpenClicky chose
    /// to. Only this records `wasQueuedSpeechDroppedWhilePaused`: an answer
    /// the app stops itself while paused (an agent error spoken in its place)
    /// must still be heard once the press is cancelled.
    private func stopSpeakingBecauseOutputLostIt() {
        if isPlaybackPaused && speechPlaybackQueue.hasQueuedSpeech {
            wasQueuedSpeechDroppedWhilePaused = true
        }
        stopSpeaking()
    }

    /// The engine and player speech is playing through, bound to one speaker.
    /// Made when the first buffer needs playing and replaced when the speaker
    /// changes or the engine stops by itself.
    private var speechAudioOutput: SpeechAudioOutput?

    private var availableVoicesChangeObserver: NSObjectProtocol?
    private var speakerResolutionCancellable: AnyCancellable?
    private var listeningLocaleResolutionCancellable: AnyCancellable?

    /// True while anything queued hasn't finished being spoken, including a
    /// sentence handed over a moment ago that hasn't started yet.
    var hasQueuedSpeech: Bool {
        speechPlaybackQueue.hasQueuedSpeech
    }

    init(audioDeviceCatalog: AudioDeviceCatalog, speechRecognitionSettings: SpeechRecognitionSettings) {
        self.audioDeviceCatalog = audioDeviceCatalog
        self.speechRecognitionSettings = speechRecognitionSettings
        super.init()
        speechSynthesizer.delegate = self
        availableVoiceOptions = Self.loadVoiceOptions(for: speechRecognitionSettings.listeningLocale)
        availableVoicesChangeObserver = NotificationCenter.default.addObserver(
            forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.availableVoiceOptions = Self.loadVoiceOptions(for: self.speechRecognitionSettings.listeningLocale)
            }
        }
        // Like the speaker below, the new value is passed along rather than
        // read back, because the sink runs before the property holds it.
        listeningLocaleResolutionCancellable = speechRecognitionSettings.$listeningLocaleResolution
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newListeningLocaleResolution in
                self?.availableVoiceOptions = Self.loadVoiceOptions(
                    for: SpeechRecognitionSettings.listeningLocale(for: newListeningLocaleResolution)
                )
            }
        // The sink receives the new value before the catalog's property holds
        // it, so the value is passed along rather than read back.
        speakerResolutionCancellable = audioDeviceCatalog.$speakerResolution
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newSpeakerResolution in
                self?.speakerResolutionDidChange(newSpeakerResolution)
            }
    }

    func chooseVoice(identifier voiceIdentifier: String) {
        userChosenVoiceIdentifier = voiceIdentifier
        UserDefaults.standard.set(voiceIdentifier, forKey: Self.chosenVoiceIdentifierUserDefaultsKey)
    }

    /// Takes effect from the next sentence queued; sentences already queued
    /// keep the speed they were queued with.
    func chooseSpeechRate(_ speechRate: Float) {
        userChosenSpeechRate = speechRate
        UserDefaults.standard.set(speechRate, forKey: Self.chosenSpeechRateUserDefaultsKey)
    }

    /// Goes back to the system default speed, and keeps following it.
    func resetSpeechRateToSystemDefault() {
        userChosenSpeechRate = nil
        UserDefaults.standard.removeObject(forKey: Self.chosenSpeechRateUserDefaultsKey)
    }

    /// Queues `text` after anything already queued and returns straight away.
    /// Spoken with the selected voice at `speechRate`.
    func speak(_ text: String) {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return }

        let utterance = AVSpeechUtterance(string: trimmedText)
        if let selectedVoiceOption {
            utterance.voice = AVSpeechSynthesisVoice(identifier: selectedVoiceOption.id)
        }
        utterance.rate = speechRate
        perform(speechPlaybackQueue.enqueue(utterance))
    }

    /// Stops the current sentence and drops the rest of the queue. The queue
    /// is empty from here on, so `isSpeaking` turns off now: speech queued
    /// straight after this (a spoken error) gets its own off-to-on change.
    /// The queue is emptied first, so the buffers the synthesizer still
    /// delivers and the completion handlers the player's `stop()` fires all
    /// belong to an older stop generation and are ignored.
    func stopSpeaking() {
        let commandsAfterStopping = speechPlaybackQueue.stopAll()
        speechSynthesizer.stopSpeaking(at: .immediate)
        speechAudioOutput?.playerNode.stop()
        perform(commandsAfterStopping)
    }

    /// Holds the player where it is. Buffers already scheduled, and any
    /// rendered later, wait in the player until `resumePlayback()`.
    func pausePlayback() {
        guard !isPlaybackPaused else { return }
        isPlaybackPaused = true
        if let speechAudioOutput, speechAudioOutput.audioEngine.isRunning {
            speechAudioOutput.playerNode.pause()
        }
    }

    /// Plays on from where `pausePlayback()` held it. With nothing scheduled
    /// (speech was stopped meanwhile, or none had started), the next sentence
    /// starts the player as usual.
    func resumePlayback() {
        guard isPlaybackPaused else { return }
        isPlaybackPaused = false
        wasQueuedSpeechDroppedWhilePaused = false
        if let speechAudioOutput, speechAudioOutput.audioEngine.isRunning, !speechAudioOutput.playerNode.isPlaying {
            speechAudioOutput.playerNode.play()
        }
    }

    // MARK: - Playback

    /// Performs the queue's commands in order. If a buffer can't be played, or
    /// the system stopped the engine, speech is stopped and the rest of the
    /// list is dropped: everything in it belonged to the queue that was just
    /// stopped.
    private func perform(_ commands: [PlaybackQueue.Command]) {
        for command in commands {
            switch command {
            case .startRendering(let utterance, let ticket):
                renderingUtteranceAndTicket = (utterance: utterance, ticket: ticket)
                speechSynthesizer.write(utterance, toBufferCallback: Self.makeRenderedBufferCallback(for: ticket, deliveringTo: self))
            case .schedule(let buffer, let format, let ticket):
                // The system stopped the engine (its speaker went away) and the
                // configuration change saying so hasn't been handled yet.
                // Starting it again here would play on whatever the system
                // picked, so it's handled now, the same way.
                if let speechAudioOutput, speechAudioOutput.wasStoppedBySystem {
                    speechAudioOutputStoppedBySystem()
                    return
                }
                do {
                    let readySpeechAudioOutput = try speechAudioOutputReadyToPlay(format)
                    readySpeechAudioOutput.playerNode.scheduleBuffer(
                        buffer,
                        completionCallbackType: .dataPlayedBack,
                        completionHandler: Self.makePlayedBackCallback(for: ticket, deliveringTo: self)
                    )
                    if speechPlaybackFailureExplanation != nil {
                        speechPlaybackFailureExplanation = nil
                    }
                } catch {
                    // The device name stays out of the log; the Speaker row shows it.
                    let speakerName = audioDeviceCatalog.speakerResolution.deviceToUse?.name ?? "the speaker"
                    print("❌ LocalSpeechSynthesizer: couldn't play speech on the chosen speaker: \(error.localizedDescription)")
                    speechPlaybackFailureExplanation = "Couldn't play speech on \(speakerName): \(error.localizedDescription)"
                    discardSpeechAudioOutput()
                    stopSpeakingBecauseOutputLostIt()
                    return
                }
            case .speakingStarted:
                if !isSpeaking {
                    isSpeaking = true
                }
            case .utterancePlaybackStarted(let utterance):
                sentenceBeingSpoken = utterance.speechString
            case .queueEmptied:
                if isSpeaking {
                    isSpeaking = false
                }
                if sentenceBeingSpoken != nil {
                    sentenceBeingSpoken = nil
                }
                // Stopped rather than left running, so the speaker (and
                // Bluetooth headphones) can idle between answers. Starting it
                // again adds about 10 ms (measured) before the next sound.
                speechAudioOutput?.stopEngine()
                speechQueueEmptiedSubject.send()
            }
        }
    }

    /// The synthesizer delivers the utterance's audio, with zero-length
    /// buffers mixed in that the queue ignores (they don't mark the end; the
    /// delegate's `didFinish` does).
    private func receiveRenderedAudio(_ renderedBuffer: AVAudioBuffer, for ticket: PlaybackQueue.UtteranceTicket) {
        guard let renderedPCMBuffer = renderedBuffer as? AVAudioPCMBuffer else {
            print("⚠️ LocalSpeechSynthesizer: ignored a rendered buffer that isn't PCM audio (\(type(of: renderedBuffer)))")
            return
        }
        perform(speechPlaybackQueue.receiveRenderedBuffer(
            renderedPCMBuffer,
            frameCount: Int(renderedPCMBuffer.frameLength),
            format: renderedPCMBuffer.format,
            for: ticket
        ))
    }

    /// The delegate's `didFinish` or `didCancel`. Only the utterance written
    /// most recently counts; a stopped one finishing late is ignored, and the
    /// queue ignores a second end for the same ticket.
    private func utteranceDidEndRendering(_ endedUtterance: AVSpeechUtterance) {
        guard let renderingUtteranceAndTicket, renderingUtteranceAndTicket.utterance === endedUtterance else { return }
        self.renderingUtteranceAndTicket = nil
        perform(speechPlaybackQueue.finishRendering(renderingUtteranceAndTicket.ticket))
    }

    private func bufferDidPlayBack(for ticket: PlaybackQueue.UtteranceTicket) {
        perform(speechPlaybackQueue.bufferPlayedBack(for: ticket))
    }

    /// The engine bound to the current speaker, connected for `format` and
    /// running. Rebuilt when the speaker differs from the one it's bound to.
    /// Reconnecting for a new format stops the player, which is safe because
    /// the queue only asks for a new format once everything earlier has
    /// played.
    private func speechAudioOutputReadyToPlay(_ format: AVAudioFormat) throws -> SpeechAudioOutput {
        let speakerToUse = audioDeviceCatalog.speakerResolution.deviceToUse
        if let speechAudioOutput, speechAudioOutput.boundSpeaker != speakerToUse {
            discardSpeechAudioOutput()
        }
        let readySpeechAudioOutput = try speechAudioOutput ?? makeSpeechAudioOutput(boundTo: speakerToUse)
        speechAudioOutput = readySpeechAudioOutput

        if readySpeechAudioOutput.connectedFormat != format {
            readySpeechAudioOutput.playerNode.stop()
            readySpeechAudioOutput.stopEngine()
            readySpeechAudioOutput.audioEngine.connect(
                readySpeechAudioOutput.playerNode,
                to: readySpeechAudioOutput.audioEngine.mainMixerNode,
                format: format
            )
            readySpeechAudioOutput.connectedFormat = format
        }
        if !readySpeechAudioOutput.audioEngine.isRunning {
            try readySpeechAudioOutput.startEngine()
        }
        // While paused the buffer is scheduled but waits for `resumePlayback()`.
        if !isPlaybackPaused && !readySpeechAudioOutput.playerNode.isPlaying {
            readySpeechAudioOutput.playerNode.play()
        }
        return readySpeechAudioOutput
    }

    /// A new engine whose output unit is bound to `speaker` (or left on the
    /// system default when Core Audio reports no device). The device is bound
    /// before anything is connected, so the mixer picks up its format.
    private func makeSpeechAudioOutput(boundTo speaker: AudioDevice?) throws -> SpeechAudioOutput {
        let audioEngine = AVAudioEngine()
        if let speaker {
            try AudioDeviceCatalog.bindAudioUnit(audioEngine.outputNode.audioUnit, to: speaker)
        }
        let playerNode = AVAudioPlayerNode()
        audioEngine.attach(playerNode)
        let configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self, weak audioEngine] _ in
            MainActor.assumeIsolated {
                guard let audioEngine else { return }
                self?.speechAudioEngineConfigurationDidChange(audioEngine)
            }
        }
        return SpeechAudioOutput(
            audioEngine: audioEngine,
            playerNode: playerNode,
            boundSpeaker: speaker,
            configurationChangeObserver: configurationChangeObserver
        )
    }

    private func discardSpeechAudioOutput() {
        guard let speechAudioOutput else { return }
        speechAudioOutput.playerNode.stop()
        speechAudioOutput.stopEngine()
        NotificationCenter.default.removeObserver(speechAudioOutput.configurationChangeObserver)
        self.speechAudioOutput = nil
    }

    /// The engine stops itself when its speaker goes away or changes format
    /// (unplugged, AirPods switching to their call profile). Nothing it had
    /// scheduled will report playing back, so speech is stopped, which empties
    /// the queue rather than leaving `isSpeaking` and `hasQueuedSpeech` stuck
    /// on. The next sentence builds a fresh engine on whatever speaker is then
    /// chosen. Binding a device also posts this notification, but the engine
    /// keeps running through it (measured), so a running engine is left alone.
    private func speechAudioEngineConfigurationDidChange(_ audioEngine: AVAudioEngine) {
        guard let speechAudioOutput, speechAudioOutput.audioEngine === audioEngine else { return }
        guard !audioEngine.isRunning else { return }
        if speechAudioOutput.wasStoppedBySystem {
            speechAudioOutputStoppedBySystem()
        } else {
            // Idle (OpenClicky stopped it after the last sentence): its device
            // changed under it, so the next sentence starts on a fresh engine.
            discardSpeechAudioOutput()
        }
    }

    /// The engine stopped, or may have, without OpenClicky stopping it: it is
    /// thrown away rather than restarted, and speech in progress is stopped
    /// with the rest of its queue, since nothing it scheduled will report
    /// playing back.
    private func speechAudioOutputStoppedBySystem() {
        print("🔈 LocalSpeechSynthesizer: the speech output stopped after an audio configuration change")
        discardSpeechAudioOutput()
        if speechPlaybackQueue.hasQueuedSpeech {
            stopSpeakingBecauseOutputLostIt()
        }
    }

    /// The chosen speaker changed: the user picked another, the saved one was
    /// unplugged or came back, or (on System default) the system default
    /// changed. An engine can't move to another device while it plays, so
    /// speech already playing is stopped; sentences queued after this play on
    /// the new speaker.
    /// A failure explained under the Speaker row was about the old speaker, so
    /// it's cleared even when no engine exists (the failure discarded it).
    private func speakerResolutionDidChange(_ newSpeakerResolution: AudioDeviceResolution) {
        if speechPlaybackFailureExplanation != nil {
            speechPlaybackFailureExplanation = nil
        }
        guard let speechAudioOutput, speechAudioOutput.boundSpeaker != newSpeakerResolution.deviceToUse else { return }
        if speechPlaybackQueue.isSpeaking {
            print("🔈 LocalSpeechSynthesizer: speaker changed while speaking, stopping the current answer's speech")
            stopSpeakingBecauseOutputLostIt()
        }
        discardSpeechAudioOutput()
    }

    // MARK: - Callbacks (made outside the main actor)

    // The synthesizer and the player node don't promise which thread they call
    // these on. Every one hops with `DispatchQueue.main.async`, the delegate's
    // `didFinish` included: the synthesizer was measured calling both on the
    // main thread, so the same hop keeps an utterance's last buffer ahead of
    // its `didFinish`, which the queue relies on.

    private nonisolated static func makeRenderedBufferCallback(
        for ticket: PlaybackQueue.UtteranceTicket,
        deliveringTo localSpeechSynthesizer: LocalSpeechSynthesizer
    ) -> AVSpeechSynthesizer.BufferCallback {
        return { [weak localSpeechSynthesizer] renderedBuffer in
            // Handed over to the main queue and never touched here again: the
            // synthesizer gives every callback its own buffer and doesn't reuse
            // it (measured: every buffer a distinct object and storage, its
            // samples unchanged after later callbacks), so this isn't shared.
            nonisolated(unsafe) let renderedBufferHandedToMainQueue = renderedBuffer
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    localSpeechSynthesizer?.receiveRenderedAudio(renderedBufferHandedToMainQueue, for: ticket)
                }
            }
        }
    }

    private nonisolated static func makePlayedBackCallback(
        for ticket: PlaybackQueue.UtteranceTicket,
        deliveringTo localSpeechSynthesizer: LocalSpeechSynthesizer
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        return { [weak localSpeechSynthesizer] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    localSpeechSynthesizer?.bufferDidPlayBack(for: ticket)
                }
            }
        }
    }

    // MARK: - Voice list

    /// The installed voices `SpeechVoiceSelection` offers for
    /// `listeningLocale`, with their region named in the user's language
    /// ("Karen (Australia)").
    private static func loadVoiceOptions(for listeningLocale: Locale) -> [VoiceOption] {
        let installedVoices = AVSpeechSynthesisVoice.speechVoices().map { voice in
            InstalledSpeechVoice(
                identifier: voice.identifier,
                name: voice.name,
                languageIdentifier: voice.language,
                qualityRank: voice.quality.rawValue,
                isNoveltyVoice: voice.voiceTraits.contains(.isNoveltyVoice)
            )
        }
        return SpeechVoiceSelection.voicesForListeningLocale(listeningLocale, from: installedVoices).map { offeredVoice in
            let regionName = Locale(identifier: offeredVoice.languageIdentifier).region
                .flatMap { Locale.current.localizedString(forRegionCode: $0.identifier) }
            return VoiceOption(
                id: offeredVoice.identifier,
                name: offeredVoice.name,
                regionName: regionName,
                quality: AVSpeechSynthesisVoiceQuality(rawValue: offeredVoice.qualityRank) ?? .default
            )
        }
    }
}

extension LocalSpeechSynthesizer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        deliverRenderingEnd(of: utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        deliverRenderingEnd(of: utterance)
    }

    private nonisolated func deliverRenderingEnd(of utterance: AVSpeechUtterance) {
        // The utterance itself is passed rather than an `ObjectIdentifier`, so
        // a freed utterance's address can't be reused by a newly written one
        // and match it. Only compared by identity on the main queue.
        nonisolated(unsafe) let endedUtteranceHandedToMainQueue = utterance
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.utteranceDidEndRendering(endedUtteranceHandedToMainQueue)
            }
        }
    }
}

/// The engine and player node speech plays through, bound to one speaker.
private final class SpeechAudioOutput {
    let audioEngine: AVAudioEngine
    let playerNode: AVAudioPlayerNode
    /// The speaker the output unit was bound to, or nil if it was left on the
    /// engine's own default because Core Audio reported no device.
    let boundSpeaker: AudioDevice?
    let configurationChangeObserver: NSObjectProtocol
    /// The format the player is connected with; voices can render at
    /// different sample rates.
    var connectedFormat: AVAudioFormat?

    /// Whether the engine is stopped because OpenClicky stopped it (or never
    /// started it). Only the app calls `startEngine` and `stopEngine`, so an
    /// engine that isn't running while this is false was stopped by the
    /// system, which also posts a configuration change that may not have been
    /// handled yet.
    private var isEngineStoppedByOpenClicky = true

    var wasStoppedBySystem: Bool {
        !audioEngine.isRunning && !isEngineStoppedByOpenClicky
    }

    init(audioEngine: AVAudioEngine, playerNode: AVAudioPlayerNode, boundSpeaker: AudioDevice?, configurationChangeObserver: NSObjectProtocol) {
        self.audioEngine = audioEngine
        self.playerNode = playerNode
        self.boundSpeaker = boundSpeaker
        self.configurationChangeObserver = configurationChangeObserver
    }

    func startEngine() throws {
        audioEngine.prepare()
        try audioEngine.start()
        isEngineStoppedByOpenClicky = false
    }

    func stopEngine() {
        isEngineStoppedByOpenClicky = true
        audioEngine.stop()
    }
}
