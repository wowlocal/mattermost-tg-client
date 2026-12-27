# Russian interface: Relay speaks Russian like Telegram does (spec, 2026-12-15)

Tier: **T2** (a new surface, Settings ▸ Language, and every screen's language). Areas: `settings`, `chat`, `hub`,
`browser` (tools/relay_qa/areas.json). Branches: `relay/ru-locale` (iOS, from `relay/agent-browser` cc7d7a7cc3),
`relay-ru-locale` (Android, from `relay-agent-browser` dd41a20c7). Lead: Opus agent (ru-locale). Plan reviewer: one Opus
review (owner: Opus only).

## The ask

Owner's standard (`~/relay-builds/qa/TELEGRAM-PARITY.md`): «the app must feel perfectly like Telegram». Real Telegram
on a Russian iPhone is Russian. Relay stayed English (pipeline CHAT-001): Telegram downloads its languages from its
own servers (`langpack.getLangPack`), Relay talks to Mattermost and never gets them, and since the QA round Relay's own
words follow Telegram's language too, so the whole app was English while every chat is Russian.

## Where the Russian comes from

Telegram's official Russian packs, exported from Telegram's public translations platform (the same strings
`langpack.getLangPack` returns; normally downloadable by anyone):

| Platform | URL | File served | Entries | Kept |
|---|---|---|---|---|
| iOS | `https://translations.telegram.org/ru/ios/export` | `ios_ru_v23491797.strings` (sha256 `abe4c50d…a7da`) | 15,393 | 13,971 (12,899 of this build's 13,256 English keys; 357 fall back to English) |
| Android | `https://translations.telegram.org/ru/android/export` | `android_ru_v62887719.xml` (sha256 `cd3208cf…e4a8`) | 15,857 | see `docs/relay/LOCALIZATION.md` (Android) |

The iOS import (`build-system/GenerateStrings/ImportTelegramLangPack.py`) keeps the keys this build has in English
(a plural form needs only its family) and drops values whose format arguments English does not have (7 push texts
and one business-links plural): 1,281 keys are newer than the fork, 11 dropped for arguments. Relay's own texts and
Relay's rewording of Telegram's (86 overrides, «Telegram» → «Relay», cloud → server) are translated in
`Telegram/Telegram-iOS/ru.lproj/Relay.strings` (510 keys, plural forms `_1/_3_10/_many/_any`), merged over the pack
and checked against English at build time (`RelayLocalizableStrings_ru`, MergeStrings.py). The licence question raised
in docs/design/localization.md (4C) stands as written there; the owner asked for the public export.

To refresh: download the export, run the import with `--pack <file>`, build (MergeStrings reports any new override
Relay.strings must translate).

## How Telegram's localization is fed now (iOS)

Telegram-iOS: `langpack.getLanguages` fills `LocalizationListState` (Settings ▸ Language), `downloadAndApplyLocalization`
writes the pack into the accountManager's shared `LocalizationSettings`, and `updatedPresentationData` rebuilds
`PresentationStrings` from it, so every screen switches live. Relay answers the same steps from the bundle:

- **List**: `_internal_synchronizedLocalizationListState` → `RelayBundledLanguagePacks.infos` (English, Русский), as
  official languages (TelegramCore `Mattermost/RelayBundledLanguagePacks.swift`).
- **Apply**: `_internal_downloadAndApplyLocalization` → `_internal_relayApplyBundledLocalization`: the same
  `LocalizationSettings` entry (code, native name), without the strings.
- **Strings**: `relayPresentationStrings(localizationSettings:)` (TelegramPresentationData
  `RelayBundledLocalization.swift`) reads a picked bundled language from `<lang>.lproj/Localizable.strings`, so a
  choice made once follows every later build's strings. English stays the stored, empty pack (every key from the
  bundle's English).
- **Default** (nothing picked): `defaultPresentationStrings` is the bundled language the system prefers for the app
  (iOS Settings ▸ Relay ▸ Language, else the device's languages) — Russian on a Russian iPhone, English otherwise
  (unchanged mechanism from 4C, now with a real `ru` pack).
- **Settings ▸ Language** row is shown when more than English is bundled (`MattermostFeatures.languagePacks`); the
  list ticks the system-chosen language while nothing is picked; Telegram's translation section stays hidden
  (`MattermostFeatures.translation`).
- **Plurals**: `PresentationStrings` picks Russian rules from the language code (NumberPluralizationForm `ru`:
  one/few/many → `_1`/`_3_10`/`_many`); a missing form falls back to English's.
- **Relay's own words** (AgentStrings, RelayAppsStrings, bot topics, the progress block) follow
  `strings.baseLanguageCode` through `RelayInterfaceLanguage` (rc-1; pipeline CHAT-001/H7), so they switch with
  Telegram's.

- **Permission prompts**: `ru.lproj/InfoPlist.strings` with Relay's Russian (iOS picks it by the system language for
  the app, as for any app).
- **Service messages** (rc-1 line, `relay/ru-locale-rc1`): MattermostSync stores a system post's text when it syncs
  it, so it is worded in the interface language at that moment (`ServiceAction.interfaceIsRussian`, set with
  Telegram's language at launch and on every switch). A message keeps the language it was stored in.

Not covered: push notification bodies are written by the server; the notification service extension's two fallback
words and the notification «Mark as Read» action follow the system language; service messages already stored before a
language switch keep their language (wording them at display time needs the action stored, a follow-up).

## Design source

No mockups: every state follows the same Telegram screen in Russian (Telegram for iOS with the Russian pack).

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| Settings ▸ Язык row | Telegram's Settings row | `PeerInfoScreenDisclosureItem` (Telegram's) | label «Русский», icon, position under Power Saving |
| Language list | Telegram's Language screen | `LocalizationListController` (Telegram's) | rows, check, activity while applying, search |
| Every other screen | the same Telegram screen with the ru pack | Telegram's | Telegram's Russian wording |

## Acceptance flows

**RU-F1.** Fresh install on an iPhone whose language is Russian → the login screen reads «Подключиться»; after login the
chat list reads «Чаты», the tab bar «Чаты / … / Настройки» → still true: no English word in Telegram's chrome; relaunch
keeps Russian.

**RU-F2.** Settings → the «Язык» row shows «Русский» → tap it → «Язык» lists English and Русский, Русский ticked →
tap English → the screen turns English at once («Language», the tab bar «Settings») → still true: exactly one row
ticked; Back shows Settings in English; relaunch stays English though the iPhone is Russian.

**RU-F3.** From English, Settings → Language → Русский → Russian at once → still true: one tick; relaunch Russian.

**RU-F4.** Fresh install on an English iPhone → English; Settings → Language ticks English.

**RU-F5.** Russian: the chat list, a chat (composer «Сообщение», message menu «Ответить/Копировать/…»), Settings, the
browser (start page, address bar, tab overview), the Hub, Apps, the drawer, agent progress and confirmations all
read Russian; Relay's words switch with RU-F2/F3.

**RU-F6.** Plurals: a channel profile reads «N участников»/«участника» per Russian rules; threads «2 ответа», «5 ответов».

**RU-F7.** Nothing truncated or overlapping in Russian: navigation titles, buttons, the tab bar, context menus, the
Language list (iPhone 17 Pro and iPhone 17e, AX-XL).

**RU-F8.** Opening Language and going Back without a tap changes nothing.

Edge cases: RU/EN both ways; Dynamic Type AX-XL in RU; light/dark (no change expected); small iPhone.

## Things this could break

Every screen's text (all areas re-run in RU); the login screen (`MattermostUI`); the share extension (reads the
bundled file); the pseudo-language `en-XA` (debug); Settings search (Language entries).

