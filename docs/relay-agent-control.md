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
| Change toast «Виталик изменил: Тема → Ночная · Отменить» (sheet not in front) | «Auto-Delete timer set…», «Chat muted · Undo» | `UndoOverlayController` with `.peers(context:peers:[bot],title:text:customUndoText:)` (bot avatar), presented with `presentGlobalController` | position above the tab bar / input panel / minimized bar, 5 s, slide in/out, Undo on the right, haptic on Undo; tap on the text opens the setting (`.info`) |
| Change card in the agent's dialog «✓ Оформление › Ночной режим: ~~Выкл~~ → Вкл [Показать] [Отменить]» | a bot message with an inline keyboard | the plugin's card post in the conversation's topic (`props.relay_change`), drawn as a normal bot bubble with Telegram's inline keyboard buttons (`ChatMessageActionButtonsNode`) | bubble and buttons exactly as a bot's inline keyboard; after Undo the row is struck through with «Отменено» |
| «Вернуться» after an agent jump | Telegram's UndoOverlay with an action («… · Undo») | `UndoOverlayController` `.peers(... customUndoText: «Вернуться»)` | 5 s, same place as the change toast |
| Setting row highlighted after «show me» | Settings search result opening its row | `ItemListNodeState(ensureVisibleItemTag:)` + `ItemListItemNode.displayHighlight()` (`themeSettingsController(focusOnItemTag:)` pattern) | scroll so the row is visible, then the same flash as a search hit |
| Irreversible action asked by the agent | the action's own confirm (Log Out, Clear Cache, Terminate All, Reset) | the existing `textAlertController` / `ActionSheetController` of that screen, called from the same function | identical text, destructive red, Cancel bold |
| Navigation banner «Виталик: открыть тред «Релиз»?» | Telegram's in-app message banner (`ChatMessageNotificationItem`), the call banner (`ChatCallNotificationItem`) | a `NotificationItem` (`RelayAgentNavigateNotificationItem`) in the app's `NotificationContainerController` | top banner, bot avatar + name, one line, swipe up to dismiss, tap to go, 5 s |
| A message opened by the agent | a reply quote tap / search hit | `ChatControllerSubject.message(id:highlight:)` | scroll to it and flash it |
| The agent's sheet (option A) | Telegram's mini-app sheet (✕ left, title + subtitle, ⋯ right), minimized to its bar on every screen | `AttachmentController` hosting the bot DM's `ChatControllerImpl` (latest topic) through `RelayAgentSheetContent: AttachmentContainable`; minimized into `MinimizedContainer` like a mini app (`minimizedIcon` = the bot's avatar, `minimizedProgress` = the agent's progress) | opens at ~55–60 % (the screen stays visible above), drag or keyboard → full; swipe down minimizes to the bottom bar «Виталик», tap expands, ✕ closes; ⋯: «Открыть чат», «Новая тема», «Очистить контекст» |
| Root entry: the detached round agent button left of the floating tab bar | the fork's own detached Apps circle right of the tab bar (`relay-tabbar-accessory`) | the same accessory node, mirrored | size, glass, position symmetric to the Apps circle; tap opens, long-press opens with the mic recording |
| «Спросить Виталика» in a message's long-press menu | the message context menu | `ContextController` item (as «Reply») | icon + title like the other items; opens the sheet with that message as context |
| Context strip in the sheet «Контекст · Настройки › Уведомления ✕» | the reply panel above the composer | the reply accessory's look (`ReplyAccessoryPanelNode`), ✕ removes it | blue bar, title «Контекст», subtitle breadcrumb, ✕ hit area 44 pt |
| Option B strip | the in-call status bar | `RelayAgentStatusBarNode` (rc-1) in a quiet «idle» colour | as rc-1's strip |

## Decisions in one place

1. **One channel.** The browser's command channel carries five new actions (`ui_settings_list`, `ui_settings_get`,
   `ui_settings_set`, `ui_navigate`, `ui_screen`) gated by one device feature `app_control`. It already has per-command
   records, the preferred-device rule, the ack-time feature check (an older Relay → `unsupported`), offline →
   `client_unavailable`, cancel on /stop. A sibling channel would copy all of it (rejected). What differs is in
   `infra/relay-browser/server/agentcontrol.go`: no task/page/thread, no Live Activity, and an answer is not proof of
   which device the person uses.
