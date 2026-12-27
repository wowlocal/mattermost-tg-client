# Relay browser v2: the recommended configuration (plan, 2026-12-12)

Status: **plan, draft 2** (after the Fable review, 2026-12-12: "Review and decisions" at the end wins where the two differ).
Owner: "take recommended option". Process: plan → Fable review → implement, phase by phase; **iOS first**, Android
follows each phase after iOS is released.

Branches: iOS `relay/browser-v2` (worktree `~/Developer/relay-calls-integration/ios-browserv2`, from
`relay/agent-progress-2` @ `5db8499806`), Android `relay-browser-v2` (worktree
`~/Developer/relay-android-wt/browser-v2`, from `relay-agent-progress-2` @ `7d4555247`).

Design source: `~/prototypes/relay-browser-lab/research.md` (findings F1–F11, ranked improvements), the lab
`index.html?preset=rec`, and the gallery's «★ Рекомендуемая конфигурация» (`screens/png/rec-*`, `start-relay-*`,
`ba-*`). **The `rec-*` screens are the acceptance reference**, phase by phase (see "Acceptance per phase": every `rec-*`
shot has Phase 2's bottom bar and full dock, and the chat shots Phase 3's island, so Phase 1 matches only the parts it
ships).

## The target (recommended preset)

| # | Piece | Phase |
| --- | --- | --- |
| 1 | Address bar at the bottom, collapsing on scroll to a host capsule; minimal buttons ‹ · address · tabs · ⋯ | 2 |
| 2 | Agent **dock** above the bar: the page gets shorter instead of covered; the current step in the chat's words, the last steps under it | 1 (docking, step) → 2 (full dock) |
| 3 | Cursor with a label on the element being tapped; soft edge glow while the agent drives | 1 (label) → 2 (cursor, glow) |
| 4 | The person's tap or typing on the page pauses the agent; «Продолжить» resumes | 1 |
| 5 | "Needs you": the dock turns orange («Ваш ход», «Готово» / «Не могу»), spotlight on the target field, scrolled above the dock; Russian strings with English | 1 (spotlight, strings, room) → 2 (orange dock) |
| 6 | Risky steps (payment, sending, publishing) get a confirmation sheet: site, amount, what will happen | 2 |
| 7 | One tab overview grid: agent pages, background tabs, the person's pages; phone/cloud label; status badges | 3 |
| 8 | One Dynamic-Island-like indicator outside the browser replaces the agent chip and the background capsule | 3 |
| 9 | Start page «Relay-хаб» instead of `about:blank` + keyboard | 1 (simple) → 3 (full) |

## Today (iOS code map)

- **Browser** (`submodules/BrowserUI`, Telegram's fork): `BrowserScreen.swift` (2138 lines). Header at the top
  (`BrowserNavigationBarComponent`, collapses to 54 pt on scroll via `scrollingPanelOffsetFraction`), the floating
  toolbar at the bottom (`BrowserToolbarComponent`). The web view's frame is set in `BrowserContentComponent.View.update`
  (`BrowserScreen.swift:2096`) → `BrowserWebContent.updateLayout` (`BrowserWebContent.swift:944`): top = header
  height, bottom = 49 + safe inset (scaled by the collapse). The address list (RECENTLY VISITED, BOOKMARKS) shows only
  while `presentationState.addressFocused` (`:434`). Relay hooks are static closures on `BrowserScreen`
  (`relayEventHandler`, `relayMinimizeOverride`, `relayOpenOffscreen`, …) and `relayFocusAddressOnAppear` (`:1797`).
- **Agent session** (`submodules/RelayAgentSession`, Telegram-free core + `RelayAgentSessionRelay` adapter):
  - `AgentBrowserBar.swift`: `RelayAgentBrowserBar` (a floating dark strip, `showBar` pins it 64 pt above the safe
    area **over** the page: `AgentBrowserSession.swift:1912`), `RelayAgentBrowserCover` (swallows touches while a
    command runs; a touch shows the hint "… is working — tap Take over to help", `:1880`).
  - `AgentRequestCard.swift`: the hand-over card **over** the page (top or bottom half, draggable, collapsible),
    shown for a watched offscreen page (`AgentBrowserSessionOffscreen.swift:1148`); offscreen off, the bar shows the
    hand-over itself.
  - `AgentPresence.swift`: the chip (offscreen), the edge glow for needs-you, the task list.
  - Activity: `AgentBrowserExecutor` calls `host.agentActivity("Tapping …")` (English, `AgentBrowserExecutor.swift:169-321`)
    → `AgentBrowserSession.agentActivity` → `task.bar.update(activity:)`, `task.activity` (the chip).
  - Every Relay agent string is hard-coded English (bar, card, cover, chip, list, sheets).
- **Page script** (`submodules/RelayAgentBrowser`): `Vendor/PageScript.swift` `NS.highlight(target, accent, label)`
  draws the 2 pt ring in a fixed overlay (`:1020`; the label argument is ignored); `PageScriptObserve.swift:790`
  `highlightAt` for `tap_at`.
- **Progress data**: posts with `props.relay_progress` (Hermes plugin `progress.py`, phrase map `_W`, `say` narration)
  are stored with `RelayProgressMessageAttribute` (`TelegramCore/Sources/Mattermost/`, the raw props JSON in `props`)
  and parsed by `RelayProgressProps` (`MattermostSyncCore/Agents/AgentProgressBlock.swift`).
- **Start**: the Apps tab's Browser tile (`RelayApps/RelayAppsTabController.swift:165`) and the drawer
  (`RelayAppsDrawerRelayHost.swift:118`) push `BrowserScreen(.webPage("about:blank"))` with
  `relayFocusAddressOnAppear = true`.
- **Background tabs / indicator**: `RelayAppsCore/RelayAppBackgroundTabs.swift` (the capsule and its list),
  `RelayAgentSessionRelay/RelayAgentBackgroundTabs.swift`.
- **Cloud**: `AgentBrowserSessionCloud.swift`, `BrowserUI/RelayBrowserCloudLease.swift` ("Use here" strip).

Android map (for the port; `relay-agent` core JVM, `relay-agent-android` views without resources, host in
`TMessagesProj/.../relay/agent`): `AgentBar.java`, `RequestCard.java`, `AgentCover.java`, `AgentPill.java`,
`EdgeGlow.java`, `RelayAgentUi` (bar on `viewer.sheet.windowView`; `placeAboveKeyboard` / `insetWebView` already
end the WebView above a bottom-docked card), `RelayAgentPresence`, `RelayBrowserHost.openBrowserTile` (`about:blank`
+ `relayOpenAddress`), `ArticleViewer` (address at the top, no bottom toolbar), `AddressBarList`, `BrowserHistory`,
`BrowsingContext` (30 visits), `Executor.java` (English activity), JS ring in
`assets/relay-agent/page-script.js:939`. The app forces English (`LocaleController.relayKeepOnlyEnglish`,
`docs/relay/LOCALIZATION.md`), and `relay-agent-android` has no `res/`.

## Shared decisions

**D1. Language of the agent chrome.** The agent's strings follow **the conversation's language**, not the system
language: the person writes Russian to Виталик, so the dock, card, cover, chip and sheets are Russian; an English
conversation gets English. Source, first that answers: the task's latest `relay_progress.lang` (the plugin's
`detect_lang`), else Cyrillic letters in the task's own texts (hand-over message, task title), else the device's
first preferred language (`ru*` → ru), else en. One table of strings per platform (`AgentStrings`, ru + en), no
Telegram localization machinery: the RelayAgentSession core and `relay-agent-android` cannot use it, and Android's
app-wide English policy stays untouched (the strings are the bot conversation's, like the bot's own messages).

**D2. One sentence everywhere.** The current step reads exactly like the chat's progress line:
- **The device's own step** for the command it runs: a Swift/Java copy of `progress.py`'s browser templates (`_W`:
  open, tap, hover, type/type_in, select, scroll, press, back, read, hand_over, eval, …, both languages, same
  quoting and same secret-field rule for typed text) and icons. A shared vector file
  (`tools/hermes-relay-browser/tests/phrase_vectors.json`, generated from `progress.phrase`) is checked by the
  Python tests and by the Swift (and later Java) tests, so the three cannot drift.
