import Foundation

/// One voice installed on this Mac, as `AVSpeechSynthesisVoice` reports it.
/// The app reads these (it owns the AVFoundation calls); this package only
/// decides which ones to offer and which one speaks.
public struct InstalledSpeechVoice: Equatable, Sendable {
    public let identifier: String
    public let name: String
    /// The voice's BCP 47 language, such as `fr-CA`.
    public let languageIdentifier: String
    /// `AVSpeechSynthesisVoiceQuality.rawValue`: higher is better (default,
    /// enhanced, premium).
    public let qualityRank: Int
    /// Bubbles, Zarvox and the like.
    public let isNoveltyVoice: Bool

    public init(identifier: String, name: String, languageIdentifier: String, qualityRank: Int, isNoveltyVoice: Bool) {
        self.identifier = identifier
        self.name = name
        self.languageIdentifier = languageIdentifier
        self.qualityRank = qualityRank
        self.isNoveltyVoice = isNoveltyVoice
    }
}

/// Which voices speak answers. They follow the language push-to-talk listens
/// in, so someone who speaks French to OpenClicky is answered by a French
/// voice.
public enum SpeechVoiceSelection {
    /// Voices for the listening language (any region), without novelty voices
    /// and without duplicates (macOS lists some voices twice, in different
    /// compression sizes). Best quality first, then voices for the listening
    /// locale's own region, then by name and language.
    public static func voicesForListeningLocale(
        _ listeningLocale: Locale,
        from installedVoices: [InstalledSpeechVoice]
    ) -> [InstalledSpeechVoice] {
        let listeningLanguageCode = listeningLocale.language.languageCode
        let listeningRegion = listeningLocale.region

        var seenVoiceKeys = Set<String>()
        var matchingVoicesWithRegionMatch: [(voice: InstalledSpeechVoice, isListeningRegion: Bool)] = []
        for installedVoice in installedVoices {
            let voiceLocale = Locale(identifier: installedVoice.languageIdentifier)
            guard voiceLocale.language.languageCode == listeningLanguageCode,
                  !installedVoice.isNoveltyVoice else { continue }

            let duplicateDetectionKey = "\(installedVoice.name)|\(installedVoice.languageIdentifier)|\(installedVoice.qualityRank)"
            guard seenVoiceKeys.insert(duplicateDetectionKey).inserted else { continue }

            matchingVoicesWithRegionMatch.append((
                voice: installedVoice,
                isListeningRegion: voiceLocale.region == listeningRegion
            ))
        }

        return matchingVoicesWithRegionMatch
            .sorted { first, second in
                if first.voice.qualityRank != second.voice.qualityRank {
                    return first.voice.qualityRank > second.voice.qualityRank
                }
                if first.isListeningRegion != second.isListeningRegion {
                    return first.isListeningRegion
                }
                if first.voice.name != second.voice.name {
                    return first.voice.name.localizedStandardCompare(second.voice.name) == .orderedAscending
                }
                return first.voice.languageIdentifier < second.voice.languageIdentifier
            }
            .map(\.voice)
    }

    /// The voice that speaks: the user's pick while it is offered for the
    /// listening language, otherwise the first (best) one offered. The pick is
    /// kept, not cleared, when it isn't offered, so switching back to its
    /// language brings it back.
    public static func voiceToSpeakWith(
        userChosenVoiceIdentifier: String?,
        offeredVoices: [InstalledSpeechVoice]
    ) -> InstalledSpeechVoice? {
        offeredVoices.first { $0.identifier == userChosenVoiceIdentifier } ?? offeredVoices.first
    }
}