2. **Only the device in use.** A Relay in the background never claims (iOS `claimAndQueue` drops; Android `handle`
   gates), and among foreground devices the plugin's preferred-device rule picks the one used last. So a command never
   lands on the iPad on the desk while the phone is in hand; with Relay closed everywhere the bot gets
   `client_unavailable` and says so in chat.
3. **Only from the person's DM with that bot.** `ui_*` commands are refused unless `channel_id` is the 1:1 DM between
   the bot and the person (server check). No prompt, no allow-list: the person's own agent, in their own chat.
4. **One registry, three tools.** `relay_settings_list / _get / _set` over a typed registry on the device; the
   registry is the source of ids, titles (RU/EN), types, values and the screen. No tool per setting.
5. **Same code path as the UI.** Every setter calls the exact function the Settings row calls (table below), so the
   change is live and persisted the same way; nothing writes storage behind the UI's back.
6. **A change card in the dialog, a toast elsewhere** [R3]: every successful agent change is logged as a **change
   card** in the agent's conversation (posted by the plugin as the bot, so every device and the history see it:
   «✓ Оформление › Ночной режим: ~~Выкл~~ → Вкл» with [Показать] [Отменить]; changes of one turn batch into one card,
   «Отменить все»; after Undo the row is struck through, «Отменено»). When the person is **not** looking at that
   dialog (sheet minimized or closed, another screen), the device also shows the `UndoOverlay` toast «Виталик изменил:
   Ночной режим → Вкл · Отменить». «Показать» / a tap on the toast's text opens the setting with its row flashing.
   When the person is on the setting's own screen, the row animates to the new value and flashes as well.
7. **Irreversible = Telegram's confirm** [R3]: log out, clear cache, reset notifications, reset auto-download,
   terminate sessions, turn passcode off, clear cookies, delete a folder — the agent's set shows that screen's own
   alert; the tool waits for the answer (≤ 75 s). Where Telegram itself follows a confirmed action with its countdown
   UndoOverlay (deleting a folder), so does this; a cache that was cleared or a session that was terminated cannot
   come back, and Telegram shows no undo for them either. The passcode itself is never set by the agent (it needs the person's
   code): such rows are `settable: false`, and a set opens the screen on the row instead (`needs_person`).
8. **Navigation: action when asked, a link otherwise** [R4]: `mode: go` when the person asked («открой…») jumps at
   once (the sheet minimizes, the target is pushed, a message gets Telegram's jump highlight, a settings row
   flashes); when it is the agent's own idea the agent does not navigate: `relay_navigate link_only` gives it a
   `relay://go` link for an «Открыть тред» button/link in its reply. **No yanking**: while the person types in a
   composer, records, is in a call or the media viewer, touched or scrolled in the last 2 s, or when the result comes
   late (> 10 s after the request), an explicit jump becomes Telegram's in-app banner «Виталик: нашёл тред «Релиз» —
   Открыть» to tap. After a jump, the toast «Виталик открыл: Тред «Релиз» · Вернуться» (5 s) returns to the screen
   the request started on; `to: back` does the same later.
9. **Agent anywhere: option A, the minimized agent sheet** [R1, R2, R5] (see (c)); B (always-on strip) and C (menus
   only) behind `relay.agent.anywhere` for the owner to try.
10. **Timed mute that ends.** «выключи уведомления в канале X на час» must end after an hour on the server too: today a
    timed mute becomes indefinite on Mattermost (`OperationConsumers.swift:389`, Android `RelayNotifications`). The
    device registers the end with the plugin (`PUT /v2/mute-until`), which unmutes at that time (KV + a minute ticker);
    any device's own unmute clears it.
11. **Versioning.** Device feature `app_control` (v1) in the ack; plugin feature `app_control` in every command event;
    plugin 0.19.0; Hermes 0.28.0 says «update Relay» on `unsupported` and «plugin too old» on a 0.18 server.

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
- `set` → `{ok, id, title, value, previous, previous_title, toast: true}`; `unchanged: true` when it already had the
  value (no toast); `unknown_setting`, `bad_value` (with `values`), `not_settable` (opens the row: `needs_person`),
  `confirmation: confirmed|declined` for destructive ones.