## Testability

Telegram's Language list rows have no identifiers (Telegram's `LocalizationListItem`); scenarios tap by the visible
language name. Debug remote: none needed.

### Not tapped, because

None new: the feature adds no Relay control.

## Design

Files: `build-system/GenerateStrings/ImportTelegramLangPack.py` (new), `MergeStrings.py` (plural forms take their
family's arguments: Russian `_1` also reads 21), `Telegram/Telegram-iOS/ru.lproj/{Localizable,Relay}.strings` (new),
TelegramCore `Mattermost/RelayBundledLanguagePacks.swift` (new) + one hook each in `Localizations.swift` and
`LocalizationListState.swift`, `MattermostFeatures.languagePacks`, TelegramPresentationData
`RelayBundledLocalization.swift` + one hook at each of the two `LocalizationSettings` reads in `PresentationData.swift`,
SettingsUI `LocalizationListControllerNode.swift` (active language, translation section).

## Tests

- Build-time: MergeStrings checks the ru merge against English (keys, arguments, overrides).
- Scenarios: `tools/relay_qa/scenarios/locale/` (RU-F1…F8) on the Mojo simulator.

## Review and decisions

One independent Opus review (read-only, 2026-12-15) of both branches. No blockers. Fixed:

- Russian pack strings that name Telegram where Relay's English does not (45; the importer now lists them): the six on
  screens Relay keeps are overridden in `ru.lproj/Relay.strings` («Открыть в приложении», the browser exceptions,
  storage, call invitation).
- A picked language this build does not bundle falls back to the default instead of an empty pack; nothing picked now
  gets the date format's grouping separator like a picked pack («12 345»); upstream's `PresentationStrings(...)` lines
  are untouched again (the hook is an `if` before them).
- One list of bundled languages (TelegramCore), plus en-XA in debug; Settings search ticks the system-chosen language.
- Permission prompts in Russian (`ru.lproj/InfoPlist.strings`).
- Wording: «Непрочитанных: %@», the @all/@here confirmation without number agreement, «СБРОСИТЬ», push settings rows
  as nouns, «активность: %@», «исключён(а)», «Воспроизвести».
- rc-1 line: Relay's words take Telegram's language at launch, before any sync (service messages could otherwise be
  stored in the device's language); the code-approval card follows the interface language, not the bot's text; the Apps
  empty state switches live; widgets keep the system region.

Left: service messages stored before a switch keep their language (display-time wording is a follow-up); «Вы»/«вы»
mix inside Telegram's own pack; the notification «Mark as Read» action follows the system language (upstream).
