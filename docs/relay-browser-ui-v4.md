# Browser UI v4: the phone gestures every good mobile browser has, in Telegram's idiom (spec, 2026-12-16)

Tier: **T1** (changes to the existing browser: bottom bar and tab overview; no new screen). Area: `browser`.
Branch: iOS `relay/browser-ui` (from `relay/rc-2` @ `1caf83439e`), Android `relay-browser-ui` (from `relay-rc-2` @
`afec9b2f6`). Lead: Opus. Plan reviewer: none (T1).

## The ask

Owner, 2026-12-16, with Juxtopposed's «I Tested Every Mobile Browser to Find the BEST UI»
(youtube.com/watch?v=FRqL5bRGd8o): «inspire and implement». Notes on the video, its frames and how they were obtained:
`~/relay-builds/browser-ui/video-notes.md`. Its verdict: Orion and Vivaldi top the tier list (gesture-friendly,
good tab manager, customisable); the closing «Frankenbrowser» puts everything at the bottom in thumb reach, with a
tab count on the tab button, «+» one tap away and a short menu.

Relay already has the video's core layout (a bottom address bar that collapses on scroll, a tab grid with
«+ · N вкладок · Готово», a start page). What it lacks are the **gestures and quick actions** the video shows on every
browser that scores «Gesture Friendly» and «Tab Manager».

## What was chosen, and why

| ID | Change | Seen in the video | Why for Relay |
|---|---|---|---|
| UI4-1 | Swipe the bottom address capsule sideways to the tab before/after; past the last tab a new tab | Safari (frame mid-swipe), Chrome, Firefox | The most-used phone gesture; switching took ⧉ → find card → tap. Before this, a sideways swipe on the bar was Telegram's swipe-back and **closed the browser** (before shot `bui-iphone-*-4-after-swipe-right.png`). |
| UI4-2 | Swipe up on the bar opens the tab overview | Safari | One thumb motion instead of reaching ⧉. |
| UI4-3 | Touch and hold ‹: the pages back, in Telegram's context menu | Telegram's own browser toolbar; Safari, Chrome, Via | Relay's bottom bar dropped Telegram's hold on ‹; restores it. |
| UI4-4 | Touch and hold ⧉: «Новая вкладка», «Открыть закрытую вкладку», «Закрыть вкладку» | Safari's tab-button menu, Samsung's «Reopen closed tab», Frankenbrowser's «+» | New tab and undo-close one hold away, without opening the overview. |
| UI4-5 | In the overview, swipe a card sideways to close it; the cards after it move up | Sleipnir «Flick Actions», Safari, Chrome; Telegram's minimized browsers and Android tabs overlay | Closing several tabs was a hunt for 32 pt ✕s. |
| UI4-6 | ⧉ shows the number of the person's tabs | Frankenbrowser «2», Chrome | Tells at a glance that other tabs exist (the minimized strip is easy to miss). |

The person's own tabs get one **stable order** (`RelayBrowserKit.TabStrip`): a new tab goes to the end, switching
never reorders, a closed tab leaves its place. The swipe walks it and «Ваши» in the overview lists it (before: the
current tab first, then the minimized newest first, which reorders on every switch and would make the swipe feel random).

### Rejected, and why