- **The agent's narration** (`say`, `relay_task_update(progress:)`): the task's channel's latest post carrying
  `relay_progress` (local DB, `RelayProgressMessageAttribute.props`, parsed with `RelayProgressProps`): when its
  `current` is a note (💬) newer than the device's last step, it is the headline; its non-quiet `steps` are the
  dock's history. No plugin or wire change for this.
- The executor reports a **structured** activity (`AgentActivity`: kind, element label, typed text, value, host,
  title, purpose) instead of an English sentence; the session renders it in the task's language. The cursor label,
  the dock, the chip/island and the task list use the same rendered line.

**D3. Where the dock lives.** A new `BrowserScreen` API, a *bottom accessory*:
`public var relayBottomAccessory: (UIView & RelayBrowserAccessory)?` with `preferredHeight(width:)`. BrowserScreen
owns its frame (CLAUDE.md "View frame ownership"): `BrowserContentComponent` adds its height to the content's bottom
insets, so `BrowserWebContent` makes the **web view shorter** (not a content inset: fixed-position page elements
such as cookie banners and sticky checkout buttons must also move up, F1), and the accessory is laid out directly
above the toolbar (above the safe area when the toolbar collapses; above the keyboard while one is up). A height
change calls `relayAccessoryHeightDidChange()` (animated relayout). `AgentPageHost` gains
`agentPageSetAccessory(_:)` (default: none → the old overlay; used by `AgentPersonPage` / `RelayAppScreen`).

**D4. Touch pauses.** "Pause" is today's **Take over** (`takeOver(task)`: the bot's commands are refused with
`person_in_control` and counted; giving back tells the bot to re-read the page). Triggers: a tap on the cover while
a command runs (it interrupts the command: `agentInterruption` → "the person took the page over"), and, between
commands while the task is driving (a command ended < 20 s ago, no hand-over, the page shown), a **tap** on the web
view (a `UITapGestureRecognizer` that never cancels touches; pans, pinches and scrolls do not pause). Typing starts
with a tap, so it is covered. The dock then reads «Страница у вас · Виталик ждёт» with «Продолжить» (= give back).
The cover's hint goes away. Not paused: a bot app (`agentPageApp`), a page the person already holds.

**D5. "Needs you" = hand-over.** Same plumbing (`hand_over`, `finishHandOver`, `declineHandOver`); only the surface
changes: the dock (not a card over the page), the target spotlighted (orange ring + dim around it, page script) and
scrolled into the shortened web view, so above the dock by construction.

**D6. Favourites storage (iOS).** Relay's own list per account, `applicationSpecificPreferencesKey(1004)`
(`RelayBrowserFavorites`: ordered `[{url, title}]`, ≤ 24), local only. Seeded once from the account's top visited
hosts; edited by «В избранное» in ⋯ (Phase 1) and the start page's «Изменить» (Phase 3). Telegram's bookmarks
(Saved Messages links) stay as they are.

**D7. Pure logic in a macOS-testable package.** New SwiftPM package `submodules/RelayBrowserKit` (Foundation only,
iOS 15 + macOS 13; Bazel `swift_library` `//submodules/RelayBrowserKit`): `AgentStrings`, `AgentStepPhrase`,
`AgentLanguage`, the dock state reducer, the start page model (sections, live-task rows, favourites, recent sites,
later chat links and typing suggestions), the confirm summary. Tested with `swift test` **on Mojo**
(`tools/relay-browser-kit-test.sh`, which copies the package into a throwaway Git repo so the whole iOS tree is not
shipped). UIKit views stay in `RelayAgentSession` (tested on the simulator via `xcodebuild test`, and visible in the
Relay Lab).

## Phase 1: quick wins (releasable alone)

### 1.1 Room under the hand-over UI; the target above it
- BrowserUI: `relayBottomAccessory` (D3) in `BrowserScreen` + `BrowserContentComponent` (`hasBottomPanel` path and
  the tablet path), keyboard-aware (the accessory rides above the keyboard; the web view's bottom follows it).
- RelayAgentSession: a `RelayAgentDock` container view (Phase 1 content: the bar's row, or the request card's body)
  becomes the page's accessory via `agentPageSetAccessory`. `showBar` / `showRequestCard` put their view into the dock
  instead of `container.addSubview`; the request card's docked form drops the drag and top placement (no longer
  needed: nothing covers the page). Offscreen-off pages and watched offscreen pages both dock.
- The hand-over target: `pointAtHandOverElement` scrolls it into view **after** the dock's relayout (the web view
  is shorter by then), then spotlights it (1.4).

### 1.2 The current step in the bar
- `AgentBrowserExecutor`: `agentActivity(AgentActivity)` (structured) replaces the English strings; the session
  renders it via `AgentStepPhrase` in the task's language (D1, D2). The bar's title becomes the step
  («👆 Нажимаю «В корзину»…»), its subtitle «Виталик · DNS · корзина · на телефоне» (bot · task · where).
- «</> Always allowed to run code on …» moves off the bar into a long-press menu on the dock (a permission, not a
  status).
- Narration from `relay_progress` (D2): the coordinator (`RelayAgentSessionRelay`) watches, for each live task, the
  task channel's peer (`MattermostSync.taskTopic(accountId:channelId:rootPostId:)` → peer) for the newest message with
  `RelayProgressMessageAttribute`, parses it, and hands `(current, steps, lang, state, updateAt)` to the session
  (`AgentBrowserSession.updateProgress(taskKey:…)`). Throttled to one parse per post update.

### 1.3 Russian agent strings
- `AgentStrings` (RelayBrowserKit) for every agent string in `RelayAgentSession` (bar, card, cover accessibility,
  chip, task list, consent and eval sheets, cloud strip texts that the session owns) and the BrowserUI Relay strings
  that are Relay's own (cloud "Use here", the start page). Key terms: Готово, Не могу, Стоп, Взять управление,
  Продолжить, Страница у вас, Ваш ход, Нужны вы, Разрешить один раз, Отклонить, на телефоне, в облаке.
- Bot texts (the hand-over message) are shown as written; only Relay's chrome is translated.

### 1.4 Spotlight in "needs you"
- Page script: `NS.spotlight(target, label)` (orange `#FF9500` ring, a dim around it with `box-shadow: 0 0 0 200vmax
  rgba(0,0,0,.35)`, `pointer-events: none` everywhere, so the page stays usable) and `NS.clearSpotlight()`; it follows
  the element on scroll/resize (rAF while shown). Cleared when the hand-over ends or the next command runs; the dim
  (not the ring) fades out at the person's first focus inside the target.
- `AgentPage.spotlight(index)` / `clearSpotlight()`; used by `pointAtHandOverElement`.

