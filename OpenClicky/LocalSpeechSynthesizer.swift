//
//  LocalSpeechSynthesizer.swift
//  OpenClicky
//
//  Speaks OpenClicky's answers with the voices installed on this Mac. Nothing
//  is sent anywhere: AVSpeechSynthesizer renders the audio on-device.
//

import AVFoundation
import Combine
import Foundation

/// Owns the one long-lived `AVSpeechSynthesizer` and the user's voice choice.
///
/// Sentences are queued with `speak(_:)` as they stream in, without waiting
/// for earlier ones. `isSpeaking` follows the synthesizer's delegate: it
/// turns on when an utterance starts and off when the last queued one
/// finishes, or at once when `stopSpeaking()` empties the queue, so
/// observers (the cursor's speaking state, the transient overlay's hide)
/// react to events instead of polling.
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

    private static let chosenVoiceIdentifierUserDefaultsKey = "selectedSpeechVoiceIdentifier"
    private static let chosenSpeechRateUserDefaultsKey = "selectedSpeechRate"

    /// The speech speeds the user can choose from: AVSpeechUtterance's whole
    /// supported range.
    static let selectableSpeechRateRange = AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate

    @Published private(set) var isSpeaking = false

    /// Installed voices for the user's language, best quality first. Novelty
    /// voices (Bubbles, Zarvox…) are left out. Refreshed when macOS reports
    /// that voices were installed or removed.
    @Published private(set) var availableVoiceOptions: [VoiceOption] = []

    /// The voice the user picked in the panel, if any. Stored by identifier;
    /// when that voice is no longer installed the best one is used instead.
    @Published private var userChosenVoiceIdentifier: String? = UserDefaults.standard.string(forKey: chosenVoiceIdentifierUserDefaultsKey)

    /// The voice answers are spoken with: the user's choice while it's still
    /// installed, otherwise the highest-quality installed voice.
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

    private let speechSynthesizer = AVSpeechSynthesizer()

    /// Utterances queued since the last `stopSpeaking()`, including the one
    /// being spoken. Held strongly so their identities stay unique while the
    /// delegate may still report on them.
    private var queuedUtterances: [AVSpeechUtterance] = []

    /// Utterances dropped by `stopSpeaking()` whose `didCancel` may still be
    /// on its way. Delegate events carry an `ObjectIdentifier`, so these are
    /// kept alive: a freed utterance's address could otherwise be reused by a
    /// newly queued one, and the late event would match the wrong utterance.
    /// The synthesizer reports in order, so once a newly queued utterance
    /// starts, every event about these has been handled and they're released.
    private var stoppedUtterancesAwaitingEvents: [AVSpeechUtterance] = []

    private var availableVoicesChangeObserver: NSObjectProtocol?

    /// True while anything queued hasn't finished being spoken, including a
    /// sentence handed over a moment ago that hasn't started yet.
    var hasQueuedSpeech: Bool {
        !queuedUtterances.isEmpty
    }

    override init() {
        super.init()
        speechSynthesizer.delegate = self
        availableVoiceOptions = Self.loadVoiceOptionsForCurrentLanguage()
        availableVoicesChangeObserver = NotificationCenter.default.addObserver(
            forName: AVSpeechSynthesizer.availableVoicesDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.availableVoiceOptions = Self.loadVoiceOptionsForCurrentLanguage()
            }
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
        queuedUtterances.append(utterance)
        speechSynthesizer.speak(utterance)
    }

    /// Stops the current utterance and drops the rest of the queue. The queue
    /// is empty from here on, so `isSpeaking` turns off now rather than when
    /// the late `didCancel` arrives: speech queued straight after this (a
    /// spoken error) then gets its own off-to-on change when it starts.
    /// The dropped utterances wait in `stoppedUtterancesAwaitingEvents` until
    /// the next utterance starts.
    func stopSpeaking() {
        stoppedUtterancesAwaitingEvents.append(contentsOf: queuedUtterances)
        queuedUtterances.removeAll()
        speechSynthesizer.stopSpeaking(at: .immediate)
        if isSpeaking {
            isSpeaking = false
        }
    }

    // MARK: - Delegate events (always handled on the main actor)

    private func utteranceDidStart(utteranceIdentifier: ObjectIdentifier) {
        guard queuedUtterances.contains(where: { ObjectIdentifier($0) == utteranceIdentifier }) else { return }
        stoppedUtterancesAwaitingEvents.removeAll()
        if !isSpeaking {
            isSpeaking = true
        }
    }

    /// Finished and cancelled utterances leave the queue; speech is over once
    /// nothing queued is left. A late `didCancel` for an utterance dropped by
    /// `stopSpeaking()` only releases it: `isSpeaking` already turned off
    /// then, and it now belongs to whatever was queued since.
    private func utteranceDidEnd(utteranceIdentifier: ObjectIdentifier) {
        stoppedUtterancesAwaitingEvents.removeAll { ObjectIdentifier($0) == utteranceIdentifier }
        guard let endedQueuedUtteranceIndex = queuedUtterances.firstIndex(where: { ObjectIdentifier($0) == utteranceIdentifier }) else { return }
        queuedUtterances.remove(at: endedQueuedUtteranceIndex)
        if queuedUtterances.isEmpty && isSpeaking {
            isSpeaking = false
        }
    }

    // MARK: - Voice list

    /// Voices whose language matches the user's (any region), without novelty
    /// voices and without duplicates (macOS lists some voices twice in
    /// different compression sizes). Sorted by quality, then voices for the
    /// user's own region, then name.
    private static func loadVoiceOptionsForCurrentLanguage() -> [VoiceOption] {
        let currentLocale = Locale.autoupdatingCurrent
        let currentLanguageCode = currentLocale.language.languageCode
        let currentRegion = currentLocale.region

        var seenVoiceKeys = Set<String>()
        var voiceOptionsWithRegionMatch: [(voiceOption: VoiceOption, isUserRegion: Bool)] = []

        for voice in AVSpeechSynthesisVoice.speechVoices() {
            let voiceLocale = Locale(identifier: voice.language)
            guard voiceLocale.language.languageCode == currentLanguageCode,
                  !voice.voiceTraits.contains(.isNoveltyVoice) else { continue }

            let duplicateDetectionKey = "\(voice.name)|\(voice.language)|\(voice.quality.rawValue)"
            guard seenVoiceKeys.insert(duplicateDetectionKey).inserted else { continue }

            let regionName = voiceLocale.region.flatMap { currentLocale.localizedString(forRegionCode: $0.identifier) }
            voiceOptionsWithRegionMatch.append((
                voiceOption: VoiceOption(id: voice.identifier, name: voice.name, regionName: regionName, quality: voice.quality),
                isUserRegion: voiceLocale.region == currentRegion
            ))
        }

        return voiceOptionsWithRegionMatch
            .sorted { first, second in
                if first.voiceOption.quality != second.voiceOption.quality {
                    return first.voiceOption.quality.rawValue > second.voiceOption.quality.rawValue
                }
                if first.isUserRegion != second.isUserRegion {
                    return first.isUserRegion
                }
                return first.voiceOption.displayName.localizedStandardCompare(second.voiceOption.displayName) == .orderedAscending
            }
            .map(\.voiceOption)
    }
}

// The synthesizer doesn't promise which thread it calls its delegate on.
// Hopping with `DispatchQueue.main.async` keeps the callbacks in the order
// they were sent, which `isSpeaking` relies on.
extension LocalSpeechSynthesizer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let utteranceIdentifier = ObjectIdentifier(utterance)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.utteranceDidStart(utteranceIdentifier: utteranceIdentifier)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let utteranceIdentifier = ObjectIdentifier(utterance)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.utteranceDidEnd(utteranceIdentifier: utteranceIdentifier)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let utteranceIdentifier = ObjectIdentifier(utterance)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.utteranceDidEnd(utteranceIdentifier: utteranceIdentifier)
            }
        }
    }
}