- **Customisable toolbar and menu** (Samsung, Quiche, Orion, Frankenbrowser's «YOUR browser»): Telegram has no such
  pattern; a settings screen and an edit mode are a T2 surface; the owner asked for Telegram parity first.
- **Quick-toggle icon row at the top of ⋯** (Frankenbrowser, Gear, Aloha): needs a custom `ContextMenuCustomItem` row
  that Telegram's menus do not have (only reactions); the ⋯ list is already Telegram's. Later, if the owner wants it.
- **Pull down to refresh / Chrome's pull-down action bar**: Telegram has no pull-to-refresh anywhere; `UIRefreshControl`
  is not Telegram's look, and the agent's page scrolls programmatically (a pull would fight it). Reload stays in ⋯.
- **Tab strip of thumbnails above the bar** (Sleipnir), **sidebar tab view** (Orion): more chrome over the page; Telegram's
  minimized strip already shows the other tabs.
- **Fast action / radial button** (Opera), **tab groups**, **incognito**: no Telegram analogue; out of scope.
- **Page title + domain card instead of the host capsule** (Frankenbrowser): a taller bar; the collapsed capsule and the
  agent dock are laid out on its height (BrowserChromeInsets); not worth the risk now.

## Design source

No mockup: each state follows Telegram's own components (below) and the before/after captures in
`~/relay-builds/browser-ui/shots/{before,after}/`.

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| Bar swipe (UI4-1/2) | Telegram's interactive gestures (swipe to reply, sheet drag) | pan on `RelayBrowserBottomBar`, `ComponentTransition.spring`, `HapticFeedback.tap()` at the point of no return | finger-following, rubber band where nothing is, spring back, tick once at the threshold |
| Tab switch after a swipe | Safari's and Chrome's bar swipe (rc-3 BROW-071; was the overview's card tap) | `BrowserScreen.relaySlide`: the tab comes out of the strip (or a new one) on top of this one in the same card, this one goes into the strip unseen; `switchTab` (`TabSwitch`) only as the fallback | one sideways slide (0.4 s Telegram spring), never the chat list on the way; strip and tab order as after a minimize |
| Hold ‹ (UI4-3) | Telegram browser toolbar's hold on back | `BrowserScreen.Node.performHoldAction(.navigateBack)` → `ContextController` | identical list (title, URL second line) |
| Hold ⧉ (UI4-4) | Telegram's context menus | `ContextController`, `Chat/Context Menu/{Add,Unarchive,Clear}` icons | not `UIMenu`; items in the chrome's language |
| Card swipe (UI4-5) | Telegram's minimized browsers list, Android's `BottomSheetTabsOverlay` | pan on `RelayTabCardView`, spring fly-out; app's `HapticFeedback.tap()` | follows the finger; agent cards come back and ask «Остановить …?» |
| ⧉ count (UI4-6) | — (Chrome's tab button) | template image in `GlassBarButtonComponent`, theme tint, Telegram's rounded font | same tint as the other bar icons, light and dark |

Android: Telegram's `ArticleViewer` keeps its top `WebActionBar`; UI4-1 is the title swiped sideways (the title follows
the finger, `KEYBOARD_TAP` at the threshold, Telegram's `EASE_OUT_QUINT`), the switch is `sheet.dismiss(true)` (into
Telegram's tab bar) then `BottomSheetTabs.openTab`. UI4-3 and UI4-5 already exist in Telegram Android (hold back for
history; swipe a tab away in `BottomSheetTabsOverlay`). UI4-2/4/6 have no surface on Android (no bottom bar, no ⧉).

## Acceptance flows

Standard invariants apply (create adds exactly one; close removes exactly that one; cancel/back changes nothing).

**UI4-F1.** Two tabs (DNS, then DHL), DHL on screen → swipe the address capsule right → sees DNS → still true: ⧉ lists
the same two tabs; DHL is still listed.

**UI4-F2.** DHL is the last tab → swipe the capsule left → sees a start page → still true: ⧉ lists exactly one tab
more, DHL still listed. A second swipe left on the empty new tab adds nothing (springs back).

**UI4-F3.** DNS is the first tab → swipe the capsule right → still DNS → still true: the same tabs; Telegram's swipe
back from the screen's left edge along the bar still closes the browser.

**UI4-F4.** A page → swipe up from the capsule → the overview → «Готово» → the same page → still true: the overview
listed the same tabs.

**UI4-F5.** Two pages in one tab → hold ‹ → Telegram's menu lists the first page → tap it → sees it → still true: the
same number of tabs.

**UI4-F6.** A page → hold ⧉ → «Новая вкладка» → a start page → still true: exactly one tab more; the page still listed.

**UI4-F7.** Two tabs, DHL on screen → hold ⧉ → «Закрыть вкладку» → DHL closed (the browser goes away) → open the
browser again → hold ⧉ → «Открыть закрытую вкладку» → sees DHL → still true: the close removed exactly one, the reopen
added exactly one, DNS stayed.

**UI4-F8.** Two tabs → ⧉ → swipe the DNS card left → the overview lists one tab → still true: the DHL card is the one
left and it opens.

**UI4-F9.** One tab → ⧉ reads «1 вкладка» (VoiceOver value; the icon shows 1) → «+» and DHL → ⧉ reads «2 вкладки» →
still true: the overview lists two.

**UI4-F10 (Android).** Two tabs of the person's in Telegram's tab bar → swipe the browser's title sideways → the other
browser opens → still true: the tab bar holds the same number of tabs (the first one minimized into it).

Edge cases checked by exploration: swipe while the page loads; a swipe during the collapse (the pan is off while the bar
collapses or the address is edited; the collapsed capsule walks the tabs like the full bar and claims the swipe from
Telegram's swipe back, rc-3 BROW-070); a watched agent page (no swipe: not the person's tab); iPad (no bottom bar: the
bar gestures do not exist; UI4-5 works there); dark; EN; a swipe on a page with a horizontal carousel (the bar is
not the page: unaffected).

## Things this could break

- Telegram's swipe back: on the bar it now starts only at the screen's edge (`interactiveTransitionGestureRecognizerTest`),
  everywhere else unchanged. Swipe down to minimize: untouched (top of the sheet).
- The overview's order of «Ваши» (`browser/tab-plus-new-tab`, `tab-close-one`, `tab-done-changes-nothing`,
  `card-title-full`, `minimized-start-page-title`).
- The bar's ⧉/‹ taps (a hold must not also tap): `bar-buttons-are-buttons`, `back-forward-close`.
- Chat links opening in the browser, background tabs («Фоновые»), the island over the overview, agent cards (✕ asks).
- Tree baselines: ⧉ gains a value («N вкладок»); the address peek view is hidden from accessibility.

## Testability

- Identifiers unchanged: `relay-browser-address`, `relay-browser-back`, `relay-browser-tabs` (value: the tab count),
  `relay-tab-card-yours(-open)`, `relay-tab-card-close-yours`, `relay-tab-overview(-new|-done)`. New:
  `relay-browser-address-peek` (not an element: the neighbor's capsule during a swipe).
- Scenarios: `tools/relay_qa/scenarios/browser/{bar_swipe_previous_tab, bar_swipe_last_new_tab,
  bar_swipe_first_springs_back, bar_swipe_up_overview, back_hold_history, tabs_hold_new_tab, tabs_hold_close_reopen,
  card_swipe_close, tabs_button_count, android_title_swipe_tabs}.py`; lanes `bui-iphone`, `bui-ipad`, `bui-android`,
  matrices `bui` (iPhone light RU, dark EN) and `bui-ipad` (devices.json).

### Not tapped, because

- `relay-browser-address-peek` — a picture of the neighbor tab, never touchable.
- Context menu rows (Telegram's `ContextController`) have no identifiers; the scenarios tap them by visible text.

## Design

- RelayBrowserKit: `TabStrip` (order, neighbor, commit/rubber-band/overview thresholds), `TabSwitch.Target.reopen` →
  `Step.openPage`, strings `reopenClosedTab`. Tests: `TabStripTests`, `TabSwitchTests`.
- BrowserUI: `RelayBrowserBottomBar` gets a row and a strip container, the pan (sideways: strip + peek; up: row), holds
  on ‹ and ⧉, the counted ⧉ icon; `BrowserScreen` gets hooks `relayTabNeighbor`, `relaySwitchTab`, `relayNewTab`,
  `relayReopenClosedTab`, `relayTabCount`, `relayRefreshChrome()`, action `.relaySwitchTab`, the ⧉ hold menu.
- RelayAgentSessionRelay: `RelayBrowserUIv4.swift` (hooks, `syncTabStrip`, neighbor and switch, last closed tab, count
  refresh), the overview's «Ваши» in strip order, card swipe haptic.
- RelayAgentSession: `RelayTabCardView` swipe to close, animated reflow, layout by bounds/centre.
- Android: `relay-agent` `TabStrip` (+ JVM tests), `WebActionBar` title swipe, `RelayBrowserTabs`.

## Tests

- Unit: RelayBrowserKit (`tools/relay_qa/unit.sh --suites browserkit`), relay-agent JVM (`Tools/relay-agent-test-mojo.sh`).
- Scenarios above, on `bui-iphone` (light, dark), `bui-ipad` (UI4-F8), Android by hand on `bui-android` (UI4-F10).

## Review and decisions

**Found by the lead on the simulator (before the review):**
- On the before build a sideways swipe on the bar was Telegram's swipe back and **closed the browser** (before shots).
  The bar now tells Telegram's recognizer it has horizontal gestures (`interactiveTransitionGestureRecognizerTest`):
  the swipe back keeps the screen's edge only.
- A browser on its way into the strip or back from it is listed nowhere for a moment; a sync then put it last and the
  next swipe went the wrong way (UI4-F3 red). The strip keeps such a browser's place (`TabStrip.sync(live:keep:)`,
  weak references; tested).
- ⧉'s count was stale on a browser that came back (laid out while minimized): refreshed on tab events.

**Independent code review (Opus, 2026-12-16):** 5 should-fix on iOS, 2 on Android, nits. Fixed:
1. A second swipe within the 0.4 s spring of the first left the capsule or the row stuck (the reset's spring had the
   same end value and never wrote the layer). The pan now takes over from the presentation value and removes the spring.
2. Closing a card made the rebuilt section headers fly in from the corner. Only cards that were there spring to their
   new place.
3. Tab ids were object addresses: a new browser could take a closed one's place. Ids are UUIDs
   (`BrowserScreen.relayTabId`), and a closed tab leaves the order at once (`TabStrip.remove`).
4. «Открыть закрытую вкладку» missed a tab closed by Telegram's swipe back: the «closed» path records it too. Not
   covered: ✕ in Telegram's own minimized strip (it removes the controller without an event) — listed for QA.
5. A committed swipe that could not switch kept the neighbor's capsule for 1.5 s: the neighbor is re-checked on release
   and `relaySwitchTab` reports failure, which resets the bar at once.
6. Android: the other tab opened on a fixed 380 ms timer and cut Telegram's minimize short: it now waits until the tab
   overlay is idle (`BottomSheetTabsOverlay.relayIsAnimating`).
7. Android: a swipe toward no tab still took the touch from Telegram's sheet: the title claims it only toward a tab.
- Nits taken: no tab swipe at regular width (unfolded Duo), ⧉'s count refreshed at once on maximize, neighbor lookups
  once per swipe on Android. Not taken: driving the holds through Telegram's `ContextGesture` (the hold menus are
  `ContextController` already; the press feedback differs slightly), caching the count (a few controllers per layout),
  RTL mirroring (Relay ships RU/EN).

**Simulator QA by the lead:** a card in the iPad's left column swiped to the left by 107 pt (to the screen's edge)
sometimes sprang back: the threshold went from 40 % to 30 % of the card, and the drag that reaches the iPad's edge can be
cancelled by the system's edge gesture (a person rarely drags to the last 4 pt). `card_swipe_close` swipes toward the
side with room.

