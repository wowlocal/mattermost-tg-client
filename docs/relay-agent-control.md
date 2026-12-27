# Agent control: the agent changes Relay's settings, takes the person around the app, and is reachable from every screen (spec, 2026-12-15)

Tier: **T2 new surface** (docs/relay-pipeline.md). Area(s): `agent-control` (new in tools/relay_qa/areas.json), and
`settings`, `chat`, `browser` for what it touches. Branch: `relay/agent-control` (iOS, from `relay/rc-1`) and
`relay-agent-control` (Android, from `relay-rc-1`). Lead: agent-control lead (Opus). Plan reviewer: Fable (high).
Server plugin `org.relaychat.browser` **0.19.0** (on the 0.18.0 line mmdev runs: home widgets and the hand-over
language kept). Hermes `relay_browser` **0.28.0** (skill 0.11.0).

## The ask

The owner, verbatim: «I want all of relay app setting to be controllable by an agent. agent should also be able to
navigate me (between threads and other screens) i want an agent (current dialog?) to be accessible from any screen of
the app».

Three things for the person: (a) «включи тёмную тему» changes the theme the way Settings would, live, with Undo;
(b) «открой тред про релиз» / «перейди в настройки прокси» takes them there; (c) the agent's conversation is one
gesture away on every screen, and knows which screen they asked from («что это за настройка?»).

Standards: Telegram parity (`~/relay-builds/qa/TELEGRAM-PARITY.md`), no obvious bugs, no security friction (no
permission prompts or security models; Telegram's own confirmation stays for the irreversible: sign out, clear cache,
reset, terminate sessions, delete).

## Design source

- UX research (Mobbin, v2 final, 2026-12-15): `~/relay-builds/agent-control/ux-research.md`, gallery
  `~/prototypes/relay-agent-control-research/` (65 references). Its recommendation is adopted and cited by section:
  **[R1]** entry points, **[R2]** the sheet, **[R3]** settings changes, **[R4]** navigation, **[R5]** background and
  coexistence. Where this spec differs, the line says why.
- The three «agent anywhere» options rendered over the chat list, a chat and Settings:
  `~/relay-builds/agent-control/options/{A,B,C}-{chats,chat,settings}.png` (and Android `android-*.png`).
- Every other state has no mockup and follows the Telegram screen named in «Telegram reference».

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| Change toast «Виталик: Тема → Ночная · Отменить» (sheet not in front) | «Auto-Delete timer set…», «Chat muted · Undo» | `UndoOverlayController` with `.peers(context:peers:[bot],title:text:customUndoText:)` (bot avatar), presented in the visible screen's own context (`.current`, as Telegram's «Copied» toast; rc-2 UX AGEN-001/002) | position above the tab bar / input panel / minimized bar, 5 s, slide in/out, Undo on the right, haptic on Undo; tap on the text opens the setting (`.info`) |
| Change card in the agent's dialog «✓ Оформление › Ночной режим: ~~Выкл~~ → Вкл [Показать] [Отменить]» | a bot message with an inline keyboard | the plugin's card post in the conversation's topic (`props.relay_change`), drawn as a normal bot bubble with Telegram's inline keyboard buttons (`ChatMessageActionButtonsNode`) | bubble and buttons exactly as a bot's inline keyboard; after Undo the row is struck through with «Отменено» |
| «Вернуться» after an agent jump | Telegram's UndoOverlay with an action («… · Undo») | `UndoOverlayController` `.peers(... customUndoText: «Вернуться»)` | 5 s, same place as the change toast |
| Setting row highlighted after «show me» | Settings search result opening its row | `ItemListNodeState(ensureVisibleItemTag:)` + `ItemListItemNode.displayHighlight()` (`themeSettingsController(focusOnItemTag:)` pattern) | scroll so the row is visible, then the same flash as a search hit |
| Irreversible action asked by the agent | the action's own confirm (Log Out, Clear Cache, Terminate All, Reset) | the existing `textAlertController` / `ActionSheetController` of that screen, called from the same function | identical text, destructive red, Cancel bold |
| Navigation banner «Виталик: открыть тред «Релиз»?» | Telegram's in-app message banner (`ChatMessageNotificationItem`), the call banner (`ChatCallNotificationItem`) | a `NotificationItem` (`RelayAgentNavigateNotificationItem`) in the app's `NotificationContainerController` | top banner, bot avatar + name, one line, swipe up to dismiss, tap to go, 5 s |
| A message opened by the agent | a reply quote tap / search hit | `ChatControllerSubject.message(id:highlight:)` | scroll to it and flash it |
| The agent's sheet (option A) | Telegram's mini-app sheet (✕ left, title + subtitle, ⋯ right), minimized to its bar on every screen | `AttachmentController` hosting the bot DM's `ChatControllerImpl` (latest topic) through `RelayAgentSheetContent: AttachmentContainable`; minimized into `MinimizedContainer` like a mini app (`minimizedIcon` = the bot's avatar, `minimizedProgress` = the agent's progress) | opens at ~55–60 % (the screen stays visible above), drag or keyboard → full; swipe down minimizes to the bottom bar «Виталик», tap expands, ✕ closes; ⋯: «Открыть чат», «Новая тема», «Очистить контекст» |
| Root entry: the floating otter (rc-4: the only agent entry; its menu has «Сказать голосом»). The round slot left of the floating tab bar is no longer the agent's: it is the person's browser (`relay-browser-entry-tabbar`, docs/relay-browser-tabs-spec.md TABS-F9), whose long-press menu has «Показать выдру» while the otter is hidden | the fork's own detached Apps circle right of the tab bar (`relay-tabbar-accessory`) | the same accessory node, mirrored, with Telegram's browser glyph | with the otter hidden the agent is reached through its chat, Settings, and «Показать выдру» |
| «Спросить Виталика» in a message's long-press menu | the message context menu | `ContextController` item (as «Reply») | icon + title like the other items; opens the sheet with that message as context |
| Context strip in the sheet «Контекст · Настройки › Уведомления ✕» | the reply panel above the composer | the reply accessory's look (`ReplyAccessoryPanelNode`), ✕ removes it | blue bar, title «Контекст», subtitle breadcrumb, ✕ hit area 44 pt |
| Option B strip | the in-call status bar | `RelayAgentStatusBarNode` (rc-1) in a quiet «idle» colour | as rc-1's strip |

## Decisions in one place

(After Fable's plan review; the review and what changed: «Review and decisions» at the end.)

1. **One channel.** The browser's command channel carries five new actions (`ui_settings_list`, `ui_settings_get`,
   `ui_settings_set`, `ui_navigate`, `ui_screen`) gated by one device feature `app_control`. It already has per-command
   records, the ack-time feature check (an older Relay → `unsupported`), offline → `client_unavailable`, cancel on
   /stop. A sibling channel would copy all of it (rejected). What differs lives in
   `infra/relay-browser/server/agentcontrol.go`: no task/page, no Live Activity, and an answer is not proof of use.
2. **The device the person asked from.** Every post Relay sends to a bot carries its device id
   (`props.relay_context.device`); Hermes passes it as `origin_device`, and the plugin gives that device the command
   first (the others wait `preferWait`), then today's preferred-device rule; the page-holder rule is skipped for
   `ui_*`. A device claims `ui_*` only while Relay is **active** (not background, not inactive: an unfocused Mac
   window or the app switcher never claims). Relay closed everywhere → `client_unavailable`.
3. **Only in the person's DM with that bot** (server check). Any bot in its DM may control; no prompts. Asked in a
   channel, the bot gets `forbidden` with guidance to answer in words or move to the DM.
4. **One registry, three tools.** `relay_settings_list / _get / _set` over a typed registry on the device. Entries
   carry `enabled` / `blocked_by` (a row Telegram disables, e.g. Night Mode under auto-night), `platforms`, and per-chat
   settings take a top-level `chat`. Ordered settings accept `larger` / `smaller`.
5. **Same code path as the UI**, including what the row does around the write (the theme crossfade is presented by the
   executor exactly as the Appearance screen does).
6. **Confirmation** [R3]: an `UndoOverlay` toast «Виталик: Ночной режим → Вкл · Отменить» whenever the person
   is not looking at the agent's conversation; **one toast per turn** (a second change within the toast's life updates
   it: «Виталик · изменено настроек: 2 · Отменить»), and Undo wins over «Вернуться». **Change cards** in the dialog are
   attached to the bot's own next reply (`props.relay_change` added by the plugin's `MessageWillBePosted` hook — never
   a separate post: no extra unread, push or banner), drawn with Telegram's inline buttons [Показать] [Отменить];
   phase 2b (after the toast path is solid).
