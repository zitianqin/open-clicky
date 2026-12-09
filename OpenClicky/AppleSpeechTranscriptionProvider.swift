//
//  AppleSpeechTranscriptionProvider.swift
//  OpenClicky
//
//  Push-to-talk transcription with Apple's Speech framework, on-device only.
//  Nothing the user says is sent to a server: if the user's language can't be
//  recognized on this Mac, dictation refuses to start instead of falling back
//  to Apple's server recognition.
//

import AVFoundation
import Foundation
import Speech

enum AppleSpeechTranscriptionProviderError: LocalizedError {
    /// The user's language has no on-device recognition model on this Mac,
    /// usually because Dictation is off or the language isn't downloaded.
    case onDeviceRecognitionUnavailable

    var errorDescription: String? {
        switch self {
        case .onDeviceRecognitionUnavailable:
            return "On-device speech recognition isn't available for \(Locale.autoupdatingCurrent.identifier)"
        }
    }
}

/// Creates on-device recognition sessions for the user's current locale.
/// Stateless, so the availability check can be re-run whenever the panel
/// opens (the user may have downloaded their language in the meantime).
enum AppleSpeechTranscriptionProvider {
    /// True when speech in the user's language can be recognized on this Mac
    /// without a server.
    static var isOnDeviceRecognitionAvailableForCurrentLocale: Bool {
        makeOnDeviceSpeechRecognizer() != nil
    }

    /// Starts recognizing audio passed to `appendAudioBuffer`. `keyterms` are
    /// words the recognizer should favour (product names it would otherwise
    /// mishear). Throws `onDeviceRecognitionUnavailable` rather than using
    /// server recognition.
    static func startStreamingSession(
        keyterms: [String],
        onTranscriptUpdate: @escaping (String) -> Void,
        onFinalTranscriptReady: @escaping (String) -> Void,
        onError: @escaping (Error) -> Void
    ) throws -> AppleSpeechTranscriptionSession {
        guard let onDeviceSpeechRecognizer = makeOnDeviceSpeechRecognizer() else {
            throw AppleSpeechTranscriptionProviderError.onDeviceRecognitionUnavailable
        }

        return AppleSpeechTranscriptionSession(
            onDeviceSpeechRecognizer: onDeviceSpeechRecognizer,
            keyterms: keyterms,
            onTranscriptUpdate: onTranscriptUpdate,
            onFinalTranscriptReady: onFinalTranscriptReady,
            onError: onError
        )
    }

    /// A recognizer for the user's own locale, or nil when that locale can't
    /// be recognized on-device. There is deliberately no fallback locale: a
    /// recognizer for a language the user isn't speaking would only produce
    /// nonsense.
    private static func makeOnDeviceSpeechRecognizer() -> SFSpeechRecognizer? {
        guard let speechRecognizer = SFSpeechRecognizer(locale: Locale.autoupdatingCurrent),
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

    private var latestRecognizedText = ""
    private var hasRequestedFinalTranscript = false
    private var hasDeliveredFinalTranscript = false

    fileprivate init(
        onDeviceSpeechRecognizer: SFSpeechRecognizer,
        keyterms: [String],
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
        recognitionRequest.contextualStrings = keyterms
        // The recognizer was only created because it supports on-device
        // recognition; this makes sure audio never leaves the Mac.
        recognitionRequest.requiresOnDeviceRecognition = true

        recognitionTask = onDeviceSpeechRecognizer.recognitionTask(with: recognitionRequest) { [weak self] result, error in
            self?.handleRecognitionEvent(result: result, error: error)
        }
    }

    func appendAudioBuffer(_ audioBuffer: AVAudioPCMBuffer) {
        guard !hasRequestedFinalTranscript else { return }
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
            latestRecognizedText = result.bestTranscription.formattedString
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
