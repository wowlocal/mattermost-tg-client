import Foundation
import AppBundle
import TelegramCore
import SwiftSignalKit
import PresentationStrings

// MATTERMOST: bundled translations (docs/design/localization.md). Telegram's languages other than English were
// language packs from Telegram's servers (`LocalizationSettings`), which Relay never reaches. Relay ships its
// translations in the app instead: `<lang>.lproj/Localizable.strings`, merged at build time from
// `Telegram-iOS/<lang>.lproj/Relay.strings` and an optional full translation of upstream's strings
// (Telegram/BUILD `RelayLocalizableStrings_<lang>`). The app uses the one the system prefers for it: the per-app
// language in iOS Settings → Relay → Language, else the device's languages. A key the translation lacks falls back
// to English (`getSingle` in the generated PresentationStrings). Debug builds also bundle the `en-XA`
// pseudo-language (launch with `-AppleLanguages "(en-XA)"`).
public enum RelayBundledLocalization {
    /// The bundled localizations with strings of their own ("en" first). upstream's other `.lproj` folders hold
    /// empty files: they only let iOS show its own UI (pickers, share sheets) in the user's language.
    public static let available: [String] = {
        let bundle = getAppBundle()
        var result = RelayBundledLanguagePacks.languageCodes(in: bundle)
        // Debug builds: the en-XA pseudo-language (`-AppleLanguages "(en-XA)"`), not offered in Settings ▸ Language.
        if bundle.localizations.contains("en-XA") {
            result.append("en-XA")
        }
        return result
    }()

    /// The localization the app shows: the user's preferred one among `available` ("en" when none matches).
    public static let current: String = {
        return Bundle.preferredLocalizations(from: RelayBundledLocalization.available, forPreferences: nil).first ?? "en"
    }()
}

/// The strings of the bundled translation the user prefers, or nil for English (upstream's
/// `defaultPresentationStrings`). Only for the Mattermost backend: Telegram's own builds keep their server packs.
func relayBundledPresentationStrings() -> PresentationStrings? {
    guard MattermostBackend.isEnabled else {
        return nil
    }
    return relayBundledStrings(languageCode: RelayBundledLocalization.current, groupingSeparator: "")
}

/// Relay's strings when they come from the bundle (nil: upstream's path, `PresentationData.swift`):
/// - nothing picked: the bundled translation the system prefers (`defaultPresentationStrings`'s language) with the
///   date format's grouping separator, as a picked or downloaded pack has it (nil for English: the default);
/// - a language picked in Settings ▸ Language (`LocalizationSettings`) that is one of Relay's bundled translations: read
///   from the bundle, because Relay stores the choice without the pack (RelayBundledLanguagePacks.swift, TelegramCore);
/// - a picked language this build does not bundle (an older or newer build wrote it): the default, never an empty pack
///   (which would show Telegram's English with Relay's words in that language).
/// English picked is upstream's stored empty pack: every key from the bundle's English.
func relayPresentationStrings(localizationSettings: LocalizationSettings?, groupingSeparator: String) -> PresentationStrings? {
    guard MattermostBackend.isEnabled else {
        return nil
    }
    guard let localizationSettings else {
        return relayBundledStrings(languageCode: RelayBundledLocalization.current, groupingSeparator: groupingSeparator)
    }
    guard localizationSettings.secondaryComponent == nil, localizationSettings.primaryComponent.localization.entries.isEmpty else {
        return nil
    }
    let code = localizationSettings.primaryComponent.languageCode
    if code == "en" {
        return nil
    }
    return relayBundledStrings(languageCode: code, groupingSeparator: groupingSeparator) ?? defaultPresentationStrings
}

private let relayBundledDictionaries = Atomic<[String: [String: String]]>(value: [:])

private func relayBundledStrings(languageCode code: String, groupingSeparator: String) -> PresentationStrings? {
    guard code != "en", RelayBundledLocalization.available.contains(code) else {
        return nil
    }
    var dict = relayBundledDictionaries.with { $0[code] }
    if dict == nil {
        guard let path = getAppBundle().path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: code), let value = NSDictionary(contentsOf: URL(fileURLWithPath: path)) as? [String: String], !value.isEmpty else {
            return nil
        }
        let _ = relayBundledDictionaries.modify { current in
            var current = current
            current[code] = value
            return current
        }
        dict = value
    }
    guard let dict else {
        return nil
    }
    let localizedName = RelayBundledLanguagePacks.localizedTitle(languageCode: code)
    return PresentationStrings(primaryComponent: PresentationStrings.Component(languageCode: code, localizedName: localizedName, pluralizationRulesCode: nil, dict: dict), secondaryComponent: nil, groupingSeparator: groupingSeparator)
}