7. **Destructive = the person taps Telegram's own confirm** [R3]: log out, clear cache, reset notifications, reset
   auto-download, terminate sessions, clear cookies, and the passcode: the agent's set answers `needs_person`, opens
   the screen with the row flashing, and the person's tap brings Telegram's own alert. Nothing destructive runs
   headless (a logout would end the session before the result is delivered).
8. **Navigation** [R4]: when the person asked, jump at once — **push on the current stack** as Telegram's deep links
   do (swipe back returns), a message with Telegram's jump highlight, a settings row flashing; the sheet minimizes
   first. The agent's own idea is never a command: `relay_navigate link_only` gives a `relay://go` link for an
   «Открыть» link in the reply. **Never yank**: typing in another composer (text changed in the last 8 s), recording,
   a call (or the debug fake call), the media viewer, an alert/context menu/drawer/Hub panel, or the person left the
   screen they asked from since asking (`origin_post`) → Telegram's in-app banner «Виталик: открыть тред «Релиз»» to
   tap instead. The conversation the request came from is never «busy». «Вернуться» (a 5 s toast) only after a jump
   that switched tabs; it reopens the conversation they asked from. No `to: back`.
9. **Agent anywhere: option A only** [R1, R2]: the agent's sheet on Telegram's attachment sheet, minimized into
   Telegram's **unmodified** minimized bar («Виталик»), which is restored at launch if it was minimized at exit. No
   B/C switch in v1 (each would add untested states); B's strip is the fallback if the sheet spike fails.
10. **One state indicator** [R5]: rc-1's strip keeps showing work and «Нужны вы» exactly as the owner chose; the
    minimized bar is the conversation, not a status (Telegram's bar has no subtitle or colour state, and with a
    minimized browser tab it becomes «X и ещё N»). So the top shows state, the bottom the conversation; never two
    agent states at once.
11. **Timed mute that ends** — a standalone fix (its own commit, cherry-pickable onto rc-1): the local mute keeps its
    `until` at both sync sites, the device registers the end with the plugin (`PUT /v2/mute-until`), the plugin's sweep
    unmutes at that time (compare-and-delete per node, re-armed if the unmute fails).
12. **Versioning.** Device feature `app_control` (v1) in the ack; plugin 0.19.0; Hermes 0.28.0 maps `unsupported` to
    «update Relay» and a 0.18 server to «plugin too old».
13. **v1 scope.** In: registry + three tools, `ui_screen`, navigation + banner, toast, the sheet with the tab-bar agent
    button and «Спросить Виталика» in the message menu, the context strip, voice messages, the agent picker
    (`relay.agent.bot`). Deferred: change cards (2b), the attach-menu tab and the search row, long-press-to-record,
    empty-state suggestions, live voice as a call.

---

## (a) Settings control

### The registry

One entry per setting, the same JSON on both platforms (`RelaySettingsRegistry` iOS in `RelayAgentSessionRelay`,
`org.telegram.relay.agent.RelaySettingsRegistry` Android):

```json
{"id": "appearance.night_mode", "section": "appearance",
 "title": "Ночной режим", "path": "Настройки › Оформление › Ночной режим",
 "type": "bool" | "enum" | "int" | "string" | "action" | "page",
 "values": [{"value": "night", "title": "Ночная"}, ...],      // enum
 "range": {"min": 12, "max": 30},                            // int
 "value": true,                                              // current (absent for action/page)
 "scope": "device" | "account" | "server",
 "settable": true, "destructive": false, "per_chat": false,
 "screen": {"page": "appearance", "row": "appearance/night-mode"}}
```

- Titles in the app's language (Telegram's language setting, RU/EN); `list` also takes a `query` matched against the
  RU and EN titles, synonyms and ids (so «тёмная тема» finds `appearance.night_mode` in an English app).
- `screen.row` is the Settings search path (`SettingsSearchableItems` ids, `handleSettingsPathUrl`), so «show me»
  and `to: settings, setting: <id>` open the page and focus the row. Relay rows get new search ids.
- `set` → `{ok, id, title, value, previous, previous_title, toast: true|false}`; `unchanged: true` when it already
  had the value (no toast); `unknown_setting`, `bad_value` (with `values`), `blocked_by: <id>` (the row is disabled
  because of another setting), `needs_person` (destructive or the passcode: the row is opened and flashes).
- Ordered settings (text size, message corners, keep media, power saving) also take `larger` / `smaller`.
- A per-chat setting takes a top-level `chat` (`<channel id | ~name | @user>`) on get and set; the device resolves the
  chat among the person's chats (`ambiguous` with candidates, `not_found`).
- Each entry also says `enabled` (false when Telegram disables the row) and `platforms` (`ios`, `android`).

### Inventory (iOS rc-1; storage and the exact setter)

AM = accountManager shared data (per device); pbx = per-account Postbox preference; MM = Mattermost server. Status:
live unless marked. Full file:line evidence: the research notes under «Review and decisions».

