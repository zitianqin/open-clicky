//
//  SpeechRecognitionSettings.swift
//  OpenClicky
//
//  What push-to-talk listens for: the language (picked in Settings › Voice
//  from the languages this Mac can recognise on-device) and the user's custom
//  words. Dictation, the voice list and the settings window all read them
//  from this one place.
//

import Combine
import Foundation
import OpenClickyCore

/// One language the user can listen in, named in the user's own language.
struct ListeningLanguageOption: Identifiable, Equatable {
    let localeIdentifier: String
    let displayName: String

    var id: String { localeIdentifier }
}

/// Created once by CompanionManager and shared with dictation, the speech
/// synthesizer, the panel and the settings window: the single source of truth
/// for the listening language and custom words.
///
/// The on-device languages are read from the Speech framework at launch, when
/// the panel opens or the settings window becomes key, and on every
/// push-to-talk, because the user adds and removes them in System Settings
/// and macOS posts no notification for it. (`SFSpeechRecognizerDelegate.availabilityDidChange`
/// doesn't help: it reports `isAvailable`, which was measured true for French
/// before French could be recognised on-device.) Reading them takes about
/// 140 ms the first time (10 ms after), so it runs off the main actor.
@MainActor
final class SpeechRecognitionSettings: ObservableObject {
    private static let savedListeningLocaleIdentifierUserDefaultsKey = "listeningLocaleIdentifier"
    private static let customVocabularyWordsUserDefaultsKey = "customVocabularyWords"

    /// System Settings › Keyboard, where Dictation and its languages live.
    static let dictationSystemSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")

    /// The languages this Mac can recognise without a server, sorted by name.
    /// Empty until the first read finishes.
    @Published private(set) var onDeviceListeningLanguageOptions: [ListeningLanguageOption] = []

    /// Whether the system language can be recognised on-device, as the Speech
    /// framework answers for the system locale itself.
    ///
    /// True until the first read (about 140 ms after launch) says otherwise.
    /// Asking at launch would make a recognizer on the main thread, and the
    /// only cost of guessing is on a Mac without Dictation, whose warning
    /// appears a moment late (a press before then is refused by the
    /// recognizer with the same warning). Guessing false would flash the
    /// warning on every Mac where dictation works.
    @Published private(set) var isSystemLanguageOnDevice = true

    /// The locale the Speech framework recognises the system language as,
    /// which names the System default entry. Nil until the first read, or
    /// while the system language isn't on-device.
    @Published private(set) var systemRecognitionLocaleIdentifier: String?

    /// What the user picked in the Language menu, or nil for "System default".
    @Published private(set) var savedListeningLocaleIdentifier: String?

    /// The language push-to-talk listens in right now. Until the on-device
    /// languages have been read once, the saved pick is used as it is; if it
    /// can't be recognised on-device, the press listens in the system
    /// language instead (see `BuddyDictationManager`).
    @Published private(set) var listeningLocaleResolution: ListeningLocaleResolution

    /// The user's words, cleaned, in the order they were added.
    @Published private(set) var customWords: [String]

    /// Identifies the latest read of the on-device languages, so a slower,
    /// older read finishing later doesn't overwrite a newer one.
    private var latestOnDeviceLanguagesReadIdentifier = UUID()

    init() {
        let savedListeningLocaleIdentifier = UserDefaults.standard.string(forKey: Self.savedListeningLocaleIdentifierUserDefaultsKey)
        self.savedListeningLocaleIdentifier = savedListeningLocaleIdentifier
        self.listeningLocaleResolution = ListeningLocaleResolution(
            chosenLocaleIdentifierToUse: savedListeningLocaleIdentifier,
            unavailableSavedLocaleIdentifier: nil
        )
        self.customWords = SpeechRecognitionVocabulary.cleanedCustomWords(
            UserDefaults.standard.stringArray(forKey: Self.customVocabularyWordsUserDefaultsKey) ?? []
        )
        refreshOnDeviceListeningLanguages()
    }

    /// The locale push-to-talk listens in and the voice list follows.
    var listeningLocale: Locale {
        Self.listeningLocale(for: listeningLocaleResolution)
    }

    /// The chosen locale, or the system's own (which follows the user's
    /// changes in System Settings) when listening in the system language.
    static func listeningLocale(for listeningLocaleResolution: ListeningLocaleResolution) -> Locale {
        guard let chosenLocaleIdentifierToUse = listeningLocaleResolution.chosenLocaleIdentifierToUse else {
            return .autoupdatingCurrent
        }
        return Locale(identifier: chosenLocaleIdentifierToUse)
    }

    /// Whether push-to-talk can transcribe at all. A chosen language is only
    /// used while it is on-device, so only the system language can be
    /// missing.
    var isOnDeviceRecognitionAvailable: Bool {
        !listeningLocaleResolution.isUsingSystemLanguage || isSystemLanguageOnDevice
    }