- A per-chat setting takes `{chat: <channel id | ~name | @user>, value}`; the device resolves the chat among the
  person's chats (`ambiguous` with candidates, `not_found`).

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
| `account.status` | Status / Статус | enum `online` `away` `dnd` `offline` | Настройки ▸ Статус | MM status | `MattermostProfile.setStatus` | server |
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
| `relay.agent.anywhere` | Agent from any screen / Агент на любом экране | enum `sheet` (A) `strip` (B) `menus` (C) `off` | same page | UserDefaults | new | device |
| `account.server` | Server | string, read-only | Настройки ▸ Сервер | session | — | — |

Pages (type `page`, navigation only): `settings` (root), `notifications`, `appearance`, `text_size`, `auto_night`,
`data`, `storage`, `power`, `language`, `privacy`, `passcode`, `devices`, `folders`, `cloud_browser`,
`agent_progress`, `agent`, `status`, `custom_status`, `edit_profile`, `saved_posts`, `about`.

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
observe their storage). A destructive entry instead presents that screen's own confirm on the current screen; the
command's deadline covers the person's answer.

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

`RelayInterruption.busy()` (TelegramUI, main actor): a composer outside the agent's sheet is focused or has a
non-empty draft, a voice/video message is recording, a call is ongoing (`hasOngoingCall`), the media viewer, an
alert, a context menu, the Apps drawer or the Hub panel is in front, or the person touched or scrolled in the last 2 s.

- The person asked (`mode: go`), not busy, the command arrived within 10 s of their message → navigate; result
  `outcome: opened`, `screen` = the new screen; the toast «Виталик открыл: … · Вернуться» for 5 s.
- Busy, or late → Telegram's in-app banner «Виталик: нашёл тред «Релиз» — Открыть» (`relay-agent-nav-banner`), tap →
  navigate; result `outcome: banner`, `busy: typing|recording|call|media|modal|touch|late`.
- The agent's own idea → no command: `link_only` gives a `relay://go` link for an «Открыть» button/link in the reply
  (`mode: suggest` sent anyway is shown as the banner).
- The agent's sheet in front and `mode: go` → the sheet minimizes and the target is pushed under it.
- Target gone (deleted thread, left channel, unknown post) → `not_found`, nothing moves.

### Back

The executor records the origin (the selected tab and its navigation stack, or the Settings page) before an agent
navigation. Pushes stay on the current tab's stack when the target belongs there (a thread from its channel, a
settings page from Settings), so Telegram's own ‹ Back returns; a cross-tab jump switches tab and pushes there.
`to: back` restores the recorded origin (tab + top controller still alive → pop to it).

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
the right; tap opens, long-press opens with the mic recording); «Спросить Виталика» in a **message's long-press menu**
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

**Pick: A.** B and C stay behind `relay.agent.anywhere` (Настройки ▸ Ход работы агентов ▸ Агент ▸ «Агент на любом
экране»: Шторка / Строка / Только меню / Выкл) so the owner can try each; the agent can switch it too.

### One agent indicator at a time (with rc-1's status strip)

Telegram shows one live thing per slot. Top slot priority [R5]: **call > agent needs you > media player > agent
working > live location** (rc-1 already stacks the agent row under a call's bar; the media panel keeps its place under
the navigation bar). Rule:

- **Sheet minimized** → the minimized bar **is** the agent's indicator: its subtitle carries the state («печатает…»,
  «выполняет: 2/5», orange «Нужны вы»), `minimizedProgress` the ring. The top strip hides for that bot's work, so the
  person never sees two agent handles.
- **Sheet not minimized** (closed, or never opened) → rc-1's strip as the owner picked it (violet working, orange
  needs you), unchanged; its tap opens the task as today, and the strip's chat line opens the sheet.
- **Sheet open in front** → no strip for that bot (the dialog itself shows the progress block).

Why not merge them into one surface: the strip is for work the person did not start from the sheet (a bot's own
tasks, the offscreen browser, other bots) and for attention, where the top of the screen is the right place; the
minimized bar is the conversation. Hiding the strip while the bar exists keeps «one handle» without changing the
owner's choice for the case it was made for.

### The sheet [R2]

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
- While the sheet is in front, agent changes show the change card in the dialog (no toast); `mode: go` minimizes it
  and opens the target.
- `ui_screen` from inside the sheet reports `kind: agent_sheet` with `under` = the screen below.

## (d) Server and Hermes

