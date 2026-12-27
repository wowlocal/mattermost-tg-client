# Floating otter: the agent's face in a Telegram-style floating window on every screen (spec, 2026-12-16)

Tier: **T2 new surface** (docs/relay-pipeline.md). Area(s): `otter` (new in tools/relay_qa/areas.json), and
`agent-control` for the sheet it opens and the setting it adds. Branch: `relay/otter` (iOS, from `relay/rc-2`
8d878ce360, whose last four commits after 1caf83439e are QA-runner fixes only) and `relay-otter` (Android, from
`relay-rc-2` afec9b2f6). Lead: otter lead (Opus). Plan reviewer: none run before the build (the coordinator asked
for the build in one pass); the independent Opus code review is stage 2b.

## The ask

The owner, verbatim: «we want floating выдра as vitalik assistant on any screen. implement!»

The mascot is a river otter in black sunglasses, sipping a pink brain smoothie through a striped straw.
The original reference placed the character in a floating window like Telegram's picture-in-picture video.
The otter is called «выдра» in Russian and «otter» in English.

What it is for the person: Виталик (the agent, a Hermes bot) has a face that is always there. One tap and they talk
to him (the agent's sheet from agent control); his window shows what he is doing (thinking, speaking, done, needs
you) without opening anything.

Owner decision over the earlier research: agent control's research had rejected «a floating orb on every screen»
(covers content and composers). The owner asked for exactly that; the window is therefore built to stay out of the
composer's, the tab bar's and the keyboard's way and can be tucked to the edge or hidden.

## Design source

- The full-body illustration shows both hind paws and the tail. It replaces the cropped portrait.
  The two clients share a square image with a transparent background. Native curves follow the straw and the lenses.
  The illustration covers 83.7% of the window height. The feet sit at 96% to leave room for the contact shadow.
