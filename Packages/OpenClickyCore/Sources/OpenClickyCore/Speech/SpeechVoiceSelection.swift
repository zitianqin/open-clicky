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
    /// Voices that speak the listening language, without novelty voices and
    /// without duplicates (macOS lists some voices twice, in different
    /// compression sizes). If any of them is for the listening locale's own
    /// region, only those are offered, so a Hong Kong listener isn't offered
    /// mainland voices; otherwise all of them are. Best quality first, then
    /// by name and language.
    ///
    /// A voice speaks the listening language when its language code is the
    /// same, or when Foundation's locale data (CLDR) gives the two languages,
    /// in their regions, a common parent. The second case exists because
    /// Apple names one language two ways: the recognizer lists Cantonese as
    /// `zh-HK` while the Cantonese voice is `yue-HK` (measured on macOS 27).
    /// CLDR makes `zh-HK` the parent of `yue-HK`, but not of `zh-CN` or
    /// `zh-TW`, and gives no common parent to different languages that only
    /// share a region (`en-CA` and `fr-CA`, `en-IN` and `hi-IN`), so a region
    /// alone never pulls in another language's voices.
    public static func voicesForListeningLocale(
        _ listeningLocale: Locale,
        from installedVoices: [InstalledSpeechVoice]
    ) -> [InstalledSpeechVoice] {
        let listeningLanguageInRegion = languageInRegion(of: listeningLocale)

        var seenVoiceKeys = Set<String>()
        var voicesSpeakingTheListeningLanguage: [InstalledSpeechVoice] = []
        for installedVoice in installedVoices where !installedVoice.isNoveltyVoice {
            let voiceLanguageInRegion = languageInRegion(of: Locale(identifier: installedVoice.languageIdentifier))
            let speaksTheListeningLanguage = voiceLanguageInRegion.languageCode == listeningLanguageInRegion.languageCode
                || voiceLanguageInRegion.hasCommonParent(with: listeningLanguageInRegion)
            guard speaksTheListeningLanguage else { continue }

            let duplicateDetectionKey = "\(installedVoice.name)|\(installedVoice.languageIdentifier)|\(installedVoice.qualityRank)"
            guard seenVoiceKeys.insert(duplicateDetectionKey).inserted else { continue }

            voicesSpeakingTheListeningLanguage.append(installedVoice)
        }

        let voicesForTheListeningRegion = voicesSpeakingTheListeningLanguage.filter { voice in
            listeningLanguageInRegion.region != nil
                && languageInRegion(of: Locale(identifier: voice.languageIdentifier)).region == listeningLanguageInRegion.region
        }
        let offeredVoices = voicesForTheListeningRegion.isEmpty ? voicesSpeakingTheListeningLanguage : voicesForTheListeningRegion

        return offeredVoices.sorted { first, second in
            if first.qualityRank != second.qualityRank {
                return first.qualityRank > second.qualityRank
            }
            if first.name != second.name {
                return first.name.localizedStandardCompare(second.name) == .orderedAscending
            }
            return first.languageIdentifier < second.languageIdentifier
        }
    }

    /// The locale's language and region only. The script and extras are left
    /// out because the same language is spelled several ways (`zh-HK`,
    /// `zh_HK`, `zh-Hant_HK`), and CLDR's parent data only links the plain
    /// language-and-region forms (measured: `zh-Hant-HK` and `yue-HK` have
    /// no common parent, `zh-HK` and `yue-HK` do).
    private static func languageInRegion(of locale: Locale) -> Locale.Language {
        Locale.Language(languageCode: locale.language.languageCode, script: nil, region: locale.region)
    }
}
