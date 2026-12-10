import Foundation

/// Which language push-to-talk listens in, given what the user saved in
/// Settings › Voice and the languages this Mac can recognise on-device right now.
/// The app reads the on-device list from the Speech framework (it owns those
/// calls); this only decides. Recomputed whenever either input changes.
///
/// Nothing saved means "System default": the app then asks the Speech framework
/// for a recognizer for the system locale, because the framework maps a locale
/// it doesn't list exactly (such as `en_US_POSIX`) onto one it does, and a
/// matcher here would disagree with it.
public struct ListeningLocaleResolution: Equatable, Sendable {
    /// The saved locale's identifier, as the on-device list spells it, while it
    /// can be recognised on-device. Nil means listen in the system language.
    public let chosenLocaleIdentifierToUse: String?
    /// The saved identifier while it isn't on-device any more (the user removed
    /// that Dictation language), so the row can say why the system language is
    /// used instead. Nil otherwise.
    public let unavailableSavedLocaleIdentifier: String?

    public init(chosenLocaleIdentifierToUse: String?, unavailableSavedLocaleIdentifier: String?) {
        self.chosenLocaleIdentifierToUse = chosenLocaleIdentifierToUse
        self.unavailableSavedLocaleIdentifier = unavailableSavedLocaleIdentifier
    }

    public var isUsingSystemLanguage: Bool {
        chosenLocaleIdentifierToUse == nil
    }

    /// The saved locale while it is on-device, otherwise the system language.
    /// Identifiers are compared in their BCP 47 form, so a saved `fr_FR`
    /// matches a listed `fr-FR` (the framework has spelled them both ways).
    /// - Parameters:
    ///   - savedLocaleIdentifier: what the user picked, or nil for "System default".
    ///   - onDeviceLocaleIdentifiers: the locales `SFSpeechRecognizer` can
    ///     recognise without a server on this Mac right now.
    public static func resolve(
        savedLocaleIdentifier: String?,
        onDeviceLocaleIdentifiers: [String]
    ) -> ListeningLocaleResolution {
        guard let savedLocaleIdentifier else {
            return ListeningLocaleResolution(chosenLocaleIdentifierToUse: nil, unavailableSavedLocaleIdentifier: nil)
        }

        let savedLocaleBCP47Identifier = bcp47Identifier(of: savedLocaleIdentifier)
        if let matchingOnDeviceLocaleIdentifier = onDeviceLocaleIdentifiers.first(where: { bcp47Identifier(of: $0) == savedLocaleBCP47Identifier }) {
            return ListeningLocaleResolution(
                chosenLocaleIdentifierToUse: matchingOnDeviceLocaleIdentifier,
                unavailableSavedLocaleIdentifier: nil
            )
        }

        return ListeningLocaleResolution(
            chosenLocaleIdentifierToUse: nil,
            unavailableSavedLocaleIdentifier: savedLocaleIdentifier
        )
    }

    private static func bcp47Identifier(of localeIdentifier: String) -> String {
        Locale(identifier: localeIdentifier).identifier(.bcp47)
    }
}