### 1.5 A label next to the element ring
- `NS.highlight(target, accent, label)` draws the label pill above the ring (below it when the ring is at the top
  edge; clamped to the viewport), purple `#7B61FF` like the lab; `highlightAt` likewise. The executor passes the
  rendered step («Нажимаю «В корзину»») for click, hover, type, select, scroll_to, tap_at. No label for typed text
  into a secret field (D2's rule).

### 1.6 Touch pauses the agent
- D4. `RelayAgentBrowserCover.onTouch` → `takeOver(task)`; a pausing tap recognizer installed on the task's web view
  while the task drives (`showBar`), removed with the bar. The bar's person-has-page state shows «Продолжить»
  (Take over's paused form) or «Готово / Не могу» (hand-over). One haptic (light) on pause.
- Strings: «Страница у вас», «Виталик ждёт, пока вы не продолжите», «Продолжить», «Стоп».

### 1.7 A simple start page
- `BrowserScreen.relayStartPage`: when the shown page is `about:blank` and the address field is not focused, the
  screen shows a view from `BrowserScreen.relayStartPageFactory` (set by the coordinator) between the header and the
  toolbar, covering the blank web view. It disappears on the first navigation; it comes back on `about:blank`.
- Content (`RelayStartPageView` in RelayAgentSession, model in RelayBrowserKit): «Сейчас идёт» (live agent tasks:
  bot, task, state «Нужны вы» / «работает» / «ждёт», **Открыть** = watch / show the page; background tabs with
  their state; horizontal cards), «Избранное» (D6, letter tiles in a 4-column grid; long-press: «Убрать»),
  «Недавние» (Telegram's recently visited links + Relay's visits, deduplicated by host, ≤ 6 rows), and a bottom
  field «Поиск или адрес» that opens the address bar (top in Phase 1). Empty sections are hidden; with nothing at all
  only the field and one line show.
- The tile and the drawer stop setting `relayFocusAddressOnAppear`: **no keyboard on open** (F11).
- «В избранное» / «Убрать из избранного» in the browser's ⋯ menu.

### Phase 1 not included
Bottom bar, cursor glyph, glow, the orange dock form, confirm sheet, tabs, island, chat links, ask chips, typing
suggestions. Close ≠ stop (research #5) is a candidate for Phase 2.

## Phase 2: bottom bar, dock, cursor and glow, confirm sheet

### 2.1 The bottom collapsing bar (BrowserUI)
- A Relay chrome mode on `BrowserScreen` (`relayBottomChrome`, on for every Relay browser): the header's controls move
  into one bottom bar `‹ · [🔒 host] · ⧉ · ⋯` (`RelayBrowserBottomBarComponent`, Liquid Glass capsule like the
  toolbar). The top keeps only the status-bar backdrop (and the cloud strip). Scrolling down collapses the bar to a
  host capsule (with the agent's dot while it drives); scrolling up or a tap restores it (reuse
  `scrollingPanelOffsetFraction`).
- The address field edits at the bottom, above the keyboard; the address list opens above it (bottom-anchored list).
- ⋯ menu (lab `rec-menu`): Свернуть в чат · Закрыть · A− 100% A+ · Найти на странице · Режим чтения · Поделиться ·
  Открыть в Safari · Перенести в облако / На телефон · В закладки · Сохранить в Файлы · Очистить историю.
- Close on an agent page asks «Свернуть / Остановить задачу» (F6).
- Swipe-down-to-minimize stays (the gesture area is the top of the sheet).

### 2.2 The dock
- `RelayAgentDock` grows into the lab's panel: grabber; avatar with state; headline (the step, «Ваш ход», «Страница у
  вас», «✓ 9 шагов · 4 мин»); subtitle «Виталик · Запись МИД · Минск · на телефоне / ☁ в облаке»; the last 4 non-quiet
  steps (from `relay_progress` + the device's own); buttons by state:
  - driving: ✋ (Take over) and ■ (Stop); long-press: Stop and forget, the code grant line;
  - needs you (orange, `#FF9F0A` tint): the bot's message, «Готово» / «Не могу», ■;
  - person has the page: «Страница у вас», «Продолжить» / «Вернуть»;
  - done: the summary and the result text (the progress post's state `done` + the bot's answer), «Закрыть» / «В чат».
- Collapsible to one line by the grabber; the web view follows its height (D3).

### 2.3 Cursor and glow
- Page script: a pointer glyph (SVG arrow) that moves to the target's centre before the tap (200 ms ease), with the
  label pill (1.5) beside it; a ripple on click.
- Native: a soft edge glow around the page while the agent drives (purple `#7B61FF`, 3 pt, breathing), orange while it
  needs you; on the browser's content view, under the dock. Reuse `AgentPresence`'s glow drawing.

### 2.4 The confirmation sheet
- New verb `confirm` (wire v2, blocking with the person's answer): args `title`, `site` (checked against the page's
  host, shown as the real host), `rows` [{label, value}] (≤ 6), `effect` (what will happen), `kind`
  (checkout | choose | send | publish | delete). The device shows `AgentConfirmSheet` (lab `rec-dns-6`, `rec-profi-5`):
  «Виталик спрашивает · dns-shop.ru», the title, the rows, «Что произойдёт: …», «Отклонить» / «Разрешить один раз».
  Result `{ok: true, approved: bool}`; the person away → the same attention path as a hand-over. Timeout = the
  plugin's max wait.
- Server plugin: no change if `validAction` accepts it (format check); otherwise add it. Hermes plugin:
  `client_browser_confirm` + the skill's three tiers (free steps; confirm before checkout, choosing, sending,
  publishing, deleting; payments and logins stay hand-overs). Deployed on mmdev's dev bot only.

## Phase 3: tabs, island, Relay-хаб

### 3.1 The tab overview
- `RelayTabOverviewController` (RelayAgentSessionRelay, presented from the bar's ⧉): a grid of cards in three groups,
  «Задачи агента» (live agent tasks: thumbnail from `AgentBrowserSessionSnapshots`, badge «Нужны вы» / «Виталик ·
  ждёт» / «работает», phone/☁), «Фоновые» (`RelayAppBackgroundTabs`: ▶ / ⏸, «DHL · 30 мин»), «Ваши» (Telegram's
  minimized browsers: `MinimizedContainer` items that are `BrowserScreen`s). ✕ per card, «Стоп» for agent tasks, «+»
  (new start page), «Готово». Footer «Виталик · 2 · фон · 2».
- Opening a card: watch the agent page / show the background page / maximize the minimized browser.

### 3.2 One indicator
- `RelayIsland` (top centre, under the status bar, like the lab): compact (avatar with a spinner, the step's icon, ▶N
  background tabs) and expanded for needs-you («Нужны вы · Запись МИД · Минск», the message, «Открыть»). It replaces
  the agent chip (`AgentPresence` chip/stack) and the background capsule (`RelayAppBackgroundTabs` indicator); their
  menus move to the island's long-press and the tab overview.

### 3.3 The full Relay-хаб
- «Из ваших чатов»: recent link messages across chats (local DB: `engine.messages.searchMessages(location: .general,
  tags: .webPage)` or the per-peer `.webPage` tag views of the top 30 chats), with who and which chat, ≤ 5 rows,
  «Все» opens a list.
- «Попросить Виталика»: chips from the default bot's skills for the sites in favourites and recents (static per site
  kind for now: shop → «Собрать корзину», «Найти дешевле»; tracking → «Проверить статус»); a chip opens the bot's
  chat with the request typed in (not sent).
- «Приложения»: the user's apps (`RelayAppsManager`), small icons.
- Typing suggestions (bottom field): sites (favourites, frequent) → agent actions for that site → chat links → web
  search (lab `start-relay-typing`).
- «Изменить» for favourites (reorder, remove).

## Interplay

- **Cloud hand-off**: a task in the cloud keeps its dock on the person's page («☁ в облаке» in the subtitle, «На
  телефон» = today's Bring Back); the cloud strip stays above the page (it is part of the web content). The
  `relay_progress` feed is the same; the device's own steps are absent while the cloud runs commands.
- **Offscreen pages**: staged pages have no dock (not shown); watching a page shows it docked. The chip (Phase 1–2)
  and the island (Phase 3) use the same rendered step.
- **Background tabs**: start page «Сейчас идёт» and the tab overview list them; the capsule stays until Phase 3.
- **Agent progress**: read-only consumer of `relay_progress`; no change to the Hermes plugin for Phase 1. Phase 2
  adds `client_browser_confirm` (plugin 0.26.0) and the skill text.
- **Bot apps** (`RelayAppScreen`): no dock (as today no bar); the person page (`relay.browse`) keeps its overlay bar,
  with the new strings.

## Risks

- **The Telegram BrowserUI fork** is large and stateful (component tree, collapse fractions, minimized container,
  iPad full-width, instant view, documents). Phase 1 touches only the content insets and adds two optional views;
  Phase 2's bottom bar is the riskiest change and stays behind `relayBottomChrome` (a debug toggle to fall back).
- **iPhone Duo** (`CLAUDE.md`, `docs/iphone-duo-layout.md`): the dock and the bottom bar are bottom panels and span the
  strip with `bottomEdgeSideInsets()`; the start page's content keeps to the band. Check on the Duo simulator.
- **Keyboard**: the dock must ride above the keyboard while the person types on the page (sign-in during a
  hand-over); the web view shortens with it, and WebKit's own keyboard scroll must not fight the relayout. The start
  page must never raise the keyboard by itself.
- **Pausing by accident**: a tap meant to dismiss a popup pauses the bot. Mitigation: a clear state in the dock, one
  tap to resume, the bot is told only "person in control" (it waits, as with Take over today).
- **Web view resize**: a resize triggers the page's resize handlers and may re-layout; the dock height changes only
  on state changes (not on every step: a fixed one-line headline in Phase 1).
- **Progress feed costs**: a history view per live task's channel; bounded to live tasks (≤ 3) and the newest 20
  messages.
- **Wording drift** between `progress.py` and the device copies: the shared vector file (D2).

## Tests

- **RelayBrowserKit** (`swift test` on Mojo): strings tables complete in both languages; language resolution;
  phrase vectors (shared with `progress.py`'s tests); dock reducer (driving → needs you → person has → done);
  start page model (sections, empty states, dedup, favourites seed); later confirm summary and suggestion ranking.
- **RelayAgentSession** (`xcodebuild test` on the iOS simulator here): touch pause (cover tap and the between-commands
  tap → `takeOver`, scroll does not), the dock content per state, the hand-over → spotlight call order, strings in
  ru/en; the existing suites (HandOverDecline, DrivingTap, Offscreen, Task) stay green.
- **Python**: `progress.py` phrase vectors test (generate + check).
- **Smoke on the simulator** (Relay debug build, the reused sim "Relay Agent Browser iPhone" 50C89706, mmdev, carol):
  `tools/relay-agent-browser-smoke.py` (existing modes) plus a `--v2` mode that drives the scenarios of the `rec-*`
  shots against local fixture pages (DNS cart, МИД captcha + calendar, plati/digiseller form, Profi): open, click
  with label, hand-over with spotlight, touch pause/resume, start page. Then one real-model run with the dev bot
  `relaybrowser` (MИД-like fixture). Screenshots side by side with the `rec-*` PNGs.
- **Duo** check of the dock and the start page on the Duo simulator.

## Build and test logistics

- Mojo (Thunderbolt, Command Line Tools only, no iOS SDK): RelayBrowserKit `swift test`, Python tests, Go tests of the
  server plugin. Android JVM tests (`relay-agent`, `relay-mattermost`) when Android starts.
- This Mac mini: one iOS simulator Bazel build at a time (`build-browserv2-sim.sh`, modelled on
  `build-newera-sim.sh`); `xcodebuild test` of the RelayAgentSession package; Android Gradle only with
  `--no-daemon --max-workers=1`, never two heavy builds at once. mbp-128 is offline.

## Android port (after each iOS phase ships)

- Phase 1: `AgentStrings` (Java, ru/en) in `relay-agent` (the session renders), `AgentStepPhrase` (vectors shared),
  structured `Executor` activity; dock = the bar and the request card docked under the WebView
  (`RelayAgentUi.insetWebView` generalized to the bar too); cover tap → `takeOver`; a tap listener on the WebView
  container between commands; JS spotlight + label in `page-script.js`; start page view instead of `about:blank`
  address mode in `RelayBrowserHost.openBrowserTile` (favourites in `SharedPreferences relay_global`, recents from
  `BrowsingContext` + `BrowserHistory`, live tasks from the session).
- Phase 2: the bottom bar in `ArticleViewer` (`BOTTOM_ACTION_BAR`-style Relay bar), dock states, cursor/glow, confirm
  card. Phase 3: tab overview over Telegram's minimized-sheet strip, the island in `PresenceLayer`, the full hub.

## Review and decisions (Fable, high effort, 2026-12-12)

21 findings. Accepted unless marked. This section is the plan where it differs from the text above.

**Accepted, changing Phase 1**
1. *A tap on the cover must stop the act, not only the next command* (blocker). The executor checks
   `host.agentInterruption()` after reveal/highlight and **before acting** (click, tap_at, hover, type, select,
   set_checked, press, scroll, back/forward/reload, eval) and returns `person_in_control` "the person took the page
   over before you acted; nothing was done". The cover stays up until the command returns (it then drops because the
   person has the page).
2. *Keyboard design* (blocker for 1.1). Decided: the accessory is hidden while the browser's own fields own the
   keyboard (address field, find in page: `addressFocused` / `isSearching`). While the page's field owns it, the
   accessory rides above the keyboard and the web view ends at the accessory's top (so the web view shortens for the
   keyboard **only while an accessory is shown**: a resize like Android Chrome's, which sites already handle; with no
   accessory WebKit's own avoidance is untouched). The page script re-reveals `document.activeElement` after the
   resize.
3. *The inset maths* goes into one pure function, `BrowserChromeInsets` in RelayBrowserKit, with a table test on Mojo:
   with an accessory of height A the web view's bottom inset is `A + max(bar, keyboard, safe)` where
   `bar = (49 + safe) · (1 − f)` (f = the collapse fraction), and `customBottomInset = 0`; with A = 0 every value is
   today's expression exactly (the 128 pt near-bottom rule included).
4. *Scroll after the resize*: the page script waits for `innerHeight` to change (≤ 500 ms) before `scrollIntoView`
   (centre), and runs again when the dock's height or the keyboard changes.
5. *Accidental pauses*: a **tap** recognizer on the cover (pans, scrolls and pinches never pause; the cover lets a pan
   end without effect); between commands the web view's tap recognizer pauses while the task is **live** (a command
   within `keepAwakeGap`, 180 s; not the 20 s of draft 1), never while a consent or eval prompt is up, never on a bot
   app or a page the person already holds. `person_typing` stays as the backstop for a field typed into mid-command.
6. *Soft pause*: a command that arrives while the person paused by touch (not a hand-over) is **held up to 15 s**
   (within its own deadline) and runs if they tap «Продолжить» in time; otherwise refused as today. The device's
   bot-facing texts say "Resume" instead of "Give back"; the plugin's (`__init__.py:505, 859`) change with Phase 2's
   plugin release.
8. *No progress feed in Phase 1*: commands carry no `root_id`, so the channel's latest progress post cannot be tied to
   a task. Phase 2 adds `root_id` and the progress turn id to the command (plugin), then the dock's history.
9. *Language*: task chrome uses the conversation language **latched per task** (the first of: the hand-over message,
   the task title, the bot's first progress `lang`, the person's remembered conversation language, the device). Chrome
   with no conversation (start page, ⋯ items) uses the remembered last conversation language, else the device's. An
   explicit setting (auto / ru / en) is left to the owner (open question). `accessibilityLanguage` is set on the
   views. Android keeps its English-only app chrome; only agent chrome follows the conversation.
10. *Tools that match English*: `debugText` stays; tests and smokes are English conversations, so their strings stay
    English; a DEBUG `AgentBrowserSession.languageOverride` pins them; new checks key on accessibility identifiers.
11. *Start page gaps*: the tile keeps focusing the address field when no start page factory is installed; the start
    page never shows over an agent's page (task-owned or `relayHeadless`); it takes the Telegram theme (a palette
    passed in, light and dark); Share, Add Bookmark and Open in Safari are not offered on `about:blank`; no bottom
    field in Phase 1 (the address bar is at the top until Phase 2).