## rc-3 BROW-073: the sheet comes down by its top, and ⌄ (2026-12-19)

Owner: «проблема с браузером в шторке. сложно смахнуть, особенно когда агент управляет страницей и скроллит где-то
вниз», then «подумай как сделать скрытие. может кнопку добавить снизу?». Tier T1 (changes to the bar and the sheet's
top; no new screen). Branch iOS `relay/browser-sheet-drag` (from `relay/rc-3` @ `5cf7ae9050`), Android
`relay-browser-sheet-drag` (from `relay-rc-3`).

**Root cause (measured on the simulator, before build `65186349fa`).** Telegram's browser is a modal card that
`NavigationModalContainer` drags down from anything that is not a scroll view: Telegram's header. Relay's bottom chrome
(docs/relay-browser-v2.md, 2.1) moved the header's controls to the bottom bar and kept "only the status bar's
backdrop" at the top — which is 0 pt inside a card, so the sheet's top edge **was the web page**. A drag there scrolled
the page; the sheet came down only once the page was back at its top (UIKit's over-pull). With the page at its top a
drag 25 pt into the card minimized; with the page scrolled down (by the person or by the agent, whose `scroll` keeps it
away from the top) the same drag only scrolled the page up (shots `~/relay-builds/browser-sheet/shots/before/`). The v4
bar swipes were not the cause (the bar's pan never begins downward), nor the agent's cover (a plain view: the sheet
drags over it).

**Changes.**

| | Change | Telegram reference |
|---|---|---|
| Strip | A 24 pt strip at the sheet's top (`RelayBrowserSheetGrabber`, `relay-browser-grabber`) in the page's top colour with a 36 × 5 grabber; the page starts under it (`BrowserChromeInsets.relayContentTop(statusBar:sheetGrabber:)`). Not a scroll view: the modal container drags the sheet from it at any scroll position. Only with the bottom chrome and no status bar inside the screen: the portrait card, and the phone's landscape sheet (full screen, dragged the same way). A tap does nothing; VoiceOver's activation minimizes. | Telegram's browser header (the drag area of `NavigationModalContainer`); the grabber of Telegram's sheets |
| ⌄ | `⌄ ‹ [host] ⧉ ⋯`: ⌄ (`relay-browser-minimize`, «Свернуть» / Minimize, `Instant View/MinimizeArrow`, the glass 44 pt button) at the bar's leading end performs `.minimize`, exactly the swipe down (a watched agent page goes back offscreen, `relayMinimizeOverride`). On the collapsed bar it stays, at the capsule's size and line, with a 44 pt target (`hitTest`). Registered in the otter's `browserBottomControls`. | Telegram's full-screen mini apps' minimize arrow (`FullscreenControlsComponent`) |
| Finger first | `RelayPersonTouchTracker` (a recognizer that never recognizes, prevents or cancels) + the modal container's scroll state → `BrowserScreen.relayPersonIsTouching` (also 0.5 s after the last finger lifts, while the sheet settles). `AgentBrowserHost.agentWaitForPersonGesture`: the executor's page-moving actions (`actionsAfterPersonGesture`) wait while it is true, at most 15 s; reads never wait. The agent is not paused; the debug log notes the wait. | — |

Found on the simulator after the first fix: on the agent's watched page (opened with «Смотреть» from the person's own
browser, so both are in one sheet) the swipe ended on the chat list while ⌄ ended on the person's start page. The
watched page minimizes by leaving the sheet (`relayMinimizeOverride` → unwatch → `filterController`), and
`NavigationModalContainer` then dismissed the whole sheet, the person's browser with it. A `MinimizableController` now
says `minimizeLeftModalStack`; when it did and screens stay under it, the sheet springs back to them (Display,
`NavigationModalContainer.scrollViewDidEndDragging`). The scenarios assert the person's browser is still there.

Why the leading end for ⌄: the otter's default corner is bottom right (docs/relay-otter.md), the leading end mirrors
where Telegram's header puts its dismiss control, and ‹ stays next to it. The capsule loses 52 pt (on a 390 pt phone
the drawn capsule is ~122 pt: a host such as `dns-shop.ru` still fits). Not chosen: ⌄ in the agent's bar only (missing on the
person's own pages); a second ⌄ in the agent's bar (the bar's ⌄ sits right under it).

**Android** (`relay-browser-sheet-drag` from `relay-rc-3` @ `645c9e7d5`). Same bug, different cause: Telegram-Android's
`ArticleViewer` sheet moves only on an over-pull of a page already at its top, and its header (`WebActionBar`) ignores
vertical drags (Relay's title swipe takes only sideways moves). Fixed: a downward drag on the header moves the sheet at
any scroll position with Telegram's over-pull thresholds (`SheetDrag`), release minimizes through the page pull's own
path or springs back; the sideways title swipe stays; a re-watched agent page comes back full height
(`Sheet.relayResetPull`); `PersonGestureWait` mirrors iOS (and refuses with `stopped` / `person_in_control` /
`cancelled` when the wait ended on those). ⌄ «Свернуть» sits at the leading end of the agent's docked bar (48 dp), the
header's own ⌄ reads «Свернуть». **Open:** the person's own browser on Android has Telegram's top header and no bottom
bar, so it has no bottom ⌄ (options for the owner: keep Telegram's header ⌄ + the header drag; a floating ⌄ over the
page; a Relay bottom bar like iOS). Scenarios `browser/android-sheet-drag-agent-scrolled`,
`browser/android-sheet-minimize-agent-scrolled`.

**Acceptance flows.**

**UI4-F11.** The person watches the agent's page; the agent scrolls it to the bottom → the person drags the sheet's
top down → the sheet goes (the page back offscreen) → still true: the agent's next command runs; the start page still
offers «Смотреть». (`browser/sheet-drag-agent-scrolled`, BROW-073)

**UI4-F12.** Same page, scrolled by the agent → tap ⌄ → the sheet goes → still true: as F11; ⌄ is ≥ 44 pt, at the
leading end, under the agent's bar and clear of the otter. (`browser/sheet-minimize-button-agent-scrolled`)

**UI4-F13 (unit).** A `scroll` that arrives while the person's finger is down does not move the page until the finger
lifts, then scrolls; reads do not wait (`PersonGestureWaitTests`).

Edge cases checked by exploration: the page at its top (over-pull still minimizes, as in Telegram); the person's own
page scrolled down; the start page; address editing (the keyboard disables the sheet's drag, as in Telegram); dark;
the collapsed bar.

**Things this could break.** The page's top 24 pt on a sheet (moved down, never covered); the bar's layout (⌄ shifts
‹ and the capsule: `bar-buttons-are-buttons`, the bar swipes); the otter's room over the bar; tree baselines (new
`relay-browser-grabber`, `relay-browser-minimize`); the page snapshot of the minimize animation (offset by the strip).

**Not tapped, because.** `relay-browser-grabber` is dragged, not tapped (a tap on it does nothing, as on Telegram's
header).