- The window and its states: no mockup; follows Telegram's in-app video PiP (`OverlayMediaControllerNode` +
  `OverlayUniversalVideoNode`/`OverlayVideoDecoration`) for size class, shadow, drag, corner snapping, the fling to
  the edge (tucked, with the blur and Telegram's pull arrow `TGEmbedPIPPullArrowView`) and the springs.
- The long-press menu: Telegram's `ContextController` (as the sheet's ⋯ menu).

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| The otter window | the in-app video PiP of any screen | `RelayOtterController` (a top-level overlay `ViewController`, as `OverlayMediaControllerImpl`) with `RelayOtterWindowNode`; geometry from `RelayOtterGeometry` (RelayBrowserKit), a line-for-line port of `OverlayMediaControllerNode.nodePosition` / `nodeLocationForPosition` | four corners, 4 pt from the edges and safe area, top below the navigation bar (status bar + 44, as the PiP); release snaps to the corner the velocity points at (≥ 500 pt/s, the PiP's 30° sectors), 0.3 s spring (`kCAMediaTimingFunctionSpring`); Telegram's PiP shadow image (`Chat/Message/OverlayPlainVideoShadow`) |
| Tucked to the edge | the PiP flung off the side | same geometry (`isMinimized`: 40 pt left on screen), the blur + `TGEmbedPIPPullArrowView` (LegacyComponents) as `OverlayVideoDecoration.updateMinimizedEdge` | the arrow straightens while dragged and bends when tucked; a tap brings it back |
| Pinch | the PiP's pinch | the overlay's pinch recognizer | the window scales between 0.8× and 1.3×, kept |
| Long-press menu | the sheet's ⋯ menu / any ContextController over a reference | `makeContextController(… source: .reference(…))` presented in the window | Telegram's menu, items with Telegram's context-menu icons, haptic on open (`HapticFeedback().impact(.medium)`) |
| «Выдра спряталась · Вернуть» | «Chat archived · Undo» | `UndoOverlayController(.info(title:text:timeout:customUndoText:))` on the visible screen (agent control's `presentToast`) | 5 s, Undo «Вернуть» brings it back where it was |
| Settings row «Плавающая выдра» | any Telegram settings switch | `ItemListSwitchItem` on Settings › Ход работы агентов › Агент, own section with a footer (`ItemListTextItem`) | blocks style, Telegram's switch and haptic |
| Sheet ↔ otter | Telegram's PiP expanding back to the player / the player shrinking into the PiP | the agent's sheet (`ChatControllerImpl` modal card) is parked by the otter while it is collapsed (the same controller, as Telegram's `MinimizedContainer` keeps it) | swipe the sheet down → it shrinks into the otter (spring 0.4 s); tap the otter → the same sheet, same topic, same draft |

## Decisions

1. **One window, every screen.** `RelayOtterController` is a top-level overlay of the main window
   (`Window1.topLevelOverlayControllers`, next to Telegram's PiP controller and in-app notifications), so it is above
   every pushed screen, sheet and modal of the app; the keyboard window is always above it (an app cannot cover the
   keyboard, CLAUDE.md), so the window moves up out of the keyboard's way instead.
2. **Size and look.** rc-3 default (owner not answered yet; `RelayOtterDefaults` in RelayOtterGeometry.swift and
   Android's `RelayOtterGeometry.Defaults` are the one place to change it): 96×104 pt on a phone, 112×122 on an iPad,
   pinch 0.8–1.3×, corner radius 14. relay/otter shipped 124×136 pt on a phone and 148×162 on an iPad
   with corner radius 18. The PiP's shadow. Inside: a dark neon glass background (navy → violet gradient, a
   soft cyan/magenta rim light echoing the reference) that is the same in light and dark themes (it is a «video»), the
   cut-out mascot filling the lower 92 %, and a state rim/glow in the agent's colours (violet working, orange needs
   you, the call strip's colours: `RelayAgentStatusBarNode.agentColors` / `attentionColors`).
3. **Never over the composer, the tab bar, the keyboard or Telegram's minimized bar.** The bottom limit of the window
   is computed from what is actually on screen under its column: the floating tab bar (when the tab's root is the
   visible screen of that column), the chat's input panel (every visible chat, the agent's sheet excluded), the
   minimized bar, and the keyboard (layout input height). On an iPad split view each column counts only under itself.
   It is re-read on every layout change of the window and four times a second while the otter is up (a push, a pop,
   the composer growing); a change moves the window with the PiP's spring. If the space left is shorter than the
   window (landscape with the keyboard), the otter fades out until there is room.
4. **Default place: bottom right** (rc-3 default; relay/otter had top right, as Telegram's PiP), above the tab bar
   and the composer, clear of the search field and the first rows. The corner, tucked state and scale are kept
   (UserDefaults `relay.otter.*`) and survive relaunch.
5. **Hidden while something is in front of everything:** the agent's sheet (the otter *is* the sheet then), Telegram
   alerts, action sheets and other context menus, the media viewer, stories, a call's screen (private or group, with
   its preview and menus), the camera. It fades
   (0.2 s) and comes back when they go. Not shown before login, or while the account has no agent bot (nothing to
   talk to).
6. **States, procedural** (`RelayOtterMood`, pure, RelayBrowserKit):

   | Mood | Comes from | What the window does |
   |---|---|---|
   | `idle` | nothing below | breathing (scale 1 → 1.015, 3.2 s, anchored at the bottom), a sip every 7–11 s (a pink bead follows the bend of the straw), a sunglasses glint now and then; cyan rim |
   | `thinking` | the agent status strip is `working` (an agent task), or the agent bot is typing in its DM (`typingText` input activity), or a progress post of the agent arrived within 6 s | sips back to back (1.1 s), the brain in the cup glows and pulses, the rim turns violet and breathes |
   | `speaking` | the agent's answer post in its DM was posted or edited within the last 2.5 s (Hermes streams by editing; `MattermostSync.agentPostEvents`) | a head bob in time with three sound bars in the bottom-left corner; cyan rim pulse |
   | `needsYou` | the strip is `needsYou` («Нужны вы»: a task needs the person, or a pending question) | a bounce every 2 s, an orange rim and an orange «!» badge top-right; the label says «Нужны вы» |
   | `done` | the strip went `done` («✓ Готово»), or a `speaking`/`thinking` run ended with an answer | one jump with a trailing tail and a soft landing, a green ✓ badge for 2.4 s, then idle |

   Priority: needsYou > speaking > thinking > done > idle. The status strip at the top is unchanged (owner's choice
   in rc-1); the otter mirrors the same state, it does not replace it. Energy saving (`fullTranslucency` off) keeps the
   states as still images with the rim colour and badges, no looping motion.
7. **Tap → the agent's sheet** (agent control's `RelayAgentSheetHost.open`): the otter shrinks and fades into it; the
   sheet's context is the screen under it, as from the tab-bar button. The sheet's swipe-down (and a navigation from
   the sheet) **collapses it back into the otter** instead of Telegram's minimized bar: the sheet shrinks into the
   otter's frame and the otter takes it with a small bounce; the chat controller is kept (parked, like
   `MinimizedContainer` keeps it), so a tap brings back the same topic and draft. With the otter off, the minimized bar
   works exactly as in rc-2. **Why the otter and not the bar too:** two handles for one conversation at the same time
   (a bar at the bottom and a face in the corner) is not something Telegram ever shows; the PiP pattern is «the
   player became the floating window», so the sheet becoming the otter is the Telegram-like reading of the reference.
8. **Long press → Telegram's context menu:** «Спросить про этот экран» (opens the sheet with the screen as context
   and «Что на этом экране?» typed in its composer, ready to send), «Сказать голосом» (rc-4: opens the sheet with
   Telegram's voice recorder running, locked as after the slide up; it was the tab-bar button's long press),
   «Скрыть выдру» (the otter flies off its edge,
   the setting goes off, and the toast «Выдра спряталась · Вернуть»), «Настройки» (Settings › Ход работы агентов ›
   Агент, the otter's row in view).
9. **Bringing it back:** Settings › Ход работы агентов › Агент › «Плавающая выдра»; rc-4: «Показать выдру» in the long-press
   menu of the browser button left of the tab bar (TABS-F9; listed only while the otter is hidden); «Показать выдру»
   in the sheet's ⋯ menu while hidden; the toast's «Вернуть»; and the agent itself (`relay_settings_set relay.otter
   true`).
10. **Setting `relay.otter`** («Плавающая выдра» / "Floating Otter"), bool, on by default, device scope, in the
    registry and the catalog (page `agent`, row `relay/agent/otter`, synonyms выдра, otter, маскот, mascot, виталик в
    окне), so the agent lists, reads and sets it as any other setting (toast and Undo included).
11. **iPad:** the window is a little larger; split view keeps one window for the whole screen, the corner geometry is
    the window's, the bottom limit per column (decision 3). Slide Over and Stage Manager windows use their own size.
12. **Android:** the same states, menu, setting and flows; Telegram-Android's own PiP overlay patterns (the
    `PipRoundVideoView` / `PhotoViewer` PiP drag-and-snap code) as the base, drawn in the activity's window (not a
    system overlay: no permission prompt). Details in «Android».

