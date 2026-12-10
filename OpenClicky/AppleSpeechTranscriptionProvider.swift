//
//  AppleSpeechTranscriptionProvider.swift
//  OpenClicky
//
//  Push-to-talk transcription with Apple's Speech framework, on-device only.
//  Nothing the user says is sent to a server: if the listening language can't
//  be recognized on this Mac, dictation refuses to start instead of falling
//  back to Apple's server recognition.
//

import AVFoundation
import Foundation
import OpenClickyCore
import os
import Speech

enum AppleSpeechTranscriptionProviderError: LocalizedError {
    /// The listening language has no on-device recognition model on this Mac,
    /// usually because Dictation is off or the language isn't downloaded.
    case onDeviceRecognitionUnavailable(localeIdentifier: String)

    var errorDescription: String? {
        switch self {
        case .onDeviceRecognitionUnavailable(let localeIdentifier):
            return "On-device speech recognition isn't available for \(localeIdentifier)"
        }
    }
}

/// The languages this Mac can recognise without a server, read in one go.
struct OnDeviceRecognitionLanguages: Sendable {
    /// Identifiers from `SFSpeechRecognizer.supportedLocales()` whose
    /// recognizer supports on-device recognition.
    let localeIdentifiers: [String]
    /// Whether the system locale itself can be recognised on-device.
    let isSystemLanguageOnDevice: Bool
    /// The locale the Speech framework recognises the system language as
    /// (it maps `en_US_POSIX` or `en` onto a locale it lists, such as
    /// `en-AU`), while that is on-device; nil otherwise.
    let systemRecognitionLocaleIdentifier: String?
}

/// Creates on-device recognition sessions for the listening locale.
/// Stateless, so the availability checks can be re-run whenever the panel
/// opens (the user may have downloaded a language in the meantime).
enum AppleSpeechTranscriptionProvider {
    /// Every supported locale whose recognizer runs on-device, plus the system
    /// locale's answer and the locale the framework maps it to. Makes one
    /// recognizer per supported locale (62 on macOS 27), about 140 ms the
    /// first time, so callers run it off the main actor. Nothing is
    /// hardcoded: the list is whatever this Mac has downloaded.
    nonisolated static func readOnDeviceRecognitionLanguages() -> OnDeviceRecognitionLanguages {
        let onDeviceLocaleIdentifiers = SFSpeechRecognizer.supportedLocales()
            .filter { supportedLocale in
                SFSpeechRecognizer(locale: supportedLocale)?.supportsOnDeviceRecognition == true
            }
            .map(\.identifier)
        let systemOnDeviceSpeechRecognizer = makeOnDeviceSpeechRecognizer(for: .autoupdatingCurrent)
        return OnDeviceRecognitionLanguages(
            localeIdentifiers: onDeviceLocaleIdentifiers,
            isSystemLanguageOnDevice: systemOnDeviceSpeechRecognizer != nil,
            systemRecognitionLocaleIdentifier: systemOnDeviceSpeechRecognizer?.locale.identifier
        )
    }

    /// Starts recognizing audio passed to `appendAudioBuffer` in
    /// `listeningLocale`. `contextualStrings` are words the recognizer should
    /// favour (names it would otherwise mishear). Throws
    /// `onDeviceRecognitionUnavailable` rather than using server recognition.
    static func startStreamingSession(
        listeningLocale: Locale,
        contextualStrings: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) throws -> AppleSpeechTranscriptionSession {
        guard let onDeviceSpeechRecognizer = makeOnDeviceSpeechRecognizer(for: listeningLocale) else {
            throw AppleSpeechTranscriptionProviderError.onDeviceRecognitionUnavailable(localeIdentifier: listeningLocale.identifier)
        }

        return AppleSpeechTranscriptionSession(
            onDeviceSpeechRecognizer: onDeviceSpeechRecognizer,
            contextualStrings: contextualStrings,
            onTranscriptUpdate: onTranscriptUpdate,
            onFinalTranscriptReady: onFinalTranscriptReady,
            onError: onError
        )
    }

