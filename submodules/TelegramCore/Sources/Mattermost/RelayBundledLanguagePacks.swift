import Foundation
import Postbox
import SwiftSignalKit

// MATTERMOST: Telegram's language packs, fed from the app bundle instead of Telegram's servers (docs/relay-ru-locale.md).
//
// Telegram-iOS lists its languages with `langpack.getLanguages` (Settings ▸ Language) and applies one with
// `langpack.getLangPack`: the pack goes into the accountManager's shared `LocalizationSettings`, and every screen
// rebuilds its `PresentationStrings` from that entry live. Relay never talks to Telegram, so it bundles the packs
// (`<lang>.lproj/Localizable.strings`: Telegram's official pack merged with Relay's own strings at build time,
// Telegram/BUILD `RelayLocalizableStrings_<lang>`) and answers the same two steps from them:
//
// - the language list is the bundled languages (`_internal_synchronizedLocalizationListState`);
// - applying a language writes the same `LocalizationSettings` entry Telegram writes after a download, with the
//   language code and its native name. Its entries stay empty: the strings are read from the bundle when the
//   presentation data is built (`relayPresentationStrings`, TelegramPresentationData), so a language picked once
//   follows the strings of every later build, as a downloaded pack follows `langpack.getDifference`.
//
// With no language picked, the app shows the bundled language the system prefers for it (iOS Settings ▸ Relay ▸
// Language, else the device's languages), English otherwise (`defaultPresentationStrings`).
public enum RelayBundledLanguagePacks {
    /// The languages Relay names in the list, English and native, as `langpack.getLanguages` would.
    private static let names: [String: (title: String, localizedTitle: String)] = [
        "en": ("English", "English"),
        "ru": ("Russian", "Русский"),
    ]

    /// The bundled localizations with strings of their own, "en" first. Upstream's other `.lproj` folders hold empty
    /// files: they only let iOS show its own UI (pickers, share sheets) in the user's language.
    public static func languageCodes(in bundle: Bundle) -> [String] {
        var result = ["en"]
        for localization in bundle.localizations.sorted() where localization != "en" && localization != "Base" && !localization.hasPrefix("en-") {
            guard let path = bundle.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: localization) else {
                continue
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue ?? 0
            if size > 0 {
                result.append(localization)
            }
        }
        return result
    }

    /// The app's bundled languages (the list and the apply step run in the app, whose main bundle holds them).
    public static let languageCodes: [String] = RelayBundledLanguagePacks.languageCodes(in: Bundle.main)

    /// Relay has languages to choose from: the Language row and screen are shown.
    public static var hasChoice: Bool {
        return MattermostBackend.isEnabled && self.languageCodes.count > 1
    }

    /// The language's name in English ("Russian").
    public static func title(languageCode: String) -> String {
        if let names = self.names[languageCode] {
            return names.title
        }
        return Locale(identifier: "en").localizedString(forLanguageCode: languageCode) ?? languageCode
    }

    /// The language's own name ("Русский"), as Telegram's list and the Settings row show it.
    public static func localizedTitle(languageCode: String) -> String {
        if let names = self.names[languageCode] {
            return names.localizedTitle
        }
        let name = Locale(identifier: languageCode).localizedString(forLanguageCode: languageCode) ?? languageCode
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// The list entries, as `langpack.getLanguages` returns them (official, no base language).
    public static var infos: [LocalizationInfo] {
        return self.languageCodes.map { code in
            return LocalizationInfo(languageCode: code, baseLanguageCode: nil, customPluralizationCode: nil, title: self.title(languageCode: code), localizedTitle: self.localizedTitle(languageCode: code), isOfficial: true, totalStringCount: 0, translatedStringCount: 0, platformUrl: "")
        }
    }
}

/// Settings ▸ Language's list in Relay: the bundled languages (Telegram: `langpack.getLanguages`).
func _internal_relaySynchronizedBundledLocalizationListState(postbox: Postbox) -> Signal<Never, NoError> {
    let infos = RelayBundledLanguagePacks.infos
    return postbox.transaction { transaction -> Void in
        updateLocalizationListStateInteractively(transaction: transaction, { current in
            var current = current
            current.availableOfficialLocalizations = infos
            // Saved (downloaded) packs other than the bundled ones cannot exist in Relay.
            current.availableSavedLocalizations = current.availableSavedLocalizations.filter { info in infos.contains(where: { $0.languageCode == info.languageCode }) }
            return current
        })
    }
    |> ignoreValues
}

/// Applies a bundled language (Telegram: `downloadAndApplyLocalization`): the same `LocalizationSettings` entry,
/// so every screen switches live. A language that is not bundled fails, like a pack the server does not have.
func _internal_relayApplyBundledLocalization(accountManager: AccountManager<TelegramAccountManagerTypes>, languageCode: String) -> Signal<Void, DownloadAndApplyLocalizationError> {
    guard RelayBundledLanguagePacks.languageCodes.contains(languageCode) else {
        return .fail(.generic)
    }
    let localizedName = RelayBundledLanguagePacks.localizedTitle(languageCode: languageCode)
    return accountManager.transaction { transaction -> Void in
        transaction.updateSharedData(SharedDataKeys.localizationSettings, { _ in
            return PreferencesEntry(LocalizationSettings(primaryComponent: LocalizationComponent(languageCode: languageCode, localizedName: localizedName, localization: Localization(version: 0, entries: []), customPluralizationCode: nil), secondaryComponent: nil))
        })
    }
    |> castError(DownloadAndApplyLocalizationError.self)
}