## Acceptance flows

Standard invariants apply (one otter at a time; hide removes exactly it; cancel/back changes nothing; the corner,
tucked state and the setting survive a relaunch). Setup uses the debug remote's `otter do=…` (SETUP-logged) only to
put the window in a known place or force a mood for screenshots; moods in flows are driven by the agent's real state
seeds (`agent-browser do=island-demo state=…`, the same model the strip reads) or the dev bot.

**OTTER-F1 (always there).** After login, on the chat list → the otter window is in the top-right corner below the
navigation bar → opens a chat, a thread, Settings › Оформление, a profile, the browser → still true: the otter is on
each, its frame never intersects the composer, the tab bar or Telegram's minimized bar; exactly one otter.
(`otter/always-there`)

**OTTER-F2 (drag and snap).** The person drags the otter to the lower left and lets go → it springs into the
bottom-left corner above the tab bar → opens a chat → still true: it sits above the chat's composer (not over it) →
kill and relaunch → it comes back bottom-left. (`otter/drag-snap`)

**OTTER-F3 (keyboard).** In a chat with the otter bottom-right, the person taps the composer → the keyboard rises and
the otter moves up with it, staying above the composer → dismisses the keyboard → the otter returns to its corner.
(`otter/keyboard`)

**OTTER-F4 (tuck to the edge).** The person flings the otter off the right edge → it tucks: 40 pt left showing, blurred,
with Telegram's arrow → tap → it comes back to its corner → still true: one otter, nothing else changed.
(`otter/tuck`)