| id | Title (EN / RU) | Type / values | Screen ▸ row | Storage | Setter the UI calls (same path) | Scope |
|---|---|---|---|---|---|---|
| `appearance.theme` | Color Theme / Цветовая тема | enum `day_classic` `day` `night` `night_tinted` (+ custom if set) | Оформление ▸ themes | AM `presentationThemeSettings` | `selectThemeImpl` path: `applyTheme` + `updatePresentationThemeSettingsInteractively` (ThemeSettingsController 1253–1328) | device |
| `appearance.night_mode` | Night Mode / Ночной режим | bool | Оформление ▸ `.autoNight` | AM `automaticThemeSwitchSetting.force` | TSC 590–596 | device |
| `appearance.auto_night` | Auto-Night / Ночная тема | enum `system` `off` `scheduled` `brightness` | ▸ Auto-Night | AM `automaticThemeSwitchSetting.trigger` | ThemeAutoNightSettingsController `updateSettings` | device |
| `appearance.text_size` | Text Size / Размер текста | enum `system` `xsmall` `small` `medium` `regular` `large` `xlarge` `xxlarge` | ▸ Text Size | AM `fontSize`/`listsFontSize`/`useSystemFont` | TextSizeSelectionController `apply` | device |
| `appearance.message_corners` | Message Corners / Углы блоков | int 8–16 step 2 | ▸ Bubble settings | AM `chatBubbleSettings` | BubbleSettingsController | device |
| `appearance.next_media_on_tap` | Show Next Media on Tap / Листать медиа по нажатию | bool | ▸ row | AM `mediaDisplaySettings` | TSC 624–627 | device |
| `appearance.send_with_cmd_enter` | Send with ⌘+Enter | bool (iPad) | ▸ row | AM `chatSettings` | TSC 620–623 | device |
| `notifications.push` | Push and Mentions / Push и упоминания | enum `all` `mention` `none` | Уведомления ▸ Mattermost | MM `notify_props.push` | `MattermostProfile.setNotificationPreferences` | server |
| `notifications.push_when` | Send when I am / Отправлять, когда я | enum `online` `away` `offline` | same | MM `push_status` | same | server |
| `notifications.thread_replies` | All Replies to Threads I Follow | bool | same | MM `push_threads` | same | server |
| `notifications.mention_first_name` | My First Name | bool | same | MM `first_name` | same | server |
| `notifications.mention_channel` | @channel, @all, @here | bool | same | MM `channel` | same | server |
| `notifications.keywords` | Keywords / Ключевые слова | string (comma list) | same | MM `mention_keys` | same | server |
| `notifications.in_app_sounds` / `_vibrate` / `_preview` | In-App Sounds / Vibrate / Preview | bool | Уведомления ▸ in-app | AM `inAppNotificationSettings` | `updateInAppNotificationSettingsInteractively` | device |
| `notifications.all_accounts` | All Accounts / Всех аккаунтов | bool (2+ accounts) | ▸ row | AM | same | device |
| `notifications.badge_messages` | Count Unread Messages | bool | ▸ row | AM `totalUnreadCountDisplayCategory` | NAS 781–786 | device |
| `notifications.reset` | Reset All Notifications | action, **destructive** | ▸ row | pbx | NAS 787–808 (its action sheet) | device |
| `chat.mute` | Mute / Выключить уведомления | per chat: `1h` `8h` `1d` `7d` `forever` `off` | chat profile ▸ Mute | pbx peer settings → MM channel `mark_unread` | `engine.peers.updatePeerMuteSetting(peerId:threadId:muteInterval:)` + `PUT /v2/mute-until` (decision 10) | server |
| `chat.notifications` | Notifications for this chat | per chat: `default` `all` `mention` `none` | chat ▸ Customize | MM channel `notify_props.push` | `MattermostProfile.setChannelNotificationPreferences` | server |
| `chat.pin` | Pin / Закрепить | per chat bool | chat list | MM Favorites | `toggleItemPinned` | server |
| `data.autodownload_cellular` / `_wifi` | Auto-Download (cellular / Wi-Fi) | bool | Данные ▸ Автозагрузка | AM `automaticMediaDownloadSettings` | `updateMediaDownloadSettingsInteractively` | device |
| `data.autodownload_reset` | Reset Auto-Download | action, **destructive** | ▸ row | AM | DAS 847–866 (action sheet) | device |
| `data.save_edited_photos` | Save Edited Photos | bool | ▸ row | AM | DAS 876–879 | device |
| `data.pause_music_on_recording` | Pause Music While Recording | bool | ▸ row | AM `mediaInputSettings` | DAS 880–883 | device |
| `data.raise_to_listen` | Raise to Listen | bool | ▸ row | AM `mediaInputSettings` | DAS 884–887 | device |
| `storage.keep_media` | Keep Media | enum `forever` `1m` `1w` `1d` | Данные ▸ Память | AM `CacheStorageSettings` | `updateCacheStorageSettingsInteractively` | device |
| `storage.max_cache` | Maximum Cache Size | enum `5gb` `16gb` `32gb` `unlimited` | ▸ Память | AM | same | device |
| `storage.clear_cache` | Clear Cache / Очистить кэш | action, **destructive** | ▸ Память | media cache | `requestClear` (its confirm) → `clearStorage` | device |
| `power.mode` | Power Saving / Энергосбережение | enum `off` `auto` `always` | Энергосбережение | AM `energyUsageSettings.activationThreshold` | `updateMediaDownloadSettingsInteractively` (ESS) | device |
| `power.autoplay_video` / `_gif`, `power.animated_stickers` / `_emoji`, `power.translucency`, `power.background_work` | the Power Saving options | bool (set, not toggle) | Энергосбережение ▸ row | AM | ESS's `updateMediaDownloadSettingsInteractively` | device |
| `language.app` | Language / Язык | enum `en` `ru` | Язык | AM `localizationSettings` | the bundled-pack path of `downloadAndApplyLocalization` | device |
| `privacy.open_links_in` | Open Links in / Браузер | enum `in_app` + installed browsers | Конфиденциальность ▸ Браузер | AM `WebBrowserSettings` | `updateWebBrowserSettingsInteractively` (local only: the remote half is dead) | device |
| `privacy.passcode` / `.auto_lock` / `.biometrics` | Passcode Lock | page, `settable: false` | ▸ Код-пароль | AM | — (needs the person's code) | device |
| `privacy.clear_cookies` | Clear Cookies | action, **destructive** | ▸ Браузер | WKWebsiteDataStore | WBS 446–508 (its confirm) | device |
| `account.status` | Status / Статус | enum `online` `away` `dnd` (no `offline`: the plugin refuses commands to an offline person) | Настройки ▸ Статус | MM status | `MattermostProfile.setStatus` | server |
| `account.dnd` | Do Not Disturb / Не беспокоить | enum `off` `30m` `1h` `2h` `tomorrow` | ▸ Статус | MM `dnd_end_time` | `setStatus(..., doNotDisturb:)` | server |
| `account.custom_status` | Custom Status / Свой статус | string `"<emoji> <text>"` + `clear_after`, or `""` to clear | ▸ Свой статус | MM | `setCustomStatus` / `clearCustomStatus` | server |
| `account.logout` | Log Out / Выйти | action, **destructive** | Изменить ▸ Выйти | — | `logoutFromAccount` through LogoutOptionsController's confirm | device+server |
| `devices.terminate_others` | Terminate All Other Sessions | action, **destructive** | Устройства | MM sessions | `revokeOtherDeviceSessions` (its action sheet) | server |
| `relay.cloud_browser` | Cloud Browser / Облачный браузер | bool (greyed when the server lacks it) | Облачный браузер | plugin `/v2/cloud/settings` | `RelayCloudBrowserController` `put` | server |
| `relay.cloud_browser.engine` | Engine / Движок | enum `auto` `standard` `reliable` | same | same | `selectTier` | server |
| `relay.agent_progress.summary` / `.cadence` / `.reasoning` / `.after_answer` / `.details` | Agent Progress / Ход работы агентов | enums `off` `rules` `llm`; `5` `10`; `hidden` `short` `full`; `collapse` `remove`; bool | Ход работы агентов | pbx `RelayAgentProgressPreferences` | `engine.preferences.update` (stamps `changedAt`) | account |
| `relay.status_strip` | Agent status strip / Строка агента | bool | **new row** in Ход работы агентов | UserDefaults `relay.agent.islandStatusBar` | `RelayAgentStatusBar` setter | device |
| `relay.live_activity` / `.lock_details` | Live Activity / Live Activity на экране блокировки | bool | **new rows** (same page) | UserDefaults `relay.liveActivity.*` | `RelayLiveActivityController` setters | device |
| `relay.hub.suggestions_on_top` | Hub suggestions on top | bool | **new row** | UserDefaults `relayRelevance.suggestionsOnTop.<acc>` | `RelayAppsRelevance` setter | device |
| `relay.agent.bot` | Agent / Агент | enum: the person's bot DMs (default: Виталик — the bot of the latest agent work, else the latest bot DM) | **new page** «Агент» (Ход работы агентов section) | UserDefaults `relay.agent.anywhere.bot.<acc>` | new | device |
| `relay.agent.model` | Agent Model / Модель агента | page (picked by the person there) | Ход работы агентов ▸ Агент ▸ Модель агента | the agent's Hermes | `relayAgentModelController` | server |
| `account.server` | Server | string, read-only | Настройки ▸ Сервер | session | — | — |

Pages (type `page`, navigation only): `settings` (root), `notifications`, `appearance`, `text_size`, `auto_night`,
`data`, `storage`, `power`, `language`, `privacy`, `passcode`, `devices`, `folders`, `cloud_browser`,
`agent_progress`, `agent`, `agent_model`, `status`, `custom_status`, `edit_profile`, `saved_posts`, `about`.

**Not in the registry, and why** (the person cannot change them in the UI either, or the change does nothing):
Stickers & Emoji, Chat Themes, Name Colour, app icons, Proxy, Calls data, Premium/Stars/Business/Wallet, Telegram's
privacy (last seen, phone, blocked, 2FA, delete account) — hidden in this fork. Dead on iOS (written only by a
Telegram API call that never answers here, or ignored by Mattermost pushes): the Telegram notification categories
(private/groups enabled, previews, sound), reactions notifications, names on lock-screen, per-chat sound, Show Folder
Tags (Premium-locked), browser exceptions, archive (reset by sync). **Folders** (create/edit/delete/reorder) are
content, not settings: `folders` is a page in v1. Home widgets are not in rc-1's client (rc-2).

### How a set runs (iOS)

`ui_settings_set` → `RelayAgentControl.set(id:value:)` on the main actor → the entry's `apply` closure, which calls
the same function as the row (the table) → reads the value back through the same signal the screen observes
(proof it applied) → `UndoOverlay` toast (`relay-agent-toast`), whose Undo calls `apply(previous)` (no second toast)
and whose text opens the row → result `{ok, value, previous}`. An open Settings screen updates by itself (they all
observe their storage). A destructive entry (and the passcode) never runs: it opens its screen with the row flashing and
answers `needs_person`; the person's tap brings Telegram's own confirm.

---

## (b) Navigation

### The route model (one for deep links and the agent)

`RelayRoute` (pure, `RelayBrowserKit/RelayRoute.swift`, unit-tested; Android `org.relaychat.agent.RelayRoute`):

| `to` | fields | opens |
|---|---|---|
| `chats` | `folder?` | the chat list (a folder) |
| `chat` | `channel` (id, `~name`, `@user`) or `query` | the chat (`navigateToChatController`; forum bot DM → its remembered topic) |
| `thread` | `post` (root post id) or `query` | the thread (`mattermostOpenThread` / bot topic `.replyThread`) |
| `message` | `post` | the post's chat or thread, scrolled to it and highlighted |
| `profile` | `user` | `makePeerInfoController` |
| `settings` | `page?`, `setting?` | Settings tab ▸ page (`handleSettingsPathUrl`), the setting's row highlighted |
| `hub` | — | the Hub (`RelayHubRelayHost.open`) |
| `apps` / `app` | `app` | the Apps tab / the app (`RelayAppsOpening.open`) |
| `browser` | `url` | the in-app browser as the person's own page (not an agent page) |
| `search` | `query` | Chats ▸ search with the query (`activateSearch(filter:query:)`) |
| `folder` | `folder` (id or title) | the chat list on that folder (`navigateToFolder`) |
| `agent` | — | the agent's sheet (option A) on the current dialog |
| `back` | — | where the last agent navigation started |

Deep link: `relay://go?to=<to>&<field>=<value>…` — parsed into the same `RelayRoute` and run by the same executor;
checked before `mattermostOpenLink` (a host named `go` never collides with a server link: servers are dotted hosts or
IPs). `relay://settings/<path>` keeps working (it is `to=settings`). Hermes's `relay_navigate link_only` prints these
links for replies.

`query` routes: the device matches the person's chats (titles) or threads (root text, followed threads and bot
topics, newest first): one clear match → open it; several → `ambiguous` + up to 5 candidates (title, id); none →
`not_found`.

