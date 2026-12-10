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

    private static let installedVoices = [karenAustralia, samanthaUnitedStates, danielUnitedKingdom, zarvox, thomasFrance, amelieCanada]

    @Test func aFrenchListenerIsOfferedOnlyFrenchVoicesBestFirst() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "fr-FR"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.amelieCanada, Self.thomasFrance])
    }

    @Test func noveltyVoicesAreLeftOutAndTheListeningRegionComesFirstWithinAQuality() {
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-GB"), from: Self.installedVoices)
        #expect(offeredVoices == [Self.karenAustralia, Self.danielUnitedKingdom, Self.samanthaUnitedStates])
    }

    @Test func duplicateListingsOfOneVoiceAreOfferedOnce() {
        let compressedKaren = InstalledSpeechVoice(identifier: "karen-compact", name: "Karen", languageIdentifier: "en-AU", qualityRank: Self.premiumQuality, isNoveltyVoice: false)
        let offeredVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-AU"), from: [Self.karenAustralia, compressedKaren])
        #expect(offeredVoices == [Self.karenAustralia])
    }

    // The saved English voice isn't offered to a French listener, so the best French voice
    // speaks; the pick isn't cleared, so it comes back when the user listens in English again.
    @Test func aPickFromAnotherLanguageGivesWayToTheBestOfferedVoice() {
        let frenchVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "fr-FR"), from: Self.installedVoices)
        #expect(SpeechVoiceSelection.voiceToSpeakWith(userChosenVoiceIdentifier: "samantha", offeredVoices: frenchVoices) == Self.amelieCanada)

        let englishVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-AU"), from: Self.installedVoices)
        #expect(SpeechVoiceSelection.voiceToSpeakWith(userChosenVoiceIdentifier: "samantha", offeredVoices: englishVoices) == Self.samanthaUnitedStates)
    }

    @Test func noPickSpeaksWithTheBestOfferedVoice() {
        let englishVoices = SpeechVoiceSelection.voicesForListeningLocale(Locale(identifier: "en-US"), from: Self.installedVoices)
        #expect(SpeechVoiceSelection.voiceToSpeakWith(userChosenVoiceIdentifier: nil, offeredVoices: englishVoices) == Self.karenAustralia)
        #expect(SpeechVoiceSelection.voiceToSpeakWith(userChosenVoiceIdentifier: nil, offeredVoices: []) == nil)
    }
}