**OTTER-F5 (tap opens the sheet, collapse back).** Tap the otter on Settings › Уведомления → the agent's sheet opens
on the agent's topic with «Контекст · Настройки › Уведомления»; the otter is gone while the sheet is up → the person
types «привет» without sending and swipes the sheet down → it shrinks into the otter; no minimized bar appears; Settings ›
Уведомления is unchanged → taps the otter → the same sheet with «привет» still in the composer → ✕ → the otter is back,
no bar. (`otter/sheet-collapse`)

**OTTER-F6 (long-press menu).** Long-press the otter → Telegram's context menu «Спросить про этот экран», «Скрыть
выдру», «Настройки» → tap outside → the menu closes, nothing changed → long-press → «Настройки» → Settings › Ход
работы агентов › Агент with «Плавающая выдра» on. (`otter/menu-settings`)

**OTTER-F7 (ask about this screen).** On a chat, long-press the otter → «Спросить про этот экран» → the sheet opens
with «Контекст · Чат: Town Square» and «Что на этом экране?» in the composer → send → the post carries the screen
context (`props.relay_context.screen.kind = chat`). (`otter/ask-screen`)

**OTTER-F8 (hide and bring back).** Long-press → «Скрыть выдру» → the otter leaves; the toast «Выдра спряталась ·
Вернуть» → still true after the toast: no otter on the chat list, a chat or Settings; the setting reads off; after a
relaunch still none → Settings › … › Агент › «Плавающая выдра» on → it comes back where it was. Also: hide again,
long-press the browser button left of the tab bar → «Показать выдру» → the otter is back (the menu lists it only while
the otter is hidden). (`otter/hide-restore`) Long-press → «Сказать голосом» → the sheet opens with the recorder
running → «Отмена» → nothing sent. (`otter/menu-speak`)

**OTTER-F15 (rc-4: not in an agent's chat).** The owner: «когда мы зашли в виталика нет смысла показывать floating
кнопку». In a chat with an agent bot (its DM, a thread or topic of it; on the iPad the chat in the detail column) the
otter fades out where it is (no visit to the top corner) and fades back in at the same place when the person leaves; an
ordinary chat keeps the top-corner visit (OTTE-014/015); the browser or the sheet opened from the agent's chat follow
their own rules. iOS and Android. (`otter/hidden-in-agent-chat`, `android/otter-hidden-in-agent-chat`)

**The otter is the only agent entry (rc-4, the owner: «кнопка в таббаре с агентом дублирует функцию floating кнопки
виталика», then «…вставим кнопку для открытия браузера»).** The round slot left of the tab bar is the person's browser
(docs/relay-browser-tabs-spec.md, TABS-F9). With the otter hidden the agent is reached through its chat, Settings, and
«Показать выдру» in the browser button's menu.

**OTTER-F9 (the agent turns it off and on).** The agent sets `relay.otter` false → the otter leaves and the change
toast «Агент: Плавающая выдра → Выкл · Отменить» shows → Отменить → it is back. (`otter/agent-setting`)

**OTTER-F10 (thinking).** An agent task starts working (strip violet «Агент работает») → the otter's mood is
`thinking` (violet rim, faster sips, the brain glows) → the task needs the person (strip orange «Нужны вы») → `needsYou`
(orange rim, «!» badge, bounce) → the task finishes («✓ Готово») → `done` (jump, ✓) → `idle`.
(`otter/moods-task`)

**OTTER-F11 (speaking).** The person writes to the agent in its DM; while the bot types → `thinking`; while its answer
streams (edits) → `speaking`; after it → `done`, then `idle`. (`otter/moods-reply`, real dev bot)

**OTTER-F12 (not over everything).** With the otter up: a message's long-press menu, an alert («Удалить чат?»), the
media viewer, a call's screen → the otter fades out while each is up and comes back after.
(`otter/hidden-under-modals`, `calls/group-banner-otter`)

**OTTER-F13 (iPad split).** On the iPad, the chat list left and a chat right: drag the otter bottom-left → it sits
above the tab bar of the left column; drag bottom-right → above the chat's composer in the right column; the
keyboard in the right column lifts only a right-side otter. (`otter/ipad-split`)

**OTTER-F14 (sheet minimize with the otter off).** With «Плавающая выдра» off, the sheet's swipe-down goes into
Telegram's minimized bar exactly as in rc-2 (agent-control/sheet-minimize passes with the otter off).
(`agent-control/sheet-minimize`, `agent-control/bar-close-relaunch`)

Edges, each in a flow or its own scenario:

- Light / dark (the window is the same neon in both; the shadow and the context menu follow the theme); RU / EN
  (menu, toast, settings row, VoiceOver label follow Telegram's language); Dynamic Type does not scale the window (as
  the PiP).
- iPhone small (17e): the window is the same size; with the keyboard up in landscape it fades out (no room).
- Rotation: the window keeps its corner.
- Call: the call's bar at the top moves the top limit down; the call screen hides the otter.
- Two accounts: the otter follows the account on screen (its agent bot).
- Agent bot missing (fresh account without a bot DM): no otter, nothing to tap.

## Things this could break

- **Agent control's sheet minimize** (`agent-control/sheet-minimize`, `agent-control/bar-close-relaunch`,
  `agent-control/sheet-navigate`, `agent-control/sheet-vs-dm`, `agent-control/nav-return-toast`): with the otter on (the
  default) the sheet collapses into the otter instead of the bar. Those scenarios turn the otter off first and
  re-run; new ones cover the otter path.