### Plugin 0.19.0 (`infra/relay-browser/server/agentcontrol.go`)

- Actions `ui_settings_list`, `ui_settings_get`, `ui_settings_set`, `ui_navigate`, `ui_screen`; `featureFor` →
  `app_control`; `pluginFeatures` += `app_control`. Args shape checked (`bad_args`); task and title dropped (no
  page); the thread is kept only to place change cards.
- `ui_*` only in the 1:1 DM between the bot and the person (`forbidden: agent control works in your DM with the
  person`).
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
`relay_settings_get {ids}`, `relay_settings_set {id, value, reason?}`, `relay_screen_current {}`,
`relay_navigate {to, channel|post|user|page|setting|app|url|query|folder, mode: go|suggest, reason?, link_only?}`.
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
  recorded here.
- Command channel: a `CONTROL` lane in `AgentSession.queueClaimed` (no consent, no task page), `app_control` in the
  ack features, an `AgentHost.Control` interface implemented in `org.telegram.relay.agent`.
- Android timed mute: today it also becomes indefinite on the server; the same `/v2/mute-until` call.

---

## Acceptance flows

Standard invariants apply (a change changes exactly that setting; Undo restores exactly it; back/cancel changes
nothing; survives relaunch). Setup uses the dev bot `relaybrowser` (mmdev `agent-browser`) in the person's DM, or the
runner's `seed` sending the same `ui_*` command the bot sends (SETUP); what the person does is real input.

**AC-SET-F1 (theme).** The agent sets `appearance.night_mode` true while the person is on the chat list → the app
turns night at once and the toast «Виталик изменил: Ночной режим → Вкл · Отменить» appears above the tab bar → still
true: Settings ▸ Оформление shows Night Mode on; after killing and relaunching the app it is still night.
(`agent-control/set-night-mode`)

**AC-SET-F2 (Undo).** Right after F1 the person taps «Отменить» → the theme returns to day → still true: the toast is
gone, no second toast, Night Mode off in Settings, still off after relaunch; the bot's next `relay_settings_get`
reads false. (`agent-control/set-undo`)

**AC-SET-F3 (show).** The person taps the toast's text → Settings ▸ Оформление opens with the Night Mode row scrolled
into view and flashing → back returns to where they were. (`agent-control/toast-opens-row`)

**AC-SET-F4 (mute for an hour).** The agent sets `chat.mute {chat: ~town-square, value: 1h}` → toast «Виталик изменил:
Town Square → Без звука на 1 час» → still true: the chat list shows the muted icon on Town Square only; its profile
says muted until <time>; the server's member `mark_unread` is `mention`; after the hour (test: `until` 2 min ahead)
the server is back to `all` and the icon is gone without opening the app. (`agent-control/mute-for-hour`)

**AC-SET-F5 (irreversible).** The agent sets `storage.clear_cache` `run` → Telegram's own «Clear Cache?» confirm
appears on the current screen → the person taps Cancel → nothing is cleared; the tool result says `declined`. Again →
Clear → the cache is cleared; result `confirmed`. Same for `account.logout` (confirm only; QA cancels).
(`agent-control/destructive-confirm`)

**AC-SET-F6 (unknown / bad).** The agent sets `appearance.nope` → `unknown_setting`, nothing on screen; sets
`appearance.text_size` to `huge` → `bad_value` with the allowed values, nothing on screen.
(`agent-control/set-unknown`)

**AC-SET-F7 (list in RU and EN).** With the app in Russian `relay_settings_list query="тёмная"` returns
`appearance.night_mode` titled «Ночной режим»; with the app in English the same query returns it titled «Night Mode».
(`agent-control/list-ru-en`)

**AC-SET-F8 (server setting).** The agent sets `notifications.push` `mention` → toast → still true: Settings ▸
Уведомления ▸ Push shows «Mentions…»; the server's `notify_props.push` is `mention`; on a second device logged in as
the same person the screen shows the same after sync. (`agent-control/set-server-pref`)

**AC-SET-F9 (open settings screen updates live).** The person has Settings ▸ Оформление open; the agent changes Text
Size → the screen's row value changes in place, no reload, no jump. (`agent-control/live-screen`)

**AC-NAV-F1 (open a thread).** The person asks in the DM «открой тред про релиз» → the thread «Релиз 2.4» opens with
its messages → ‹ Back returns to the DM where they asked. (`agent-control/nav-thread`)

