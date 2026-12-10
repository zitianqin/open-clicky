import Testing
@testable import OpenClickyCore

struct ListeningLocaleResolutionTests {
    private static let onDeviceLocaleIdentifiers = ["en-AU", "en-US", "fr-FR"]

    @Test func nothingSavedListensInTheSystemLanguage() {
        let resolution = ListeningLocaleResolution.resolve(savedLocaleIdentifier: nil, onDeviceLocaleIdentifiers: Self.onDeviceLocaleIdentifiers)
        #expect(resolution == ListeningLocaleResolution(chosenLocaleIdentifierToUse: nil, unavailableSavedLocaleIdentifier: nil))
        #expect(resolution.isUsingSystemLanguage)
    }

    @Test func savedLocaleIsUsedWhileOnDevice() {
        let resolution = ListeningLocaleResolution.resolve(savedLocaleIdentifier: "fr-FR", onDeviceLocaleIdentifiers: Self.onDeviceLocaleIdentifiers)
        #expect(resolution == ListeningLocaleResolution(chosenLocaleIdentifierToUse: "fr-FR", unavailableSavedLocaleIdentifier: nil))
    }

    // The framework has spelled identifiers with both separators; the list's spelling is what's used.
    @Test func savedLocaleMatchesAcrossSeparatorSpellings() {
        let resolution = ListeningLocaleResolution.resolve(savedLocaleIdentifier: "fr_FR", onDeviceLocaleIdentifiers: Self.onDeviceLocaleIdentifiers)
        #expect(resolution.chosenLocaleIdentifierToUse == "fr-FR")
    }

    @Test func removedSavedLocaleFallsBackToTheSystemLanguageAndNamesIt() {
        let resolution = ListeningLocaleResolution.resolve(savedLocaleIdentifier: "de-DE", onDeviceLocaleIdentifiers: Self.onDeviceLocaleIdentifiers)
        #expect(resolution == ListeningLocaleResolution(chosenLocaleIdentifierToUse: nil, unavailableSavedLocaleIdentifier: "de-DE"))
        #expect(resolution.isUsingSystemLanguage)
    }

    // Another region of the same language is a different recognizer model, so it isn't a match.
    @Test func doesNotMatchAnotherRegionOfTheSameLanguage() {
        let resolution = ListeningLocaleResolution.resolve(savedLocaleIdentifier: "fr-CA", onDeviceLocaleIdentifiers: Self.onDeviceLocaleIdentifiers)
        #expect(resolution.chosenLocaleIdentifierToUse == nil)
        #expect(resolution.unavailableSavedLocaleIdentifier == "fr-CA")
    }
}
