import Foundation
import Testing
@testable import OpenClickyCore

struct SpeechVoiceSelectionTests {
    private static let defaultQuality = 1
    private static let enhancedQuality = 2
    private static let premiumQuality = 3

    private static let karenAustralia = InstalledSpeechVoice(identifier: "karen", name: "Karen", languageIdentifier: "en-AU", qualityRank: premiumQuality, isNoveltyVoice: false)
    private static let samanthaUnitedStates = InstalledSpeechVoice(identifier: "samantha", name: "Samantha", languageIdentifier: "en-US", qualityRank: enhancedQuality, isNoveltyVoice: false)
    private static let danielUnitedKingdom = InstalledSpeechVoice(identifier: "daniel", name: "Daniel", languageIdentifier: "en-GB", qualityRank: enhancedQuality, isNoveltyVoice: false)
    private static let zarvox = InstalledSpeechVoice(identifier: "zarvox", name: "Zarvox", languageIdentifier: "en-US", qualityRank: defaultQuality, isNoveltyVoice: true)
    private static let thomasFrance = InstalledSpeechVoice(identifier: "thomas", name: "Thomas", languageIdentifier: "fr-FR", qualityRank: defaultQuality, isNoveltyVoice: false)
    private static let amelieCanada = InstalledSpeechVoice(identifier: "amelie", name: "Amélie", languageIdentifier: "fr-CA", qualityRank: enhancedQuality, isNoveltyVoice: false)

    private static let sinjiHongKongCantonese = InstalledSpeechVoice(identifier: "sinji", name: "Sinji", languageIdentifier: "yue-HK", qualityRank: defaultQuality, isNoveltyVoice: false)
    private static let tingtingChinaMainland = InstalledSpeechVoice(identifier: "tingting", name: "Tingting", languageIdentifier: "zh-CN", qualityRank: enhancedQuality, isNoveltyVoice: false)
    private static let meijiaTaiwan = InstalledSpeechVoice(identifier: "meijia", name: "Meijia", languageIdentifier: "zh-TW", qualityRank: defaultQuality, isNoveltyVoice: false)

    private static let installedVoices = [karenAustralia, samanthaUnitedStates, danielUnitedKingdom, zarvox, thomasFrance, amelieCanada]
    private static let installedChineseVoices = [sinjiHongKongCantonese, tingtingChinaMainland, meijiaTaiwan]

    /// The first voice offered is the default until the user picks one.
    @Test func anAustralianListenerIsOfferedEveryEnglishVoiceWithTheAustralianOneFirst() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-AU"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.karenAustralia, Self.danielUnitedKingdom, Self.samanthaUnitedStates])
    }

    @Test func theListeningRegionComesBeforeABetterVoiceFromAnotherRegion() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "fr-FR"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.thomasFrance, Self.amelieCanada])
    }

    @Test func withNoVoiceForTheListeningRegionEveryVoiceForTheLanguageIsOfferedBestFirstWithoutNoveltyVoices() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-IE"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.karenAustralia, Self.danielUnitedKingdom, Self.samanthaUnitedStates])
    }

    /// The recognizer calls Cantonese `zh-HK`; the Cantonese voice is `yue-HK`.
    @Test func aHongKongChineseListenerIsOfferedTheCantoneseVoiceFirstThenTheMandarinOnes() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "zh-HK"), from: Self.installedChineseVoices)
        #expect(offeredVoices == [Self.sinjiHongKongCantonese, Self.tingtingChinaMainland, Self.meijiaTaiwan])
    }

    @Test func aMainlandChineseListenerIsNotOfferedTheCantoneseVoice() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "zh-CN"), from: Self.installedChineseVoices)
        #expect(offeredVoices == [Self.tingtingChinaMainland, Self.meijiaTaiwan])
    }

    /// Sharing a region doesn't make another language's voice speak yours.
    @Test func anEnglishCanadianListenerIsNotOfferedFrenchCanadianVoices() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-CA"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.karenAustralia, Self.danielUnitedKingdom, Self.samanthaUnitedStates])
    }

    @Test func duplicateListingsOfOneVoiceAreOfferedOnce() {
        let compressedKaren = InstalledSpeechVoice(identifier: "karen-compact", name: "Karen", languageIdentifier: "en-AU", qualityRank: Self.premiumQuality, isNoveltyVoice: false)
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-AU"), from: [Self.karenAustralia, compressedKaren])
        #expect(offeredVoices == [Self.karenAustralia])
    }
}