### When it jumps, and when it asks [R4]

`RelayInterruption.busy(origin:)` (TelegramUI, main actor), never counting the conversation the request came from
(the bot DM or the agent's sheet, `origin_post`'s chat):

- typing: the text of another composer changed in the last 8 s (an old draft alone is not typing);
- recording a voice or video message; a call (`hasOngoingCall`, or the debug fake call);
- the media viewer, an alert, a context menu, the Apps drawer or the Hub panel in front (one walk with the floating
  otter's, `RelayScreenDescriptor.attentionHolder`: a chat row's or a message's long-press menu lives in the root's
  overlay containers, which the window's walk alone missed, rc-3 AGEN-019);
- the person left the screen they asked from since sending `origin_post` (another tab, chat or page), or Relay was
  in the background since.

Outcomes:

- The person asked (the tool's default), not busy → navigate: the target is **pushed on the current stack** as
  Telegram's deep links do (swipe back returns), the sheet minimizing first; a message gets the jump highlight, a
  settings row flashes; result `outcome: opened` + `screen`. A jump that switched tabs also shows the 5 s toast
  «Виталик: Уведомления · Вернуться», which reopens the conversation they asked from.
- Busy → Telegram's in-app banner «Виталик: открыть тред «Релиз»» (`relay-agent-nav-banner`), tap → navigate;
  result `outcome: banner`, `busy: typing|recording|call|media|modal|left`, plus the `relay://go` link so the bot can
  put it in its reply (the banner is gone after 5 s).
- The agent's own idea → no command: `link_only` returns the `relay://go` link for an «Открыть» link in the reply.
- Target gone (deleted thread, left channel, unknown post — checked with the server before answering) → `not_found`,
  nothing moves. An unknown settings page → `not_found` (the settings router reports it instead of returning
  silently).

`query` routes: chats match through the chat list's own search matcher (titles, morphology as the search does); a
thread query asks the server's post search and returns up to 5 candidates (title = root text, channel, post id) —
it opens only when there is exactly one result and its text contains the query; otherwise `ambiguous` with the
candidates (the bot asks or navigates by `post`).

### Back

Pushes stay on the current stack, so Telegram's own ‹ Back / swipe back returns. There is no `to: back`; the
«Вернуться» toast exists only for jumps that switched tabs.

### What the agent sees: `ui_screen`

```json
{"ok": true, "screen": {"kind": "chat" | "thread" | "chats" | "settings" | "profile" | "browser" | "app" | "hub" | "apps" | "activity" | "agent_sheet",
  "title": "Релиз 2.4", "channel": "<id>", "channel_name": "~release", "post": "<root id>", "team": "engineering",
  "page": "notifications", "row": "notifications.push", "folder": "Engineering", "query": "…", "url": "…", "app": "…"},
 "under": { …the screen under the agent's sheet… }, "typing": false, "in_call": false, "tab": "chats",
 "split": {"master": {…}, "detail": {…}}}
```

`RelayScreenDescriptor` walks: presented controllers → modal containers → the detail top (respecting
`fillingMaster` on iPad) → the selected tab, plus the Hub/drawer overlays; it publishes a value snapshot to a locked
cache that the post builder reads off the main thread.

---

## (c) The agent from any screen

### The options (rendered: `~/relay-builds/agent-control/options/`)

**A. The agent's sheet, minimized on every screen (Telegram's mini-app pattern)** — *recommended* [R1, R2, R5].
Entries [R1]: a **round agent button left of the floating tab bar** (the bot's avatar, mirroring the Apps circle on
the right; tap opens; rc-4: replaced by the floating otter as the only agent entry, the slot is now the person's browser
and the mic recording is the otter's «Сказать голосом»); «Спросить Виталика» in a **message's long-press menu**
(that message becomes the context); a **«Виталик» tab in the attach menu** (📎) of any chat; «Спросить Виталика:
"…"» as the **first row of chat search** when the query reads like a question or a command; the status strip's tap
while the agent works. The sheet opens at ~55–60 % over the current screen (which stays visible above) with the
current dialog in Telegram's chat UI and composer; drag or the keyboard takes it to full height. **Swiped down, it
minimizes into Telegram's minimized bar** at the bottom of every screen — exactly as a mini app or the browser does —
and the bar stays over chats, threads, Settings sub-pages, profiles, the browser, until ✕. Tap the bar → the sheet
again, same topic, draft kept.
*For:* Telegram's own way to keep something reachable on every screen; nothing permanent until first used; the bar is
also the running-task status (one handle). *Against:* a first open needs an entry (four are offered); a chat inside
the attachment sheet is new code (risk: keyboard and insets).

**B. The status strip, always there.** The rc-1 call-style strip stays on every screen in a quiet idle colour
(«Виталик · спросить») when no task runs; tap opens the same sheet.
*For:* every screen from the first second, reuses the owner's strip. *Against:* ~20–40 pt of every screen forever;
Telegram shows that bar only while something is live, so a permanent strip reads as «a call is on»; the research
rejects persistent pill bars (Notion) where Telegram already owns the space.

**C. Menus only.** The four entries of A without the minimized bar; swipe down closes.
*For:* zero chrome. *Against:* not one tap from a Settings sub-page or a profile (no entry there); weakest discovery.

Rejected outright (research): a floating orb on every screen (covers content and composers; WhatsApp keeps it on root
tabs only), a dedicated tab (a context switch, Duolingo), a persistent «Ask AI» pill bar.

**Pick: A** (decision 9). B and C are not shipped as switches in v1 (Fable: each is a second set of states to test);
B's strip is the fallback if the sheet spike fails. The bar is restored at launch when it was minimized at exit, so
a cold start keeps the entry on every screen.

### One state indicator (with rc-1's status strip)

Telegram shows one live thing per slot; the research's top-slot priority is call > agent needs you > media > agent
working > live location [R5], which rc-1 already follows (the agent's row stacks under a call's bar). Decision: the
**top strip stays exactly as the owner chose** (violet working, orange «Нужны вы», tap opens the task) and is never
hidden; the **minimized bar is the conversation**, Telegram's unmodified bar titled «Виталик» (its own progress ring
only when it is the sole minimized item, as Telegram draws it). Why not move the state into the bar: Telegram's bar
has no subtitle or colour state, and with a minimized browser tab it turns into «Виталик и ещё 1» — the state would
vanish exactly when the person has two things going. Top = state, bottom = conversation: never two agent states.

### The sheet [R2]

**As built in v1 (iOS):** the sheet is Telegram's modal card (the Scheduled Messages / browser presentation: ✕ left,
the topic's title, ⋯ right, the bot forum's topic strip, the real composer with voice) on the agent's last topic; a
swipe down — or a navigation from it — minimizes it into Telegram's minimized bar exactly as the browser and mini apps
minimize (the chat is a `MinimizableController` while it is the agent's sheet). The card opens at full height:
Telegram's modal card has no medium detent, and the attachment sheet that has one is built around the attach menu's
panel (a chat's own composer and keyboard fight it). The research's ~55–60 % detent is therefore an open owner
decision (it needs the attachment-sheet rework). The context (the screen under the sheet, or the quoted message) is
attached to what the person sends and shown at open as Telegram's info toast «Контекст: Настройки › Уведомления ·
Убрать» (its action drops the context) instead of a strip above the composer, which would need a new chat input
accessory.

- **Header:** grabber; ✕ left; «Виталик» + status subtitle («ассистент», «печатает…», «выполняет: 2/5») centre; ⋯
  right: «Открыть чат» (pushes the full DM, same messages), «Новая тема», «Очистить контекст» (drops the context strip
  for this conversation).
- **Which agent:** `relay.agent.bot` (default Виталик: the bot of the latest agent work on this device, else the bot
  DM with the newest message). **Current dialog:** the bot DM's last active topic (`RelayBotTopicMemory`, else the
  newest thread in Postbox's thread index); «Новая тема» starts one.
- **Context strip:** above the composer in the reply panel's look: blue bar, «Контекст», breadcrumb subtitle («Настройки
  › Уведомления», «Чат: Иван Петров», or the quoted message from «Спросить Виталика»), ✕ to send without it. A message
  sent from the sheet carries `props.relay_context.screen` (the `ui_screen` descriptor of the screen under the sheet,
  `via: "sheet"`, and the quoted message's post id when there is one); Hermes turns it into one line of the turn's
  note, so «что это за настройка?» and «перейди в соседний тред» work.
- **Empty state:** inline-keyboard-style suggestions scoped to the screen under it («Что здесь можно настроить?»,
  «Перейти в соседний тред»).
- **Voice:** the composer's mic records a voice message (Telegram's own recorder; transcription is the bot's). **Live
  voice as a Telegram call** (📞 in the header; «‹ Назад» minimizes to the call bar) needs a realtime voice agent on
  the Hermes side that does not exist yet: the button is not shown in v1 (owner decision listed in the report).
- **Keyboard:** the sheet rides the keyboard like the attach sheet; the screen underneath never resizes.
- **Minimize motion (rc-3 AGEN-016):** the bar's opaque header replaces the chat's glass header at once on the way down
  and leaves at once on the way up (`MinimizedContainerImpl.relaySwapsHeaderAtOnce`, the agent sheet only): the two
  sit at different heights, so a cross-fade showed two titles and two ✕; the card rises with its header.
- **iPad (rc-3 AGEN-017):** the form sheet follows a drag down from its header (`RelayAgentSheetDrag`; Telegram's
  modal drag did not always move it) and, let go far or fast enough, minimizes: into the otter when it is on;
  otherwise into the round agent button left of the tab bar, because Telegram's navigation controller has no
  minimized bar in the split layout (rc-2's sheet went into that missing bar and was gone). A tap on the dim closes the sheet, as Telegram's minimizable mini apps do on a
  tablet.
- **Toasts over the browser (rc-3 AGEN-018)** sit above its bottom bar (`BrowserScreen.relayOverlayBottomInset`).
- While the sheet is in front, agent changes show no toast (the bot's reply says it; change cards come in 2b); a
  navigation minimizes it and pushes the target.
- `ui_screen` from inside the sheet reports `kind: agent_sheet` with `under` = the screen below.

## (d) Server and Hermes

### Plugin 0.19.0 (`infra/relay-browser/server/agentcontrol.go`)

- Actions `ui_settings_list`, `ui_settings_get`, `ui_settings_set`, `ui_navigate`, `ui_screen`; `featureFor` →
  `app_control`; `pluginFeatures` += `app_control`. Args shape checked (`bad_args`); task and title dropped (no
  page); the thread is kept only to place change cards.
- `ui_*` only in the 1:1 DM between the bot and the person (`forbidden: agent control works in your DM with the
  person`).
- `args.origin_device` (from the triggering post's `relay_context.device`): that device's ack is taken at once and
  every other device waits `preferWait` for it; then the usual preferred-device order. The page-holder rule is not
  used for `ui_*`. `args.origin_post` rides along for the device's «left the screen» check.
- No Live Activity change, no page holder, not counted as proof of device use; app-task topics never refuse them.
- `PUT /v2/mute-until {channel_id, until}` (person's token; `until: 0` clears): KV `unmute:<user>:<channel>` + index;
  a one-minute ticker (cluster-safe with a KV lock) sets the member's `mark_unread` back to `all` at `until` and
  publishes the usual `channel_member_updated`.
- Old Relay (no `app_control` in its ack) → claim refused → the record ends `unsupported` after the ack window.
- **Change cards** [R3]: when a `ui_settings_set` ends `ok` and not `unchanged`, the plugin posts the card as the bot
  in the conversation's thread (the command's `root_id`, the one thread field agent control keeps): message text
  «✓ Оформление › Ночной режим: Выкл → Вкл» (every client reads it), `props.relay_change` = `{v: 1, device, changes:
  [{id, path, from, to, from_value, to_value, undone}]}`. A second change from the same bot in the same thread within
  2 minutes, while the card is still the thread's last post, is added to that card (one card per turn). Relay draws the
  card with Telegram's inline-keyboard buttons [Показать] [Отменить] / [Отменить все]; the buttons act on the device
  through the registry (a card from another device: «Показать» still opens the row, «Отменить» sets `from_value`
  here). `POST /v2/changes/{post_id}/undone {index | all}` (the person) marks rows undone (the card re-renders struck
  through «Отменено»), so history stays honest. The device's toast Undo calls the same endpoint.

### Hermes 0.28.0 (`tools/hermes-relay-browser/relay_browser/agent_control.py`)

Tools (toolset `relay_browser`, so Vitalik's config needs no change): `relay_settings_list {query?, section?}`,
`relay_settings_get {ids, chat?}`, `relay_settings_set {id, value, chat?, reason?}`, `relay_screen_current {}`,
`relay_navigate {to, channel|post|user|page|setting|app|url|query|folder, reason?, link_only?}`. Every command carries
`origin_device` and `origin_post` from the turn's message.
Each result carries `guidance`; `unsupported` → «update Relay; tell them where the setting is»; `client_unavailable`
→ «Relay is closed: say it; offer a relay:// link» (no wake registered). `context.py` adds the sheet's screen line.

Skill section «Управление Relay» with examples: «включи тёмную тему» → `relay_settings_set appearance.night_mode
true`; «выключи уведомления в канале X на час» → `relay_settings_set chat.mute {chat: "~x", value: "1h"}`; «открой
тред про релиз» → `relay_navigate {to: thread, query: "релиз"}` (ambiguous → ask); «перейди в настройки прокси» →
`relay_settings_list query=прокси` → not in Relay (hidden) → say so; «что это за экран?» → `relay_screen_current`.

---

## (e) Android parity

Same registry ids, tools and routes; Telegram-Android components:

- Setters: the same `SharedConfig`, `NotificationsController`, `Theme`, `LiteMode`, `DownloadController`,
  `LocaleController.applyLanguage`, `RelayProfile`, `RelayCloudSettings`, `RelayAgentProgressPrefs` calls the
  Settings rows make (private ones such as `ThemeActivity.setFontSize` are opened up as package-level helpers).
- Toast: `BulletinFactory.global().createUndoBulletin(...)`; confirm: each screen's `AlertDialog`; highlight:
  `AndroidUtilities.scrollToFragmentRow` (row fields) / `UniversalRecyclerView.highlightRow` (UItem screens).
- Navigation: `ChatActivity.of`, `RelayThreadsUi.openThread`, `RelayPermalinks.resolvePost`, `ProfileActivity.of`,
  `MainTabsActivity.relaySelectTab`, `DialogsActivity.search/scrollToFolder`, `RelayHub.show`,
  `RelayAppsLauncher.openApp`, `Browser.openInTelegramBrowser`; `relay://go` in `RelayLinks` before the server-link
  parse. Busy: `ChatActivityEnterView.hasText/isFocused/isRecordingAudioVideo`, `VoIPService`. Banner:
  `Bulletin.show(true)` at the top with a tap.
- Agent anywhere (A on Android): `BaseFragment.showAsSheet(ChatActivity(bot DM, topic))`; minimized as Telegram-Android
  minimizes mini apps (`BottomSheetTabs`) when a chat tab is supported there, else the `FragmentContextView` bar
  (Telegram-Android's call/music bar under the action bar) as the persistent entry. Decided after the Android spike;
  recorded here. **As built (rc-2, Android `relay-rc-2`):** the sheet minimizes into Telegram-Android's own minimized
  bar (`BottomSheetTabs`) as mini apps do: the collapse button (`arrow_more`, left of ⋯, as `BotWebViewSheet`), the
  system Back at the sheet's root (after the chat closes its own panels) and a navigation from the sheet minimize it;
  the chat's back arrow closes it. The tab is a Relay kind (`WebTabData.relayRestore`: the bot's name and icon, a
  hardware-rendered picture for the tabs overview); a tap opens the sheet again on the same topic (the draft is the
  chat's own) and the tab leaves the bar once it is up. Differences from iOS, by Telegram-Android's design: the chat is
  closed while minimized (its tabs keep only web views and articles alive), and the bar is in memory (it does not come
  back after the process dies). Scenarios: `scenarios/android/agent_control_*.py` (sheet minimize, settings + Undo,
  navigate from the sheet, timed mute), green on the rc2-android emulator.
- Command channel: a `CONTROL` lane in `AgentSession.queueClaimed` (no consent, no task page), `app_control` in the
  ack features, an `AgentHost.Control` interface implemented in `org.telegram.relay.agent`.
- Android timed mute: today it also becomes indefinite on the server; the same `/v2/mute-until` call.

---

## Acceptance flows

Standard invariants apply (a change changes exactly that setting; Undo restores exactly it; back/cancel changes
nothing; survives relaunch). **Setup** sends the same `ui_*` command the bot sends, through the runner's seed (as the
dev bot `agent-browser`, in the person's DM; SETUP-logged), or uses the debug remote's `agent-control do=cmd` for
offline cases; what the person does is real input. Toasts and banners are held for the test with
`agent-control do=hold on=1` (they stay until tapped or swiped; the same component and actions, only the timer off),
so a 5 s window never decides a run. The real-model pass (below) covers the bot's side.

**AC-SET-F1 (night mode).** With auto-night off, the agent sets `appearance.night_mode` true while the person is on the
chat list → the app crossfades to night as from Settings, and the toast «Виталик: Ночной режим → Вкл ·
Отменить» shows above the tab bar → still true: Settings ▸ Оформление shows Night Mode on; after a kill and relaunch
it is still night. (`agent-control/set-night-mode`)

**AC-SET-F2 (Undo).** Right after F1 the person taps «Отменить» → day again → still true: the toast is gone, no second
toast, Night Mode off in Settings and after relaunch; `ui_settings_get` reads false. (`agent-control/set-undo`)

**AC-SET-F3 (show).** The person taps the toast's text → Settings ▸ Оформление opens with the Night Mode row in view
and flashing → back returns to the chat list. (`agent-control/toast-opens-row`)

**AC-SET-F4 (blocked by auto-night).** With auto-night «Как в системе» and the simulator in dark appearance, the agent
sets `appearance.night_mode` false → nothing changes on screen; the result is `blocked_by: appearance.auto_night`
(the row is disabled in Settings too). (`agent-control/set-blocked`)

**AC-SET-F5 (mute for an hour).** The agent sets `chat.mute` `1h` with `chat: ~town-square` → toast «Виталик:
Town Square → Без звука на 1 час» → still true: only Town Square shows the muted icon in the chat list; its profile
says muted until <time>; the server's member `mark_unread` is `mention` and the plugin holds its end
(`/v2/mute-until`). With `value: 2m` (debug duration), after 2 minutes the server says `all` again and the icon is gone
in the open chat list. (`agent-control/mute-for-hour`)

**AC-SET-F6 (destructive needs the person).** The agent sets `storage.clear_cache` `run` → nothing is cleared; Settings ▸
Данные и память ▸ Память opens with the Clear Cache row flashing; the result is `needs_person` → the person taps the
row → Telegram's own «Clear Cache?» alert → Cancel → nothing cleared. Same for `account.logout` (the row flashes;
QA does not confirm). (`agent-control/destructive-needs-person`)

**AC-SET-F7 (unknown / bad / chat missing).** `appearance.nope` → `unknown_setting`; `appearance.text_size` `huge` →
`bad_value` with the allowed values; `chat.mute` with `chat: ~no-such` → `not_found`; nothing on screen each time.
(`agent-control/set-unknown`)

**AC-SET-F8 (list in RU and EN).** App in Russian: `relay_settings_list query="тёмная"` returns `appearance.night_mode`
titled «Ночной режим»; app in English: the same query returns it titled «Night Mode». (`agent-control/list-ru-en`)

**AC-SET-F9 (server setting, Undo fails).** The agent sets `notifications.push` `mention` → toast → Settings ▸
Уведомления ▸ Push shows «Mentions…», the server's `notify_props.push` is `mention`. Then, with the network off
(`qa.py net offline`), the person taps «Отменить» → Telegram's error toast, the value stays `mention` everywhere (no
silent divergence). (`agent-control/set-server-pref`)

**AC-SET-F10 (open screen updates live).** Settings ▸ Оформление ▸ Размер текста open; the agent sets
`appearance.text_size` `larger` → the screen's selection moves one step in place, no reload, no jump.
(`agent-control/live-screen`)

**AC-SET-F11 (two changes, one toast).** Two sets within 2 s (night mode, text size) → one toast «Виталик · изменено настроек: 2 · Отменить» → Undo reverts both. (`agent-control/one-toast`)

**AC-NAV-F1 (asked in the DM).** In the bot DM, the person sends «открой тред про релиз» (composer still focused) →
the bot's `ui_navigate {to: thread, post}` → the thread opens pushed on the DM → swipe back returns to the DM.
(`agent-control/nav-thread`)

**AC-NAV-F2 (message highlighted).** `to: message, post` → the post's chat opens at it, the bubble flashes.
(`agent-control/nav-message`)

**AC-NAV-F3 (settings row).** From the DM, `to: settings, setting: notifications.push` → Settings ▸ Уведомления pushed
on the DM's stack, the Push row visible and flashing → back returns to the DM. (`agent-control/nav-settings-row`)

**AC-NAV-F4 (typing elsewhere → banner).** The person is typing in Town Square (text changed within 8 s) → the agent's
navigate arrives → no screen change, keyboard and text stay; the banner «Виталик: открыть …» shows → tap → the target
opens; Town Square's draft is kept. Swiping the banner away changes nothing. (`agent-control/nav-typing-banner`)

**AC-NAV-F5 (call → banner).** Debug fake call on → navigate → banner, no jump. (`agent-control/nav-call-banner`)

**AC-NAV-F6 (left the screen → banner).** The person sends the request from the DM, then opens the chat list before
the command arrives → banner instead of a jump. (`agent-control/nav-left-banner`)

**AC-NAV-F7 (deleted thread, unknown route).** `to: thread, post: <deleted root>` → nothing moves, `not_found`;
`to: moon` → `bad_route`; `to: settings, page: nope` → `not_found`. (`agent-control/nav-not-found`)

**AC-NAV-F8 (deep link).** Tapping `relay://go?to=settings&page=appearance` in a message → Settings ▸ Оформление
pushed. (`agent-control/deeplink`)

**AC-NAV-F9 (ambiguous thread).** `to: thread, query: "план"` with two matching threads → nothing moves; `ambiguous`
with both candidates. (`agent-control/nav-ambiguous`)

**AC-NAV-F10 (Вернуться).** From the agent's sheet over Settings, `to: chat, channel: ~town-square` (a tab switch) →
Town Square opens on the Chats tab, the toast «Виталик: Town Square · Вернуться» → tap → Settings and the
sheet's conversation are back. (`agent-control/nav-return-toast`)

**AC-SCR-F1 (what screen).** On Settings ▸ Уведомления, `ui_screen` → `kind: settings, page: notifications`; in a
thread → `kind: thread` with its root post id and title; on iPad split view → `split.master` = chat list,
`split.detail` = the open chat. (`agent-control/screen`)

**AC-ANY-F1 (open from the otter).** rc-4: the otter is the only agent entry (the round slot left of the tab bar is
the browser's, TABS-F9). The person taps the otter → the sheet at ~55–60 %
with the agent's last topic and the composer; the context strip «Контекст · Чаты»; the chat list visible above →
✕ → the chat list unchanged. (`agent-control/sheet-open`)

**AC-ANY-F2 (send with context).** On Settings ▸ Уведомления, open the sheet, type «что это за настройка?», send → the
message appears in the sheet; the post's `props.relay_context.screen` says `settings / notifications` and `device`
is this device's id (asserted on the server) → closing the sheet shows Settings ▸ Уведомления unchanged.
(`agent-control/sheet-context`)

**AC-ANY-F3 (minimize everywhere, relaunch).** Swipe the sheet down → Telegram's bar «Виталик» at the bottom → a chat,
a thread, Settings ▸ Оформление, a profile, the browser: the bar is on each, nothing covered → tap → the sheet on the
same topic, draft kept → kill and relaunch → the bar is back → ✕ on the bar → gone, and after relaunch.
(`agent-control/sheet-minimize`)

**AC-ANY-F4 (voice).** In the sheet, hold the mic, record, release → the voice message is in the topic.
(`agent-control/sheet-voice`)

**AC-ANY-F5 (navigate from the sheet).** From the sheet «открой настройки уведомлений» → the sheet minimizes,
Settings ▸ Уведомления is pushed. (`agent-control/sheet-navigate`)

**AC-ANY-F6 (sheet and the full DM).** With the sheet minimized, open the bot DM from the chat list → the sheet closes
(one live controller per topic); the DM shows the same messages; the bar is gone. (`agent-control/sheet-vs-dm`)

**AC-ANY-F7 (ask about a message).** Long-press a message in Town Square → «Спросить Виталика» → the sheet opens with
«Контекст · <the message's first words>» → send → the post's context has the post id and a text excerpt.
(`agent-control/sheet-from-message`)

Edges, each in a flow above or its own scenario:

- **Two devices** (`agent-control/two-devices`): iPhone and iPad as the same person, both in the foreground; the
  request is sent from the iPhone → only the iPhone changes (the iPad's Settings value unchanged after 10 s, no toast
  there); sent from the iPad → only the iPad.
- **Offline** (`agent-control/offline`): Relay in the background on the only device → `client_unavailable`; reopening
  shows nothing from the old command.
- **Old app**: a Relay without `app_control` → `unsupported` (plugin test + the Hermes guidance).
- **RU and EN**: toast, banner, context strip, registry titles follow Telegram's language setting.
- **iPad split view**: navigation pushes into the column that holds the current stack; `ui_screen` reports both
  columns; the sheet's iPad layout follows the spike's decision.
- Light/dark (the toast re-themes right after a theme change), Dynamic Type AX, iPhone 17e, keyboard (the sheet's
  composer never covered).

## Things this could break

Settings screens (every setter is shared code: run `settings` area), theme switching mid-screen, the in-app
notification banners (the container is shared), deep links (`relay://` order: agent activity, `go`, server links,
settings), the status strip (rc-1; option B reuses it), minimized browser tabs (they share the minimized bar), the
browser's command lane (new fast lane next to `page_text`), Live Activity, bot topics (the sheet opens topics), the
context props on posts to bots, chat mute and the notification sync, iPad split layout.

## Testability

Identifiers (`accessibilityIdentifier`, localized label, button trait):

- `relay-agent-toast` (the toast), `relay-agent-toast-undo` (its Undo), `relay-agent-nav-banner` (banner, tap opens)
- `relay-agent-entry-tabbar`: gone in rc-4 (the slot is the browser's `relay-browser-entry-tabbar`); the agent's
  entries are the otter (`relay-otter`) and `relay-agent-entry-message` (message
  context-menu item); deferred: `relay-agent-entry-attach`, `relay-agent-entry-search`
- `relay-agent-back-toast` + `relay-agent-back-toast-action` («Вернуться»)
- phase 2b: `relay-agent-change-card`, `relay-agent-change-show`, `relay-agent-change-undo`
- `relay-agent-sheet-close`, `relay-agent-sheet-more` (⋯) and its items `relay-agent-sheet-open-chat`,
  `relay-agent-sheet-new-topic`, `relay-agent-sheet-clear-context`
- `relay-agent-sheet` (the sheet container), `relay-agent-sheet-chip` + `relay-agent-sheet-chip-remove`,
  `relay-agent-minimized` (the bar), `relay-agent-minimized-close`
- Settings: `relay-settings-agent` (the «Агент» page row), `relay-settings-agent-bot`,
  `relay-settings-status-strip`, `relay-settings-live-activity`, `relay-settings-live-activity-lock`,
  `relay-settings-hub-suggestions`
- Debug remote (setup only) also: `agent-control do=hold on=1|0` (toasts and banners wait for a tap),
  `do=mute-duration seconds=120` (the `2m` test duration for `chat.mute`)
- Debug remote (setup only): `agent-control do=cmd action=ui_settings_set args={...}` runs a `ui_*` command locally as
  if the plugin sent it (for scenarios without the dev bot); `do=state` dumps the last command, the registry count,
  the screen descriptor and `busy()`.

### Not tapped, because

- `account.logout` confirm's destructive button: logging the QA account out loses the lane; Cancel is tapped, the
  confirm's presence is asserted, and `storage.clear_cache` covers the confirmed path.

## Design (implementation plan)

### iOS code map

| Piece | Where |
|---|---|
| `RelayRoute` (parse/print, `relay://go`), `RelaySettingValue`, the registry's JSON model, `RelayScreen` model | `RelayBrowserKit` (pure, Mojo-testable: `RelayRouteTests`, `RelaySettingsModelTests`) |
| `ui_*` fast lane in `claimAndQueue` (beside `page_text`), `app_control` in the ack features, `AgentSessionControl` host protocol (default `unsupported`) | `RelayAgentSession` |
| Coordinator forwards to `MattermostUIHooks.agentControl` (a closure set by TelegramUI) | `RelayAgentSessionRelay` |
| `RelayAgentControl` (executor), `RelaySettingsRegistry` (entries + apply closures), `RelayRouteExecutor`, `RelayScreenDescriptor`, `RelayInterruption`, `RelayAgentNavigateNotificationItem`, the toast | `TelegramUI/Sources/RelayAgentControl/*.swift` (sees SettingsUI, PeerInfoScreen, ChatListUI, MattermostUI) |
| Settings rows + search ids for Relay pages (`agent`, status strip, live activity, hub), item tags for Relay pages | `SettingsUI` (`RelayAgentProgressController`, new `RelayAgentSettingsController`), `MattermostSettingsSearch` |
| The sheet: `RelayAgentSheetContent: AttachmentContainable` hosting `ChatControllerImpl` (latest topic), chip accessory, entries (tab-bar agent button, message menu item, attach-menu tab, search row) | `TelegramUI/Sources/RelayAgentSheet/` |
| `relay_context.screen` (via sheet) | `RelayBrowsingContext.descriptor` (+ signature), set by the sheet's send |
| Timed unmute registration | `MattermostSync` `OperationConsumers.pushNotificationSettings` → plugin `PUT /v2/mute-until` |

### Phases

1. **Plumbing (no UX choice needed):** plugin 0.19.0 + tests; Hermes tools + tests; `RelayRoute` + tests; the `ui_*`
   lane; registry with all entries and setters; `ui_screen`; navigation executor + busy policy; deep links.
2. **UX:** toast, banner, row highlight, the sheet (A), the switch to B/C, the chip and screen context.
3. **Android** port (same flows).
4. Scenarios (`tools/relay_qa/scenarios/agent-control/`), real-model runs, one independent Opus review, hand-off to
   black-box QA and UX review.

### Risks

- Chat inside the attachment sheet (keyboard, safe area, topic strip): spike first; fallback = Telegram's modal card
  (`navigationPresentation = .modal`, Scheduled Messages style) + option B's strip for «everywhere».
- Setters buried in controller closures: lift each into a public function the row and the registry both call (no copy).
- Theme change while the toast is up: the toast re-themes (it reads presentationData on present: present it after
  the theme signal fires).
- `busy()` false negatives (hardware keyboard, dictation): treat a first responder anywhere as typing.

## Tests

- Unit: `RelayRouteTests` (all routes round-trip, bad links), `RelaySettingsModelTests` (values, coercion: «true»,
  1/0, titles), `RelayScreenTests` (descriptor JSON); plugin `agentcontrol_test.go` (unsupported, args, DM-only, no
  task, no live activity, mute-until ticker); Hermes `test_agent_control.py` (schemas, routes→links, error guidance,
  no task/root in the body, context screen line).
- Scenarios: `tools/relay_qa/scenarios/agent-control/` (one per flow ID above), matrix `ac` (iPhone light RU, iPhone
  dark EN, iPad RU), Android `android-ac`.
- Real-model: dev bot `relaybrowser`, mmdev user `agentctl`: theme, mute a channel, open a thread, take to a settings
  page, «что это за экран?» from the sheet.

## For the owner to decide

1. **The sheet's height.** v1 is Telegram's full-height modal card (Scheduled Messages / browser presentation) that
   minimizes into Telegram's bar. The research's ~55–60 % half-sheet needs the attachment-sheet container reworked to
   host a full chat (composer, keyboard, topic strip); cost ~2–3 days. Keep full height, or do the half-sheet?
2. **«Перейди в настройки прокси».** Relay has no proxy settings (MTProto proxy is hidden in this fork; no Mattermost
   HTTP proxy row exists), so the agent answers that there is none. Add a proxy page (Mattermost HTTP/SOCKS), or keep
   it out?
3. **Change cards in the dialog** (phase 2b) need the bot's reply to stay in the asking thread (the plugin currently
   strips root/task from agent-control commands). Build them, or is the toast enough?
4. **The entries still deferred:** the attach-menu tab, the ask row in search, live voice as a call.

## Review and decisions

**Fable 5.2 (high), 2026-12-15**, on this plan, the research and the plumbing already written. Verdict: «not ready to
build as written»; four blockers, eleven majors. What changed:

| # | Finding | Decision |
|---|---|---|
| 1 | Blocker: «device in use» not achieved — no client sends `active` presence, `ui_*` answers never mark activity, the page-holder rule picks `(bot, "")`, iOS claims while `.inactive` | **Adopted.** Posts to bots carry `relay_context.device`; Hermes sends `origin_device`; the plugin prefers it for `ui_*`, skips the holder rule; devices claim `ui_*` only while `.active` (decision 2) |
| 2 | Blocker: busy policy defeats AC-NAV-F1 (composer focused after sending), old drafts = busy forever, no asked-at time for the 10 s rule | **Adopted.** The asking conversation is never busy; typing = text changed in 8 s elsewhere; «late» = left the asking screen (`origin_post`) (decision 8) |
| 3 | Blocker: change cards can't be placed (root_id dropped) and a separate post means unread + push + banner + toast | **Adopted.** v1 = toast (one per turn); cards attached to the bot's next reply by `MessageWillBePosted`, phase 2b (decision 6). The coordinator's baseline asks for cards with the sheet open: kept, in that form |
| 4 | Blocker: the minimized bar is flat-layout only, ignores the keyboard, and is in-memory (cold start: no entry) | **Adopted in part.** Bar restored at launch; iPad and keyboard settled by the day-one spike (risk listed); fallback B's strip |
| 5 | Major: Telegram's minimized bar can't show subtitle/ring/orange; with two minimized items it says «X и ещё N» | **Adopted.** Unmodified bar; rc-1 strip unchanged and never hidden; AC-ANY-F9 removed (decision 10) |
| 6 | Major: the sheet spike decides the architecture but sat in phase 2; two live controllers per topic unspecified | **Adopted.** Spike first (exit: keyboard, topic strip, minimize/restore, iPad, read state); opening the full DM closes the sheet (AC-ANY-F6) |
| 7 | Major: timed mute fixed on the server only; local `until` overwritten at two sync sites; failed unmute = permanent | **Adopted.** Local `until` kept at both sites, sweep re-arms on failure, standalone commit for rc-1 (decision 11) |
| 8 | Major: registry lacks availability/dependencies (Night Mode disabled under auto-night), loses the crossfade, per-chat values unreadable, hand-written titles | **Adopted:** `enabled`/`blocked_by`, crossfade from the executor, `larger`/`smaller`, top-level `chat` on get/set, a completeness check (every visible settings search id is in the registry or the exclusion list). **Titles:** the catalog's RU/EN titles are copied from the screens' own strings and checked by the UX review; reading `PresentationStrings` at runtime is used where a key exists (registry override) |
| 9 | Major: `account.status offline` locks the agent out (offline → refused) | **Adopted.** `offline` dropped from the values |
| 10 | Major: headless destructive actions unrealistic (Clear Cache's confirm is screen state; logout kills the session first) | **Adopted.** Destructive → `needs_person`: open the row, flash it; the person's tap brings Telegram's confirm (decision 7) |
| 11 | Major: no Android inventory; types differ | **Adopted.** Catalog gets `platforms`; core ids identical on both (night mode, text size `larger`/`smaller`, notifications push, chat mute, language, status); platform-only values listed by `relay_settings_list`; skill examples use ids, not values |
| 12 | Major: Hermes texts contradict the plan (scope, `mode: suggest`, the `data.clear` timeout key, «they saw a toast» always, banner without the link) | **Adopted.** `mode` removed; scope text matches the registry; guidance keyed on result flags (`toast`, `needs_person`, `blocked_by`, `outcome`); banner results carry the link |
| 13 | Major: settings router silent on unknown paths and tab-switching inconsistent; «Вернуться» shares the toast slot with Undo | **Adopted.** Always push on the current stack; the router reports `not_found`; «Вернуться» only after a tab switch; Undo wins the slot |
| 14 | Major: `query` matching unspecified | **Adopted.** Chats via the chat-list search matcher; threads return candidates, auto-open only when single and containing the query; `post` ids checked with the server before `not_found` |
| 15 | Major: flows untestable (5 s toasts, fake call vs `hasOngoingCall`, «without opening the app», Hermes logs) and missing flows | **Adopted.** Debug hold for toasts/banners; `busy()` reads the fake call; flows rewritten to assert screen/server state; added auto-night, two devices, Undo failing, sheet vs DM, relaunch with the bar, two changes in one toast, unknown route |
| 16 | Minor: channel guidance, any bot qualifies, «Спросить» needs an excerpt, `relay://go` nav-only, unknown `to` error, mockup names, no Android mockups | **Adopted** (Android mockups come with the Android port) |

Not adopted: dropping the agent picker (`relay.agent.bot`) — the owner asked for «a setting picks which bot»; it stays,
defaulting to the bot of the latest agent work.

**Coordinator's baseline UX (2026-12-15)** — adopted as written except: live voice as a call (no realtime voice agent
in Hermes yet: owner decision), the attach-menu tab and the search row (deferred to after v1, Fable 9), and change
cards with the sheet open (phase 2b, attached to the bot's reply, Fable 3).

### Independent review (Opus, after the first device pass) — fixed

- needs_person opens the row through the same busy rule as a navigation (a banner while the person types, records
  or calls); the result says `opened: banner|opened`.
- Timed values read back as `until <ISO>` and set again as that end (chat mute, Do Not Disturb), so Undo and «set
  `previous`» restore a timed mute; a failed Undo shows Telegram's info toast.
- The sheet stays tracked while it comes up from the bar (three missing samples before it counts as closed); a
  closed sheet drops its screen context; «Спросить …» keeps its quoted message when the bar is up; a sheet restored
  to full height does not come back minimized after a relaunch.
- A navigation to a setting whose row the Settings router does not know opens its page; `blocked_by` is the id of
  the setting that holds the row (`appearance.auto_night`, `appearance.night_mode`, `power.mode`,
  `relay.cloud_browser`).
- Plugin 0.19.1: agent control never routes to the cloud browser, is for bots only (even with human callers), and the
  mute sweep puts a record back when it cannot read the member. The app retries `PUT /v2/mute-until` through a short
  outage. /stop cancels a `ui_*` command that has not run; agent control does not wait for a cloud restore.
- One change toast per turn even while the first is being built; Russian plurals for «изменил N настроек»; the
  cloud-browser rows fetch once per command; the tab-bar button follows the chosen agent.

Not changed: recording in the asking chat still counts as busy (moving the person mid-recording loses it); the
«left the asking screen» rule ignores `origin_post` and time in the background (kept simple; revisit with QA).

### Status (2026-12-15)

- iOS: all 11 scenarios in `tools/relay_qa/scenarios/agent-control/` pass on ac-1 (iPhone Air, RU) with build
  cb71e29d32 (runs `20261215-134258-ac-b10`, `20261215-154423-ac-b10d`). Not yet run on ac-ipad.
- Real model (dev bot `relaybrowser`, Hermes 0.28.0): night theme on; Off-Topic (Engineering) muted for an hour (server
  `mark_unread=mention`, the plugin's unmute record set); «открой тред про релиз 2.4» opened it; «что за экран под
  окном?» from the sheet answered «список чатов»; from the sheet over Settings, «выключи звук уведомлений внутри
  приложения» turned `notifications.in_app_sounds` off; «перейди в настройки прокси» answered that Relay has none.
- The dev bot runs `MATTERMOST_REPLY_MODE=off`, so its replies to a message written in a topic land at the DM's top
  level and do not show in the sheet's topic; production runs `thread`, where they do.
- mmdev runs plugin 0.19.1 (0.18.0's backup: `~/relay-builds/agent-control/mmdev-plugin-backup/`).
- Android (`relay-agent-control`): built and JVM-tested (783 tests); not yet run on an emulator (the only Android AVD
  on Mojo is the rc-1 QA lane's, logged in as its person).