    /// A recognizer for `listeningLocale`, or nil when that locale can't be
    /// recognized on-device. There is deliberately no fallback locale: a
    /// recognizer for a language the user isn't speaking would only produce
    /// nonsense.
    private nonisolated static func makeOnDeviceSpeechRecognizer(for listeningLocale: Locale) -> SFSpeechRecognizer? {
        guard let speechRecognizer = SFSpeechRecognizer(locale: listeningLocale),
              speechRecognizer.supportsOnDeviceRecognition else {
            return nil
        }
        return speechRecognizer
    }
}

/// One push-to-talk recording. Audio is appended while the shortcut is held;
/// `requestFinalTranscript()` ends the audio and the recognizer then reports
/// the final transcript (or an error).
final class AppleSpeechTranscriptionSession: NSObject {
    private let recognitionRequest: SFSpeechAudioBufferRecognitionRequest
    private var recognitionTask: SFSpeechRecognitionTask?
    private let onTranscriptUpdate: (String) -> Void
    private let onFinalTranscriptReady: (String) -> Void
    private let onError: (Error) -> Void

    /// The whole transcript so far. The on-device recognizer starts its
    /// result over about every 60 s of audio, so each recognized text goes
    /// through the accumulator, which keeps the segments before a reset.
    private var latestRecognizedText = ""
    private var segmentedTranscriptAccumulator = SegmentedTranscriptAccumulator()
    /// Seconds of audio appended so far, which tell the accumulator when a
    /// reset is possible. Audio arrives on the microphone tap's thread and
    /// results on the recognizer's, so the total sits behind a lock.
    private let audioSecondsFed = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    private var hasRequestedFinalTranscript = false
    private var hasDeliveredFinalTranscript = false

    fileprivate init(
        onDeviceSpeechRecognizer: SFSpeechRecognizer,
        contextualStrings: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        self.onTranscriptUpdate = onTranscriptUpdate
        self.onFinalTranscriptReady = onFinalTranscriptReady
        self.onError = onError

        super.init()

        recognitionRequest.shouldReportPartialResults = true
        recognitionRequest.taskHint = .dictation
        recognitionRequest.addsPunctuation = true
        recognitionRequest.contextualStrings = contextualStrings
        // The recognizer was only created because it supports on-device
        // recognition; this makes sure audio never leaves the Mac.
        recognitionRequest.requiresOnDeviceRecognition = true

        recognitionTask = onDeviceSpeechRecognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            self?.handleRecognitionEvent(result: result, error: error)
        }
    }

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        guard !hasRequestedFinalTranscript else { return }
        let bufferSampleRate = audioBuffer.format.sampleRate
        if bufferSampleRate > 0 {
            let bufferAudioSeconds = TimeInterval(audioBuffer.frameLength) / bufferSampleRate
            audioSecondsFed.withLock { audioSecondsFedSoFar in audioSecondsFedSoFar += bufferAudioSeconds }
        }
        recognitionRequest.append(audioBuffer)
    }

    func requestFinalTranscript() {
        guard !hasRequestedFinalTranscript else { return }
        hasRequestedFinalTranscript = true
        recognitionRequest.endAudio()
    }

    func cancel() {
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func handleRecognitionEvent(
        result: SFSpeechRecognitionResult?,
        error: Error?
    ) {
        if let result {
            latestRecognizedText = segmentedTranscriptAccumulator.transcript(
                afterReceiving: result.bestTranscription.formattedString,
                audioSecondsFed: audioSecondsFed.withLock { audioSecondsFedSoFar in audioSecondsFedSoFar }
            )
            onTranscriptUpdate(latestRecognizedText)

            if result.isFinal {
                deliverFinalTranscriptIfNeeded(latestRecognizedText)
                return
            }
        }

        guard let error else { return }

        if hasRequestedFinalTranscript && !latestRecognizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            deliverFinalTranscriptIfNeeded(latestRecognizedText)
        } else {
            onError(error)
        }
    }

    private func deliverFinalTranscriptIfNeeded(_ transcriptText: String) {
        guard !hasDeliveredFinalTranscript else { return }
        hasDeliveredFinalTranscript = true
        onFinalTranscriptReady(transcriptText)
    }

    deinit {
        cancel()
    }
}