**AC-NAV-F2 (message highlighted).** `to: message, post: <id>` → the post's chat opens scrolled to it, the bubble
flashes. (`agent-control/nav-message`)

**AC-NAV-F3 (settings row).** `to: settings, setting: notifications.push` → Settings ▸ Уведомления opens, the Push row
visible and flashing; the Settings tab is selected; ‹ Back goes to the Settings root. (`agent-control/nav-settings-row`)

**AC-NAV-F4 (typing → banner).** The person is typing in a chat (text in the composer) → the agent navigates
(`mode: go`) → the screen does not change, the keyboard stays, the text stays; the banner «Виталик: открыть …?» shows
at the top → tap → the target opens; the draft is kept in the first chat. Swiping the banner away changes nothing.
(`agent-control/nav-typing-banner`)

**AC-NAV-F5 (in a call → banner).** With a call running (debug `fake-call`) → banner, no jump.
(`agent-control/nav-call-banner`)

**AC-NAV-F6 (deleted thread).** `to: thread, post: <deleted root>` → nothing moves; result `not_found`.
(`agent-control/nav-deleted`)

**AC-NAV-F7 (back).** After F3, `to: back` → the screen they were on before F3 returns. (`agent-control/nav-back`)

**AC-NAV-F8 (deep link).** Tapping `relay://go?to=settings&page=appearance` in a message → Settings ▸ Оформление.
(`agent-control/deeplink`)