- **Taps near the corners**: the otter takes touches only on itself, but a scenario or a person tapping the top-right
  of the chat list (search field's right end, the compose button below the bar) can hit it. Every scenario that taps
  there must still pass (`smoke`, `agent-control`, `browser`, `hub`, `chat`): the runner parks the otter tucked on
  the left edge for scenarios outside the otter area? **No:** the runner leaves the app as a person has it; scenarios
  that fail because the otter covers their target are bugs of the otter's placement and get filed.
- The status strip and the call bar (the top limit reads the layout's status bar height), Telegram's video PiP (both
  can sit in the top-right; the PiP is above the otter in z-order), in-app notification banners (above the otter),
  the agent's toasts (they sit above the composer, the otter above them may overlap at the bottom corners: checked in
  `otter/drag-snap`), the browser (its bottom bar counts as a composer? see Design), the Hub panel and the Apps drawer.
- Performance: the 4 Hz layout read and the looping animations (CALayer animations only, no timers per frame) on the
  chat list scroll.

## Motion

Both clients sample the same 0.96 s timeline in RelayOtterMotion. The crouch reaches its lowest point at
115 ms. The paws leave the floor after 170 ms. The check appears on takeoff and the lenses catch the light.
The apex is at 390 ms. The tail lags behind the body and the paws rotate independently. The body absorbs
the landing at 610–792 ms. A smaller version repeats every two seconds when the agent needs help.

- Test thinking → done and speaking → done. Check for one jump and an unobstructed face at the apex.
- Repeating done, opening the app again and restoring the window must not replay the jump.
- Interrupt a jump with another status. Check that the old badge and motion disappear.
- Check still poses with Reduce Motion or energy saving enabled. The border and badge convey the status.
  On Android, both the sticker animation setting and the system animation setting apply.
- Check the idle window after eight seconds and wake it by touch or with a new agent event.

## Testability

Identifiers (`accessibilityIdentifier`, localized label, button trait):

- `relay-otter` — the window. Label «Виталик» (the agent's name), value = the mood (`idle`, `thinking`, `speaking`,
  `needsYou`, `done`) plus `tucked` when tucked, hint «Нажмите, чтобы поговорить; удерживайте для меню» / "Tap to
  talk; hold for the menu". Button trait. VoiceOver: activate opens the sheet; the custom actions are the menu's
  items.
- The «!» / ✓ badge is part of the window's element: its value gains ` badge` while it shows (a child of an
  accessibility element is not in the tree). VoiceOver's custom actions are the menu's three rows.
- Menu items (ContextController rows have no identifiers; scenarios tap them by text through OCR): «Спросить про этот
  экран» / "Ask About This Screen", «Скрыть выдру» / "Hide Otter", «Настройки» / "Settings", and in the sheet's ⋯
  menu «Показать выдру» / "Show Otter".