    /// The name of the language System default actually listens in, for its
    /// menu entry, or nil before the first read and when the system language
    /// can't be recognised on-device (the entry then reads "System default"
    /// and the row says how to fix it). Named from the recognizer's own
    /// locale rather than the system locale, because the framework maps the
    /// system locale onto one it lists (`en` becomes `en-AU`), and the system
    /// locale's identifier can carry extras (a separate region for formats,
    /// a calendar) that would read as noise in a menu.
    var systemLanguageDisplayName: String? {
        guard let systemRecognitionLocaleIdentifier else { return nil }
        return Locale.current.localizedString(forIdentifier: systemRecognitionLocaleIdentifier) ?? systemRecognitionLocaleIdentifier
    }

    /// The saved language's name while it isn't on-device any more, for the
    /// row's one-line reason.
    var unavailableSavedListeningLanguageDisplayName: String? {
        guard let unavailableSavedLocaleIdentifier = listeningLocaleResolution.unavailableSavedLocaleIdentifier else { return nil }
        return Locale.current.localizedString(forIdentifier: unavailableSavedLocaleIdentifier) ?? unavailableSavedLocaleIdentifier
    }

    /// What each recognition request is biased towards: the custom words,
    /// then OpenClicky's built-in names.
    var contextualStrings: [String] {
        SpeechRecognitionVocabulary.contextualStrings(customWords: customWords)
    }

    /// Takes effect from the next push-to-talk; the voice list follows at once.
    /// Nil goes back to the system language.
    func chooseListeningLocale(identifier localeIdentifier: String?) {
        savedListeningLocaleIdentifier = localeIdentifier
        if let localeIdentifier {
            UserDefaults.standard.set(localeIdentifier, forKey: Self.savedListeningLocaleIdentifierUserDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.savedListeningLocaleIdentifierUserDefaultsKey)
        }
        updateListeningLocaleResolution()
    }

    func canAddCustomWord(_ candidateWord: String) -> Bool {
        SpeechRecognitionVocabulary.canAdd(candidateWord, to: customWords)
    }

    /// Adds the cleaned word at the end. Ignored if it's empty, already there
    /// in any case, or the list is full (the field's Add button is disabled
    /// then too).
    func addCustomWord(_ candidateWord: String) {
        guard canAddCustomWord(candidateWord) else { return }
        saveCustomWords(SpeechRecognitionVocabulary.cleanedCustomWords(customWords + [candidateWord]))
    }

    func removeCustomWord(_ customWord: String) {
        saveCustomWords(customWords.filter { $0 != customWord })
    }

    /// Re-reads which languages can be recognised on-device. Called at launch,
    /// when the panel opens, when the settings window becomes key and on
    /// every push-to-talk.
    func refreshOnDeviceListeningLanguages() {
        let onDeviceLanguagesReadIdentifier = UUID()
        latestOnDeviceLanguagesReadIdentifier = onDeviceLanguagesReadIdentifier
        Task {
            let onDeviceRecognitionLanguages = await Task.detached(priority: .userInitiated) {
                AppleSpeechTranscriptionProvider.readOnDeviceRecognitionLanguages()
            }.value
            guard onDeviceLanguagesReadIdentifier == latestOnDeviceLanguagesReadIdentifier else { return }
            applyOnDeviceRecognitionLanguages(onDeviceRecognitionLanguages)
        }
    }

    private func applyOnDeviceRecognitionLanguages(_ onDeviceRecognitionLanguages: OnDeviceRecognitionLanguages) {
        let newListeningLanguageOptions = onDeviceRecognitionLanguages.localeIdentifiers
            .map { localeIdentifier in
                ListeningLanguageOption(
                    localeIdentifier: localeIdentifier,
                    displayName: Locale.current.localizedString(forIdentifier: localeIdentifier) ?? localeIdentifier
                )
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        if onDeviceListeningLanguageOptions != newListeningLanguageOptions {
            onDeviceListeningLanguageOptions = newListeningLanguageOptions
        }
        if isSystemLanguageOnDevice != onDeviceRecognitionLanguages.isSystemLanguageOnDevice {
            isSystemLanguageOnDevice = onDeviceRecognitionLanguages.isSystemLanguageOnDevice
        }
        if systemRecognitionLocaleIdentifier != onDeviceRecognitionLanguages.systemRecognitionLocaleIdentifier {
            systemRecognitionLocaleIdentifier = onDeviceRecognitionLanguages.systemRecognitionLocaleIdentifier
        }
        updateListeningLocaleResolution()
    }

    private func updateListeningLocaleResolution() {
        let newListeningLocaleResolution = ListeningLocaleResolution.resolve(
            savedLocaleIdentifier: savedListeningLocaleIdentifier,
            onDeviceLocaleIdentifiers: onDeviceListeningLanguageOptions.map(\.localeIdentifier)
        )
        if listeningLocaleResolution != newListeningLocaleResolution {
            listeningLocaleResolution = newListeningLocaleResolution
        }
    }

    private func saveCustomWords(_ newCustomWords: [String]) {
        customWords = newCustomWords
        UserDefaults.standard.set(newCustomWords, forKey: Self.customVocabularyWordsUserDefaultsKey)
    }
}