**AC-NAV-F9 (the agent's idea).** The bot's reply carries an «Открыть тред» link (`relay://go?to=thread&post=…`) →
nothing moves until the person taps it → the thread opens. (`agent-control/nav-suggest`)

**AC-NAV-F10 (Вернуться).** After AC-NAV-F3 the toast «Виталик открыл: Уведомления · Вернуться» shows → tap
«Вернуться» → the screen they asked from is back. (`agent-control/nav-return-toast`)

**AC-SCR-F1 (what screen).** On Settings ▸ Уведомления, `ui_screen` → `kind: settings, page: notifications`; in a
thread → `kind: thread` with its root post id and title; on iPad split view → `split.master` = chat list,
`split.detail` = the open chat. (`agent-control/screen`)

**AC-ANY-F1 (open from the tab bar).** The person taps the round agent button left of the tab bar → a sheet at
~55–60 % with the agent's last topic, its messages and the composer; the strip «Контекст · Чаты» above the composer;
the chat list visible above the sheet → still true: the chat list unchanged after ✕. (`agent-control/sheet-open`)

**AC-ANY-F7 (ask about a message).** Long-press a message in a channel → «Спросить Виталика» → the sheet opens with
«Контекст · <the message's first words>» → send «что это значит?» → the bot's note has that post id.
(`agent-control/sheet-from-message`)

**AC-ANY-F8 (attach menu and search).** In a chat, 📎 → the «Виталик» tab opens the sheet; in chat search, type «как
выключить звук» → the first row «Спросить Виталика: "как выключить звук"» → tap → the sheet with the text in the
composer. (`agent-control/sheet-entries`)

**AC-SET-F10 (change card).** With the sheet in front, «включи ночной режим и сделай текст крупнее» → one card in the
dialog with two rows (before → after), [Показать] [Отменить все]; no toast → «Отменить все» → both revert, the card
rows struck through «Отменено» → still true: after relaunch the card still shows «Отменено» and the settings are the
old ones. (`agent-control/change-card`)

**AC-ANY-F9 (one indicator).** The agent works while the sheet is minimized → the bar shows «выполняет…» and its
ring; no violet strip at the top → expand and close the sheet with ✕ → the strip appears as in rc-1.
(`agent-control/one-indicator`)

**AC-ANY-F2 (send from Settings).** On Settings ▸ Уведомления, open the sheet (minimized bar or entry), type «что это
за настройка?», send → the message appears in the sheet; the bot's turn note has «wrote from: Settings ›
Notifications» (Hermes `context.jsonl`) → the bot answers about notifications → still true: closing the sheet shows
Settings ▸ Уведомления unchanged. (`agent-control/sheet-context`)

**AC-ANY-F3 (minimize everywhere).** Swipe the sheet down → the bar «Виталик» at the bottom → open a chat, a thread,
Settings ▸ Оформление, the browser: the bar is there on each, nothing covered (the input panel sits above it) → tap
→ the sheet expands on the same topic, draft kept → ✕ on the bar → gone everywhere, and after relaunch.
(`agent-control/sheet-minimize`)

**AC-ANY-F4 (voice).** In the sheet, hold the mic, record, release → the voice message is sent to the agent's topic.
(`agent-control/sheet-voice`)

**AC-ANY-F5 (navigate from the sheet).** In the sheet «открой настройки уведомлений» → the sheet minimizes, Settings ▸
Уведомления opens. (`agent-control/sheet-navigate`)

**AC-ANY-F6 (switchable).** Settings ▸ … ▸ «Агент на любом экране» → «Строка» → the idle strip appears on every screen
and opens the sheet; «Выкл» → no bar, no strip, entries gone. (`agent-control/anywhere-switch`)

Edges, each in a flow above or its own scenario:

- **Two devices** (iPhone + iPad, same person, both foreground): only the one used last runs the command; the other
  shows nothing (`agent-control/two-devices`). One in the background: the foreground one runs it.
- **Offline**: Relay closed / in background on every device → the bot gets `client_unavailable` within the ack window
  and says so; nothing happens on reopening (`agent-control/offline`). Network down on the device mid-set: the setting
  either applied (toast) or not; the bot's result says which or `unknown`.
- **Old app**: a Relay without `app_control` → `unsupported`, the bot answers with where the setting is.
- **RU and EN**: toast, banner, chip, the registry titles follow Telegram's language setting.
- **iPad split view**: navigation opens chats in the detail column, settings in the master; the sheet is a form sheet;
  `ui_screen` reports both columns (`agent-control/ipad`).
- Light/dark (the toast and banner follow the theme — including right after the agent changed it), Dynamic Type AX,
  iPhone 17e small screen, keyboard (the composer in the sheet never covered).

## Things this could break

Settings screens (every setter is shared code: run `settings` area), theme switching mid-screen, the in-app
notification banners (the container is shared), deep links (`relay://` order: agent activity, `go`, server links,
settings), the status strip (rc-1; option B reuses it), minimized browser tabs (they share the minimized bar), the
browser's command lane (new fast lane next to `page_text`), Live Activity, bot topics (the sheet opens topics), the
context props on posts to bots, chat mute and the notification sync, iPad split layout.

## Testability

Identifiers (`accessibilityIdentifier`, localized label, button trait):

- `relay-agent-toast` (the toast), `relay-agent-toast-undo` (its Undo), `relay-agent-nav-banner` (banner, tap opens)
- `relay-agent-entry-tabbar` (the round agent button left of the tab bar), `relay-agent-entry-message` (message
  context-menu item), `relay-agent-entry-attach` (the attach-menu tab), `relay-agent-entry-search` (search row)
- `relay-agent-change-card` (the card bubble), `relay-agent-change-show`, `relay-agent-change-undo` (its buttons),
  `relay-agent-back-toast` + `relay-agent-back-toast-action` («Вернуться»)
- `relay-agent-sheet-close`, `relay-agent-sheet-more` (⋯) and its items `relay-agent-sheet-open-chat`,
  `relay-agent-sheet-new-topic`, `relay-agent-sheet-clear-context`
- `relay-agent-sheet` (the sheet container), `relay-agent-sheet-chip` + `relay-agent-sheet-chip-remove`,
  `relay-agent-minimized` (the bar), `relay-agent-minimized-close`
- Settings: `relay-settings-agent` (the «Агент» page row), `relay-settings-agent-bot`, `relay-settings-agent-anywhere`,
  `relay-settings-status-strip`, `relay-settings-live-activity`, `relay-settings-live-activity-lock`,
  `relay-settings-hub-suggestions`
- Debug remote (setup only): `agent-control do=cmd action=ui_settings_set args={...}` runs a `ui_*` command locally as
  if the plugin sent it (for scenarios without the dev bot); `do=state` dumps the last command, the registry count,
  the screen descriptor and `busy()`.

### Not tapped, because

- The tab-bar button's long-press (opens with the mic recording): the simulator has no microphone input; the
  long-press is asserted to start recording UI, and the recording itself is covered by AC-ANY-F4's mic button.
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

## Review and decisions

(Fable's review and what changed: below.)