- The switch row «Плавающая выдра» in Settings › … › Агент, by its label (Telegram's `ItemListSwitchItem` carries no
  identifier, as the page's other rows).
- `relay-otter-hidden-toast` (the toast's tag) and its action «Вернуть» / "Undo".
- Debug remote (setup only): `otter do=state` (enabled, visible, why hidden, mood, frame, corner, tucked, scale,
  bottom limit per side, the sheet parked or not); `otter do=place corner=tl|tr|bl|br [tucked=1]`; `otter
  do=mood mood=idle|thinking|speaking|needsYou|done|auto` (forces the drawn mood, for the per-state screenshots
  only); `otter do=reset` (top right, untucked, 1×, on).

### Not tapped, because

Nothing: the window is the only identified control (`relay-otter`); the menu rows and the settings switch are tapped by
their text.

## Design (implementation plan)

### iOS code map

| Piece | Where |
|---|---|
| `RelayOtterGeometry` (corners, the PiP's fling sectors, tuck, the position for a corner given the insets and the bottom limits per side), `RelayOtterMood` + `RelayOtterMoodState` (inputs → mood, next change) | `RelayBrowserKit` (pure; `RelayOtterGeometryTests`, `RelayOtterMoodTests`) |
| `RelayOtterController` (top-level overlay, hit-testing only the window, pan/pinch/tap/long-press, visibility, the 4 Hz obstruction read) | `TelegramUI/Sources/RelayAgentControl/RelayOtter.swift` |
| `RelayOtterWindowNode` (background, mascot layers, rim, badges, the tucked blur + arrow, the mood animations) | `TelegramUI/Sources/RelayAgentControl/RelayOtterWindowNode.swift` |
| Obstructions: the tab bar's view (`TabBarController.relayTabBarView`, new), each visible chat's input panel (`ChatControllerImpl.relayInputPanelFrameInWindow`, new), the minimized container, the keyboard | `RelayOtter.swift` + two small accessors |
| Mood inputs: the agent strip model (a new observer next to `AgentBrowserSession.islandStatusBar`: `RelayAgentStatusBar.otterObserver`), the agent DM's typing (`account.allPeerInputActivities()`), the agent's posts and edits (`MattermostSync.agentPostEvents`) | `RelayOtter.swift`, `RelayAgentStatusBar.swift` |
| Sheet ↔ otter: `RelayAgentSheetHost.minimize` → `collapseIntoOtter` when the otter is on (snapshot fly, `filterController`, the controller parked); `open` re-pushes the parked controller | `RelayAgentSheet.swift` |
| Menu, hide toast, «Показать выдру» in the sheet's ⋯, the tab-bar button's long press | `RelayOtter.swift`, `ChatControllerOpenPeer.swift`, `RelayAgentSheet.swift` |
| Setting: catalog entry, registry entry, the switch on the Агент page | `RelaySettingsCatalog.swift`, `RelaySettingsEntries.swift`, `RelayAgentSheet.swift` |
| Full-body art at @2x and @3x, with native highlights | `TelegramUI/Images.xcassets/Relay/` |
| Install: `RelayAgentControl.install(app:)` adds the controller to the main window's top-level overlays (idempotent per window) | `RelayAgentControl.swift` |

### Android

Same ids, flows and states. `org.telegram.relay.agent.RelayOtter` (a `FrameLayout` in the `LaunchActivity`'s
decor, above the fragments' layout and below dialogs), drag/snap/fling ported from Telegram-Android's PiP
(`PipRoundVideoView`'s corner snapping and `PhotoViewer`'s PiP animator), the same `RelayOtterGeometry` /
`RelayOtterMood` logic in Java (unit-tested on the JVM), the bottom limit from the visible fragment's
`ChatActivityEnterView` and the bottom tabs, the keyboard from the window insets; long press → Telegram-Android's
`ItemOptions` menu; toast → `BulletinFactory.createUndoBulletin`; setting row in the Agent page; drawables in
`drawable-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}`. The sheet's minimize goes into the otter as on iOS when it is on.

### Risks

- The parked sheet: the same `ChatControllerImpl` re-pushed after `filterController` (what `maximizeViewController`
  does) — covered by `otter/sheet-collapse` (draft kept).
- A top-level overlay is above Telegram's in-app presentations (alerts, menus): handled by fading out (decision 5).
- Scenarios of other areas tapping under the top-right corner (see «Things this could break»).

## Tests

- Unit (`tools/relay_qa/unit.sh`, RelayBrowserKit on Mojo): `RelayOtterGeometryTests` (corner from position, each fling
  sector from each corner, tuck decision, positions with insets, bottom limit per side, no-room), `RelayOtterMoodTests`
  (priority, speaking window, done after speaking, done from the strip, next change times), catalog test for
  `relay.otter`.
- Scenarios: `tools/relay_qa/scenarios/otter/` (one per flow above), matrix `ac` (iPhone light RU, iPhone dark EN,
  iPad RU); Android `scenarios/android/otter_*.py`.

## Review and decisions

**Independent Opus review (stage 2b, 2026-12-16)** on 442e9149a1: 2 blockers, 4 majors, 10 minors. All fixed:

| # | Finding | Fix |
|---|---|---|
| 1 | Blocker: chat-list and message long-press menus live in the root's global overlay containers, which the window's walk never visits: the otter stayed over them and took their taps (also seen by `otter/hidden-under-modals`) | `hideReason` also walks `root.globalOverlayControllers` and `overlayControllers`; pushed full-screen screens (stories, camera, editor) checked by class |
| 2 | Blocker: the parked sheet (strong) survived an account switch or logout and came back in the other account | account change and logout reset the sheet host; `open` drops a sheet of another account; logout stops the otter's subscriptions and timer |
| 3 | Major: a screen pushed from the sheet left the otter over the sheet's stack and a tap did nothing | hidden while the sheet is anywhere on the stack; `open` pops back to the sheet |
| 4 | Major: in a bottom corner the otter covered the Undo of agent toasts | while an agent toast (or the otter's own) shows, the bottom limit rises 76 pt above the chrome |
| 5 | Major: the otter's own menu is drawn under it and the otter still took taps | the window takes no touches while its menu is up (a tap closes the menu) |
| 6 | Minor: the 4 Hz timer ran while off, in the background and after logout | early out when off, inactive or logged out (timer stopped) |
| 7 | Minor: the bar and the otter could both be up | hiding the otter closes the parked sheet (draft kept); turning it on takes the sheet out of the bar; `prefill` also on the bar path |
| 8 | Minor: z-order with Telegram's video PiP | inserted under the PiP controller |
| 9 | Minor: the collapse animation spilled out of the window | a clipping frame animates from the card to the window, the picture scales to its width |
| 10 | Minor: hold-then-drag opened the menu and dragged | long press and pan are exclusive |
| 11 | Minor: «Скрыть выдру» on a tucked window vanished | it flies off from its edge |
| 12 | Minor: energy saving / Reduce Motion not followed live | re-read every tick; Reduce Motion stops the looping motion |
| 13 | Minor: no VoiceOver actions; badge unreachable | custom actions; the badge is in the window's value |
| 14 | Minor: bottom-right covered the chat's scroll-to-bottom button | the composer obstruction starts at the navigate buttons |
| 15 | Minor: pinching restarted the animations every frame | restart once at the end |
| 16 | Minor: another session's empty model could wipe the mood | only the session of the account on screen feeds the otter |

Found by the first scenario run (442e9149a1, ac-1): the state rim's glow used a filled shadow path and tinted the whole
window in speaking/needs-you/done (now a stroke); `done` after an agent task now lasts as long as the strip's own «✓
Готово» (4 s); a tucked window is in the accessibility tree by its visible edge; the top limit is status bar + 52 (the
glass bar's round buttons reach lower than Telegram's PiP assumes).

Also found, outside this feature (agent control, rc-2): `RelayInterruption.busy` walks the window the same way, so a
chat-list or message context menu does not count as «modal» for the never-yank rule.

## Status (2026-12-16)

- iOS `relay/otter`: build c1e562b684 (`~/relay-builds/qa/ipa/c1e562b68457aa247b966ed404f3a185411cb8e9.ipa`).
  RelayBrowserKit 129/129 on Mojo (the otter's geometry and mood suites included). All 14 otter scenarios pass on
  ac-1 (iPhone Air, light, RU: runs `…-otter-final-phone`, `-b`, `-c`), and moods, menu, tuck, sheet collapse, drag in
  dark (`…-otter-dark`, night mode set by the debug remote: the `ac` matrix's dark/EN variant does not switch
  Telegram's theme or language on this lane). iPad (ac-ipad, dark): `otter/ipad-split`, `otter/hidden-under-modals`, moods and tuck pass (`…-otter-ipad`, `-b`).
- The keyboard's rise (OTTER-F3) is not exercised on the lanes: their simulators type through a hardware keyboard, so
  no on-screen keyboard comes up; the scenario checks the focused composer and the geometry tests pin the rule.
- agentctl is signed in on ac-1, ac-ipad and the Android lane: the dev bot's `ui_*` commands go to whichever device is
  active, so the lanes run one at a time (the otter's scenarios read their own device's screen).
- Android `relay-otter` 0e6746c1e (`~/relay-builds/qa/apk/relay-otter-0e6746c1e.apk`): JVM 857 tests (otter 32); 11
  Android otter scenarios pass on emulator-5680; F10 written, not run (page commands ignore `origin_device`).

## rc-3 round 2 (otter2, 2026-12-18)

Fixed from the UX review of d7aac2b422 and QA (each with a regression scenario, `tools/relay_qa/regressions.json`):

- **OTTE-004:** reopened from the otter, the sheet got the otter back over it after the tap's 1.2 s grace: `open`
  let the sheet out of the otter before reading the screen under it, and that read samples the composer
  (`RelayInterruption.sample` → `RelayAgentSheetHost.noteState`), which forgot a sheet neither parked nor on the stack.
  The sheet now leaves the otter after the push; the otter also stays hidden while any agent sheet is on the root stack.
  `otter do=state` carries the host's recent events (`sheetEvents`) and the stack.
- **OTTE-002 / BROW-069 / OTTE-012:** avoid-zones (decision 3) now include the browser's whole bottom controls (its
  bar, Telegram's toolbar and the agent's bar: the height its toasts rise by, AGEN-018, over the browser's own bottom
  inset; the root's safe area was 0 on the iPhone), the tab overview's bottom bar, and Telegram's bars that take the
  tab bar's place (`Display.RelayBottomChrome`; the chat list search's filter strip registers itself).
- **OTTE-003:** Telegram's component alerts (`AlertScreen`, as the browser permission question) and UIKit
  presentations count as «in front of everything» in `RelayScreenDescriptor.attentionHolder`.
- **OTTE-006:** the card's flight into the otter (and into the iPad's agent button) is committed before the stack
  changes and starts with the swipe's speed (Telegram's minimize spring); the modal's own dismissal fades the dim.
- **OTTE-009:** the hide toast is «Выдра спряталась · Вернуть».
- **OTTE-013:** «done» comes once when an answering turn's work is over (the progress window, the strip, typing), not
  only in the 2.4 s after the answer.
- **AGEN-016 polish:** into Telegram's bar the sheet's header fades out (0.1 s) and the bar's in (0.15 s), one after
  the other.
- `otter do=reset` goes through `setEnabled`.

**OTTE-014 (round 4, replaces OTTE-011's room):** the chat's history keeps Telegram's layout (OTTE-011's extra room
under the newest message read as a chat not scrolled to the bottom: a ~230 pt band). Instead, in a chat (the chat on top
of the root stack, not the agent's sheet) an untucked window in a bottom corner moves, with one spring as Telegram's PiP
between corners, to the same side's top corner just under the navigation bar and the pinned or header panels
(`ChatControllerNode.relayHistoryTop`, recorded at each layout). There it covers only older messages, which scroll
under it; the newest message, the composer and the scroll-to-bottom button stay clear. It goes back to its bottom
corner when the person leaves the chat. The saved corner does not change (a visit place: `otter do=state` has
`shownCorner`, `visit`, `chatTop`); a drag during the visit wins and is saved as any drag. A top-corner window stays
there, under the chat's header. Android does the same (OTTE-015). **BROW-055 (round 3, narrowed in round 4 for
CHAT-029):** only the browser's ⋯ menu (`ContextController.relayDismissWhenScrolledAway`) closes when dragged until
less than a third of it is on screen; every other menu, a message's above all, is Telegram's (a long message's menu
scrolled to read its start stays open). **BROW-072:** the tab overview's bottom-bar zone (round 2)
holds on the iPad too.

## For the owner to decide

1. **Sheet ↔ otter:** the swipe-down now goes into the otter (not Telegram's minimized bar) while the otter is on. Keep,
   or keep the bar too?
2. **Size:** 124×136 pt on a phone (pinch 0.8–1.3×). Smaller by default?