12. *Data*: recent sites come from `RelayBrowsingContext` visits filtered by `isPersonsOwn` (not Telegram's recently
    visited list, which records agent pages too). **Favourites start empty** (no seeding). In Relay the ⋯ item "Add
    Bookmark" becomes «В избранное» / «Убрать из избранного» (one concept). Key 1004 confirmed free.
14. *Phase boundaries*: **close ≠ stop moves into Phase 1** (✕ on a page an agent drives asks «Свернуть / Остановить
    задачу»). Phase 2's ⧉ opens today's task list until Phase 3; «Перенести в облако» is cut (only «На телефон» for a
    cloud page); `relayBottomChrome` applies to web pages only (Instant View, PDF and markdown keep Telegram's chrome);
    swipe-to-minimize without a header is an owner question.
15. *Acceptance per phase* (below). iPad: top chrome stays at regular width; the dock has a 520 pt maximum width.
16. *Duo*: the dock is a panel that grows upward, so it keeps the band (the web view's width); only Phase 2's bar row
    spans the strip.
17. *Order inside Phase 1*: 1a (strings, step, label, spotlight, start page, close ≠ stop: no BrowserUI layout change),
    then 1b (the accessory and the pause). Released together.
18. *Spotlight*: new page-script code goes in `PageScriptExtras` (not the vendored `PageScript.swift`), inside
    `#__gep_overlay` (which settle and snapshots ignore); the label and dim are cleared before the bot's own
    `screenshot`; a target in a cross-origin frame (captcha, card iframes) gets no spotlight and the dock says the
    hand-over message only.
19. *Tests added*: the inset function, interruption before the act, the soft pause, the label/spotlight page fixtures
    (clamping, following scroll, absent from snapshots), VoiceOver (a "Pause" action on the cover). `xcodebuild test`
    never runs alongside the Bazel build.
20. *RelayBrowserKit* stays, shrunk to strings, language, the phrase copy (see 7), the start model and the inset
    function. Nothing for later phases yet.

**Partly accepted**
7. *"One sentence everywhere"*. Accepted that `say` never reaches the device and that the device should show the
   plugin's own rendered step: **Phase 2's plugin release adds `_step: {icon, text, lang}` to each command**, and the
   device shows it verbatim. **Rejected for Phase 1**: dropping the device's phrase copy. Phase 1 must work with the
   plugin running in production today (0.25.4, which I may not change), so the device renders the step itself with the
   copied templates; the vectors pin the templates, and the label drift Fable points at is closed by giving the device
   the same label the plugin parses (`text`, else `placeholder`, else `hint`, clipped at 48), not `humanLabel`.
13. *Confirm verb*: accepted as specified for Phase 2: **non-blocking**, a `PersonWait` of kind `confirm` on the
    hand-over path (attention, notification, the 24 h watcher), an `index` (the target is ringed), a named timeout, a
    hand-over fallback in the skill for clients that answer `unknown_action`; for a cloud task the device shows the
    sheet. No server change for `validAction`.

**Nits** (21): Android ring at `page-script.js:974`; `RelayBrowserAccessory` is declared in BrowserUI and the session
reaches it through `AgentPageHost.agentPageSetAccessory(_: UIView?)` (RelayAgentBrowser, UIKit only); the expanded
island must not cover the back button (Phase 3).

## Acceptance per phase

- **Phase 1** (today's top header and toolbar stay): the `rec-*` scenarios on the simulator, matching these parts:
  - `rec-dns-3` / `rec-mfa-2`: the label pill beside the ring («Нажимаю «В корзину»», «Проверяю: нужен ли код с
    картинки»); the bar under the page (not over it) with the current step and «Виталик · DNS · корзина · на телефоне».
  - `rec-mfa-4` / `rec-plati-4` / `rec-mfa-4-light`: the hand-over under the page, «Ваш ход», «Готово» / «Не могу»,
    the target spotlighted (orange ring, dim) and scrolled above it; the Confirm button visible.
  - `rec-mfa-5`: a touch paused the agent: «Страница у вас», «Продолжить».
  - `start-relay-*` (first cut): «Сейчас идёт», «Избранное», «Недавние»; no keyboard.
  - Before shots: the same scenarios on the base build (5db8499806).
- **Phase 2**: `rec-dns-2-collapsed`, `rec-menu`, `rec-dns-6`, `rec-profi-5`, `rec-mfa-7`, `rec-plati-2-cloud` and the
  full dock in every agent shot; the purple glow and the cursor.
- **Phase 3**: `rec-tabs`, `rec-mfa-3`, `rec-dns-4`, `rec-profi-3` (the island), `start-relay-*` complete (chat links,
  ask chips, typing suggestions).

## Built: Phase 1 on iOS (2026-12-12)

**RelayBrowserKit** (`submodules/RelayBrowserKit`, new; Foundation only; Bazel `swift_library` + SwiftPM; the suite runs
on Mojo with `tools/relay-browser-kit-test.sh`, swift-testing since the offload host has no XCTest):
- `AgentLanguage` (the conversation's language: `detect` mirrors `progress.detect_lang`; `resolve`), `AgentStrings`
  (every Relay agent string in ru and en: the dock, the cover, the chip and list, the consent and code sheets, the
  start page, close ≠ stop), `AgentStepPhrase` (the copy of `progress.py`'s browser wording), `StartPageModel` and
  `RelayBrowserFavorites`, `BrowserChromeInsets` (the toolbar + dock inset expression).
- `Tests/…/Resources/phrase_vectors.json`: 66 vectors generated by `tools/hermes-relay-browser/tests/phrase_vectors.py`
  from `progress.phrase`, checked by `test_phrase_vectors.py` (Python) and `PhraseVectorsTests` (Swift).

**BrowserUI** (`BrowserScreen.swift`, `BrowserWebContent.swift`):
- `relaySetBottomAccessory(_:)` / `relayBottomAccessoryNeedsLayout()`: the docked view's height (its `sizeThatFits`
  at the band's width, ≤ 520 pt) goes into `BrowserContentComponent` (`accessoryHeight`, `keyboardHeight`), the web view
  ends above it (`BrowserChromeInsets`), and the node lays the view on the web view's bottom edge. Hidden while the
  address field or find in page is open; above the keyboard while the page's field has it.
- `relayStartPageFactory`, `relayShowsStartPage`, `relayOpen(url:)`, `relayIsAgentPage`: the start page over a blank
  page (never over an agent's page), gone at the first navigation.
- `relayCloseOverride` (✕ asks first on an agent's page), `relayFavorites` (the ⋯ item «В избранное» / «Убрать из
  избранного» instead of Add Bookmark); no Share, bookmark or Open in Safari on the blank page.

**RelayAgentBrowser**: `AgentBrowserActivity` + `AgentBrowserHost.agentStep(_:) -> String` (the executor reports the
step's facts; the host words it); `PageSnapshot.Element.plainLabel`; the executor checks `agentInterruption()` after
the ring and before every act (review 1); `AgentPage.highlight(_:label:)` (purple ring + the step's label),
`spotlight(_:)`, `clearSpotlight()`, `revealFocus()`; `PageScriptExtras`: label pill, spotlight (orange ring, dim,
follows the field, waits for the new height before centring), focus reveal on resize;
`AgentPageHost.agentPageSetAccessory(_:)` / `agentPageAccessoryNeedsLayout()` (defaults: cannot dock).

**RelayAgentSession**:
- `RelayAgentBrowserBar` is the dock: one line while driving (step + «Виталик · DNS · корзина · на телефоне», ✋, ■),
  «Ваш ход» in orange with the request and «Готово» / «Не могу», «Страница у вас» with «Продолжить»; long-press for the
  code grant and Stop and Forget; floats as before where a page cannot dock (a bot app's person page).
- `showBar` docks it (`task.dockedOn`); `showRequestCard` uses the dock on a docking page (no card over the page);
  `pointAtHandOverElement` spotlights; `endPersonControl` clears it.
- Touch pause: the cover's tap and an `AgentTouchPause` tap recognizer on the web view → `pauseByTouch` (live task
  only, no prompt up, not a bot app); held commands (`holdWhilePaused`, 15 s) run on «Продолжить» or are refused.
- Language latched per task (`noteLanguage`: `lang`, the title, the hand-over message, the eval purpose; never typed
  text), remembered for chrome with no conversation; `AgentBrowserSession.languageOverride` for tests.
- `RelayStartPageView` (Telegram-free UIKit) and `startPageTasks()`, `openTask(id:)`, `pageTask(_:)`.
- Tests: `BrowserV2Tests` (8).

**RelayAgentSessionRelay**: `RelayBrowserV2.swift` (dock hosting on `BrowserScreen`, the start page factory and its
refresh, favourites in preference 1004, the close question), `RelayBrowsingContext.personsRecentVisits()`, agent screens
marked `relayIsAgentPage`, debug remote `pause-touch`, `favorite-add`, `favorite-clear`, `language`; state keys
`startPage`, `favorites`, `topShowsStartPage`, `topAccessoryShown`.

**RelayApps**: the Browser tile and the drawer no longer focus the address field when a start page is installed.

**Tools**: `tools/relay-browser-v2-shots.py` (the `rec-*` scenarios against `tools/relay-browser-v2-fixtures` on
127.0.0.1:8895), the `--extras` smoke's cover check now expects a pause.

### Before shots (today's build on the simulator, 2026-12-12)

`tools/relay-browser-v2-shots.py --label before` on the Relay build installed on "Relay Agent Browser iPhone" (the
current browser UI), against the fixtures: the bar floats over the page's bottom («Agent Browser · DNS · корзина is
using this pa…», «</> Always allowed to run code…», "Tapping “В корзину” button", over the cart line); the hand-over is a
card over the top of the form (Done / I can't / Stop in English); a tap on the page while the agent is live does
nothing; the Browser tile opens Telegram's address mode, whose RECENTLY VISITED lists the agent's own pages (review 12);
the agent chip covers the chat list.

## Phase 2: implementation notes (before building it)

- **Bottom bar** (`relayBottomChrome`, web pages only): `BrowserScreenComponent` puts `AddressBarContentComponent` (the
  same component, so editing and `relayBrowserAddress` stay; rc-4 BROW-081: not the reading progress' fill, which over
  the page read as a grey patch with a hard edge in the glass capsule) in the toolbar instead of the
  navigation bar, beside ‹, ⧉ and ⋯ (`RelayBottomToolbarContentComponent`, a sibling of
  `NavigationToolbarContentComponent`); the navigation bar keeps only its backdrop and the swipe-to-minimize handle. While
  the field is focused the toolbar rides on `environment.inputHeight` (the find-in-page bar already does,
  `BrowserScreen.swift:398`) and `BrowserAddressListComponent` is laid out bottom-up above it. The collapse reuses
  `scrollingPanelOffsetFraction`: at 1 the bar becomes the host capsule (a `TitleBarContentComponent`-like host label
  with the agent's dot from `relayBottomAccessoryShown`). `BrowserChromeInsets` gains the top: the header's height
  shrinks to the status bar.
- **Dock**: `RelayAgentBrowserBar` grows the grabber, the step list (the device's own last steps, then Phase 2's
  `relay_progress` feed once the command carries `root_id` and the turn id) and the done state.
- **Plugin 0.26.0** (dev bot first): `args.lang` from the progress session's language, `args._step` with the rendered
  phrase, `client_browser_confirm`, the skill's three tiers and "Resume" in its texts.

### Code review (Opus, independent, 2026-12-12) and fixes

12 findings on the staged diff, all fixed before the first build:
1. (blocker) `BrowserScreen.swift`: the class-closing brace of `Node` was lost → restored (`swiftc -parse` clean).
2. The start page could show over a popup filled by its opener, or over an agent's blank page on the person's browser
   → only screens that ask for it (`relayWantsStartPage`: the tile, the drawer, the debug remote), never with a dock,
   never once the page has history.
3. Typed text into a secret field whose label is not obviously secret → the executor passes no text for any field
   `isSecret` (password inputs included).
4. `eval`: interruption is checked right before the code runs; its "Asking / Running code" lines are steps now (the
   dock keeps «Проверяю: …»).
5. One shared timer for held commands → one per command, within its own deadline; a cancelled held command is answered
   `cancelled`.
6. The start page was rebuilt every 2 s → only when its model changed.
7. «Открыть» on a background tab: as the capsule's "Show Page" (accepted as is; Phase 3's overview replaces both).
8. The dock was centred on the screen → centred on the page, at most its width.
9. A navigation from the start page that never commits left a blank page → the start page comes back after 4 s.
10. The dock's avatar letter was empty until an avatar loaded → set at creation.
11. On a page that cannot dock, a spotlit target skipped the card's placement → placed either way.
12. ✕ asked «Свернуть / Остановить задачу» on a long-idle task's page → only while the task is live.

After the first simulator run: the dock drops ⌄ (the page's ✕ offers «Свернуть», and the swipe minimizes) so the step
fits on one line; while the person has the page the dock shows «Продолжить» alone (Stop is in the long-press menu); the
blank start page's address reads empty, not "about:blank"; the ring and label fade out ~1.2 s after a step instead of
vanishing (cleared at once before the bot's own screenshot).

### Results (Phase 1, iOS simulator "Relay Agent Browser iPhone", iOS 27, mmdev, 2026-12-12)

- Build: base 5db8499806 (17 min cold, shared repository cache `newera-bazel/cache/repos/v1`), Phase 1 incremental
  (~2 min). `RELAY_CONTINUE_ON_ERROR=1 ./build-browserv2-sim.sh` from the integration checkout.
- RelayBrowserKit: 12 swift-testing tests on Mojo (`tools/relay-browser-kit-test.sh`), 66 phrase vectors; Python
  `tests/test_phrase_vectors.py`.
- RelayAgentSession (`xcodebuild test`, simulator): `BrowserV2Tests` 8/8; the whole suite 97 tests, one failure that
  the base has too (`TaskTests.testTheClaimSaysTheDeviceRunsTasks` expects an old feature list).
  `DrivingTapTests.testAPointerEverywherePageSnapshotsWellWithinTheWatchdog` is timing-dependent: it failed on both the
  base and this branch while a Bazel build ran, and passed here on a quiet machine.
- `tools/relay-browser-v2-shots.py`: 14/14 checks on Phase 1 (7/14 on the base build: the v2 checks fail there, as
  they should). Shots beside the lab's: `~/prototypes/relay-browser-lab/v2/phase1.html`.
- `tools/relay-agent-browser-smoke.py --extras` (rich editors, hover, sideways scrolling, cover, Take over / Give back):
  29/29 on Phase 1, English pinned. Two checks were updated for v2 by design: a tap on the covered page now pauses
  (was a hint), a command after a tap-pause is refused after the ≤15 s hold, and the hover menu's last item is looked
  for in a full snapshot (the page is 64 pt shorter by the dock).
- Real model: the dev bot (`relaybrowser` profile in the gateway, mmdev bot `agent-browser`, plugin 0.25.4 unchanged)
  asked as carol to put the cheapest RTX 5070 in the cart on the DNS stand-in: done in 7 steps, «✓ 7 шагов». The run
  found the Latin-title bug (the bot titled the task "RTX 5070", which latched English): a title now only ever says
  Russian (`AgentLanguage.detectName`), English needs a sentence of the bot's.

## Built: Phase 2 on iOS (2026-12-12)

Split: the bottom bar (2.1) was built in its own worktree (`relay/browser-v2-bar`, f859c9a1ee) and merged; the rest here.

- **Bottom bar (2.1)**: `BrowserScreen.relayBottomChrome` (on; web pages on a phone, find-in-page closed): one row
  `‹ · [🔒 host] · ⧉ · ⋯` (`RelayBrowserBottomBar`, Telegram's own address component inside), the header reduced to
  the status-bar area in the page's theme colour. Instant View, PDF, markdown, documents and iPad keep Telegram's
  chrome; find-in-page goes back to Telegram's field while open. Editing: the field rides on the keyboard, the
  recent/bookmark list grows upward above it. Collapse on `scrollingPanelOffsetFraction`: a 33 pt host capsule (with
  the agent's dot while a dock is shown), restored by a tap or scrolling up. ⋯ in the lab's order (plus «Reload»: the
  bar has no other way to reload). ⧉ → `relayShowTabs` (the task list until Phase 3; «Других вкладок пока нет» when
  there is nothing to list). The dock sits on the bar (or 6 pt above the capsule) and the page ends above the dock:
  `BrowserChromeInsets.relayContentBottom`, table-tested; the non-Relay expression is unchanged. Duo: the row spans the
  strip (`bottomEdgeSideInsets()`), the capsule centres on the band. Swipe-down-to-minimize unchanged.
  Also fixed: Phase 1's dock and start page sat under the chrome's full-screen view, whose touches went to the page,
  so real finger taps on them reached the web view (the remote-driven checks did not see it).

- **Dock (2.2)**: a grabber; the last four steps under the headline while driving (the current one in bold, as the
  lab's); a tap on the grabber's strip or a swipe folds them (remembered for the session). The **progress feed**:
  MattermostSync's new `agentPostEvents` (every bot post and edit in a bot DM, from the existing `agentPosted` /
  `agentEdited` hooks: no extra query) → the adapter keeps each DM's latest `relay_progress` and the bot's latest answer
  → `AgentBrowserSession.updateProgress(task:_:)`: while the turn runs, the chat's steps (narration and non-browser
  steps included) replace the device's, and between commands the chat's current line is the headline; once the turn
  ended (and the agent does not have the page), the **done panel**: «✓ 9 шагов · 4 мин» in green (red when failed), the
  bot's answer, «Закрыть» / «В чат» (opens the DM). A new command takes the panel back to driving. Task ↔ chat by the
  command's channel and the task's start time (one bot DM; two parallel tasks of one bot in one DM share a feed).
- **Cursor and glow (2.3)**: the page script's pointer (an arrow that glides to the element with the ring and label, a
  ripple where it lands; hidden when the person gets the page; gone before the bot's screenshot); `RelayAgentPageGlow`
  on the web view under the cover: purple while the agent drives (a command runs or ran in the last 20 s), orange
  while it needs the person, none otherwise.
- **Confirm (2.4)**: `client_browser_confirm` (plugin 0.26.0) sends a `hand_over` whose args carry `confirm` {title,
  rows ≤ 6, effect, kind} and `index`: the server, the hand-over record, the 24 h watcher and the end states are the
  hand-over's (no server change), and an older Relay shows it as an ordinary hand-over with the title and effect. The
  dock's confirm form: «Виталик спрашивает · dns-shop.ru», the title, the rows, «Что произойдёт: …», «Отклонить» /
  «Разрешить один раз» (purple; the glow stays purple); allow ends it `done`, decline `declined`; the bot's next result
  and the plugin's note say "allowed it once: …, do exactly that step" / "declined: …, do not do it".
- **Plugin 0.26.0** (`tools/hermes-relay-browser`): `client_browser_confirm`, confirm-aware notes, `args.lang` on every
  command from the progress session's language (`progress.session_lang`; the device latches it first), the progress
  phrase «Спрашиваю разрешения: …», skill 0.9.3 (three tiers; «Продолжить» instead of Give back). Not deployed anywhere
  yet. `_step` (the plugin's own rendered phrase on each command) is not needed now that the device reads the chat's
  progress post.

## Built: Phase 1 on Android (2026-12-12)

`relay-browser-v2` @ 8ab685c97 (relay-android-wt/browser-v2), local commit. A pure-Java `relay-agent/.../browserkit/`
(AgentLanguage, AgentStrings, AgentStepPhrase, StartPageModel, BrowserFavorites; all 66 phrase vectors pass), the
structured executor step, the dock under the WebView (three states; long-press menu), the iOS JS block in `extras.js`
(label, spotlight, focus reveal), touch pause with 15 s holds, the start page for the Browser tile and drawer, close ≠
stop. JVM suite 743/743 on Mojo (`Tools/relay-agent-test-mojo.sh`, own Temurin 17); app Java compiles and
`relay-agent-android` lint passes on the mini. Differences: ⌄ kept on watched pages (presence smoke and e2e rely on
it). Not yet: an APK and an emulator run (the worktree's native submodules are not built), the chip / pill / task list
/ sheets still English, the start page's address reads about:blank.

### Phase 2 on iOS: results

- Simulator, `tools/relay-browser-v2-shots.py` (scenarios dns, confirm, mfa, done, bar, start): 22/22. The done
  scenario posts a real `relay_progress` post and an answer as the bot in the DM (deleted after), so it runs the
  MattermostSync path. Report: `~/prototypes/relay-browser-lab/v2/phase2.html`.
- RelayBrowserKit 18/18 (Mojo). RelayAgentSession 100 tests, one failing test that fails on the base too
  (`testTheClaimSaysTheDeviceRunsTasks`). Plugin suite 572 OK (local; 0.26.0 not deployed).
- Bazel debug_sim_arm64 build of the merged tree: OK.

## Built: Phase 3.3 on iOS, the full Relay-хаб (2026-12-12)

Branch `relay/browser-v3-hub` (worktree `ios-browserv2-hub`, from `relay/browser-v2` @ 2d5b379067). The tab overview and
the island (3.1, 3.2) are built in their own worktree.

- **Order** (the lab's `start-relay-*`): «Сейчас идёт» · «Избранное» · «Из ваших чатов» · «Попросить <бот>» ·
  «Приложения». «Недавние» shows only while there are no favourites (they start empty), in the favourites' place.
- **«Сейчас идёт»**: the lab's cards (176 × 134): avatar with an orange ring (needs you) or the agent's arc (spins while
  a command runs), bot, title, state line, «Открыть» (orange, needs you) / «Смотреть»; background tabs as «Фон» cards.
  Needs-you first. «Все · N» opens ⧉'s list (`showTabs`; the tab overview replaces it when 3.1 merges). A waiting
  task's line is its last step.
- **«Избранное»** (preference 1004): «Изменить» shakes the tiles; ⊖ removes, a long-press drag moves (only while
  editing; outside it the long press is the context menu, which also offers «Изменить»); «Готово» saves with
  `RelayBrowserFavorites.apply(shown:edited:)` (sites past the first eight keep their place). A refresh that comes while
  editing waits for «Готово». Brand tiles for known sites (`SiteBadge`), else the letter on a host colour.
- **«Из ваших чатов»** (local DB): `searchMessages(location: .general, tags: .webPage)` is **not** usable — for
  Mattermost it goes to the server's search and an empty query returns nothing (`SearchMessages.swift:313`,
  `MessageSearch.swift:211`). MattermostSync's `PostConverter` tags every post with a URL entity `.webPage` (preview
  card or not), so the coordinator takes the 30 newest chats (`engine.messages.chatList(.root, 30)`) and each chat's
  `.webPage` tag history view (10 newest, `trackHoles: false`: local only), live while a start page is shown. A
  message's links: its loaded preview's URL and title, else `.Url` entities (title = the message's words around the
  link) and `.TextUrl` (title = the link text); Mattermost channel links (`/_redirect/`) are skipped. Rows: title,
  «site · sender · «chat» · 2 ч» (no chat for a DM), ≤ 3, one per address; «Все» opens a sheet with every link; a tap
  opens the link in this browser.
- **«Попросить <бот>»** (the bot's name in the accusative: «Виталика»; Latin names as written): the default bot is the
  bot of the most recent live task (`AgentBrowserSession.latestTaskBot()`), else the last bot that drove the browser
  (`RelayBrowsingContext.latestDrivingBot()`, persisted visits); none → no section. Chips (`StartAsk`, static per
  kind): shop → «Собрать корзину», «Найти дешевле», «Проверить статус заказа»; tracking → «Проверить статус заказа»;
  other → «Что нового на <site>»; on the hub each site's first chip in favourites-then-recent order, then second
  chips, ≤ 4 («Собрать корзину · DNS»). A chip opens the bot's DM (`MattermostSync.relayCallPeerId(userId:)`) with
  `updateTextInputState` = «Собери корзину на dns-shop.ru: » and the keyboard up; nothing is sent.
- **«Приложения»**: `RelayAppsManager.apps` with a page and a shown icon, ≤ 5, their emoji/letter on their colour; a
  tap is the coordinator's `openApp`.
- **Typing** (`start-relay-typing`): `BrowserScreen.relayTypingFactory` + `RelayBrowserTypingView`. The address field
  reports its text (`Action.relayAddressQuery`); while the address is edited over the start page (phone only) the
  node lays the app's view from under the status bar to the bar on the keyboard and Telegram's address list is not
  added; everywhere else Telegram's list is unchanged. `StartSuggestions` (RelayBrowserKit): «Сайты» (favourites and
  the person's visits, ranked: address prefix, a host word's prefix, contains, title; favourites, then visits this
  week, then newest; ≤ 4; «Избранное · 14 раз за неделю», «Корзина · вчера»), «Попросить <бот> · <top site>» (all its
  chips), «Из ваших чатов» (matching links, ≤ 3), «Поиск» (the text, DuckDuckGo as the field's Go). An empty field
  lists the person's sites. The bar's placeholder is «Поиск или адрес».
- **Debug remote**: state `startPageSections` ([{name, rows}]), `startEditing`, `startEditHosts`, `startChatsListShown`,
  `startTyping` {query, sections}, `defaultBot`, `chatLinks`; commands `start-edit on=1|0`, `start-edit-move from= to=`,
  `start-edit-remove host=`, `start-ask n=`, `start-chats-all on=1|0`, `pop`.
- **Shots**: `tools/relay-browser-v2-shots.py` `start` (carol posts three links in Town Square for the run, deleted
  after; an MFA hand-over and a DNS task; dark and light via `simctl ui appearance`, restored) and `start-typing`
  (a real tap on the bar and `axe type dns`).

### Phase 2: real-model confirm runs (dev bot `relaybrowser`, plugin 0.26.0, 2026-12-12)

Plugin symlinked into the profile, reloaded with the gateway's `reload-plugins` control call (no restart, config.yaml
byte-identical), restored to 0.25.4 / skill 0.9.2 after. carol in the DM, the DNS stand-in, simulator taps by AXe.

- `lang`: every command carried `lang=ru`; a task titled «RTX 5070» (Latin) latched Russian from it.
- Found and fixed:
  1. GUIDANCE still said "ask in the chat" before buying, and «Купи…» counted as asked: the bot clicked checkout
     unasked. GUIDANCE and the skill's brakes now name `client_browser_confirm`, checkout included.
  2. The dev bot's DM had one session since 2026-12-06: its deferred tools are called by name with the
     descriptions read then, so new tool text does not reach an old session (`/new` + `/approve` gives a fresh one).
  3. `client_browser_confirm` read `_command`'s formatted text, so the watch never got the confirm title and the bot
     got the hand-over's generic notes; it now reads the raw result (the unit test faked the wrong function).
  4. The done panel took Hermes' «💾 Self-improvement review» as the answer, and showed markdown raw.
- After the fixes: allow → the bot clicked «Перейти к оформлению» once and reported; decline → it did not, and asked
  what to change. The notes: "The person allowed it once: …" / "The person declined: …".
- Left: the server's chat notice still reads «CJ gave the page back» / «couldn't do it…» for a confirmation (server
  plugin text; a later server change can name allow/decline).

## Built: Phase 3.1 and 3.2 on iOS (2026-12-12)

`relay/browser-v3-tabs` (f715baed0d), merged with 3.3 into `relay/browser-v3`.

- **Tab overview** (`RelayTabOverviewController`, model `TabOverviewModel` in RelayBrowserKit): ⧉ opens a full-screen
  overlay. «Задачи агента» (thumbnails, «Нужны вы» first in orange, the page it was opened from in blue, 📱/☁, «Стоп»
  with a question), «Фоновые» (the apps' background tabs, «DHL · 1 мин»), «Ваши» (the person's minimized browsers),
  ✕ per card, «+» (a start page), «Готово», the footer «Виталик · 2 · фон · 2». A card's tap watches / shows /
  maximizes; long-press holds the old chip's and capsule's menus. `RelayTabOverviewController.enabled = false` brings
  back the task list, the capsule and the menu without «Все вкладки».
- **Island** (`RelayIslandView`, model and layout `RelayIslandModel` / `RelayIslandLayout`): under the status bar
  and Dynamic Island, centred in the band (iOS 27 draws its glass over anything that wraps the hardware island, so
  it does not wrap it as the lab does). Compact: avatar with a spinner, the step's icon, ▶N. Expanded for needs-you
  (narrower than the band by 64 pt a side: the back button and trailing buttons stay free), swipe up to collapse.
  Replaces the chip, its stack, the "more" pill and the background capsule; `AgentBrowserSession.usesIsland`
  brings them back.

### Phase 3: review and results

- Independent review (Opus): 5 should-fix, 4 nits, no blockers. Fixed (8b900a83a5): the island menu leaves the
  overview first; the overview's off switch fully restores Phase 2; the hub's 30 chat-link views run only while a
  start page is on screen; the overview's first pictures after layout; Russian name forms, «Открыть» for an address,
  the English footer, «Новая вкладка». Open (owner/device): the compact island covers the top centre of a chat's
  title and of the person's own page (it cannot be dragged away like the chip); the ask chip replaces an unsent
  draft in the bot's chat.
- Simulator, all scenarios (dns, confirm, mfa, done, bar, tabs, island, start, start-typing): 67/67 (the start
  scenario now closes the earlier pages first: a full run filled the page pool). Report:
  `~/prototypes/relay-browser-lab/v2/phase3.html`.
- RelayBrowserKit 42/42 (Mojo). Session XCTests (by the 3.1/3.2 author): IslandTests 6/6, BrowserV2Tests 11/11,
  OffscreenStateTests 15/15, TaskTests 42/43 (the known base failure).
- Server plugin 0.16.7 (ad92c2426f): a confirmation's end notice in the conversation's language. Go tests OK (Docker).
- Final build of relay/browser-v3 with the review fixes: the full simulator pass found that the chat links' new
  lifetime (review 3) dropped them while typing (the start page is covered then); the typing view now counts as on
  screen. All scenarios after the fix: 69/69 (start + start-typing 17/17 rerun, the other 52 unchanged).

## QA pass (2026-12-14, `relay/qa-fixes`)

The owner found obvious bugs in the v2/v3 releases («+» in the tab overview replaced the page on screen) although the
scripted checks were green: they drove the debug remote and only walked the happy path. A person-like pass on the
simulator (Mojo, AXe taps) found 22 bugs; the log with repro steps and screenshots is `~/relay-builds/qa/browser-bugs.md`.
From now on no release without `docs/relay-qa-checklist.md` and `tools/relay_qa_smoke.py` (real taps, OCR for web
pages and Telegram's alerts).

- **Tabs** follow Safari's model on Telegram's minimized strip (RelayBrowserKit `TabSwitch`, tested): «+», a card or a
  background tab first puts the browsers at the top of the navigation away — the person's page minimizes into the strip
  (a tab in «Ваши»), a watched agent page goes back offscreen — one at a time, each after the strip's animation
  (`MinimizedContainer.relayIsIdle`: a maximize during an add is dropped by Telegram's container), then the target comes
  forward. The target is checked first; the current card only closes the overview; iPad keeps pushing on top (no strip
  in the split layout). «Ваши» lists every person's browser on the navigation too. ✕ on the only minimized browser now
  closes it (`dismissMinimizedControllers`); ✕ on an agent card asks «Остановить «…»?»; a released agent page is the
  person's (`relayIsAgentPage` cleared). A blank start page reads «Новая вкладка» in the strip, its card has a picture.
- **Address bar**: local addresses typed without a scheme open over http (`TypedAddress`, as Safari); Telegram's error page
  also for no connection, timeouts and TLS failures; the start page's suggestions show on the first focus.
- **Copy and parity**: the ⋯ menu in one language; ask chips «Что нового · МИД»; the consent card names the island; the
  overview's footer «2 вкладки» / «Фон · 1», its badge fits, the theme's accent; the needs-you glow orange; VoiceOver
  reads the overview alone.
- **Agent**: the «Ваш ход» ring lives in a document-anchored layer (`#__gep_overlay_doc`): iOS zooms onto a small field
  and keeps fixed layers where the layout viewport was, so the ring framed the captcha picture instead of the field; the
  dock's subtitle follows a new task title; an ask chip tapped twice no longer doubles the draft.
- Open: the compact island covers the chat list's title (B12), Relay views ignore Dynamic Type (B17), long-press menus
  are UIMenus rather than Telegram's ContextController (B21). iPad was not run (put-away is off at regular width).
