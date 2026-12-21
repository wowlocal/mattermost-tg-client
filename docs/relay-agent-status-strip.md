# Agent status strip: the agent's state as Telegram's call bar (spec, 2026-12-15)

Tier: **T1 change** (an existing indicator moves to a Telegram component; docs/relay-pipeline.md). Area(s): `browser`
(tools/relay_qa/areas.json; the strip lives in RelayAgentSession and RelayBrowserKit, the bar's background in
TelegramCallsUI, the row under a call in Display). Branch: `relay/rc1-strip` from `relay/rc-1`. Lead: iOS lead
(Opus). Plan reviewer: none (T1).

## The ask

The owner chose **option C, the Telegram-call-style status strip**, for rc-1: the agent's running state shows as the
strip Telegram uses for a call, instead of the floating «island» that covered navigation-bar titles and buttons
(CHAT-010, BROW-024, BROW-044, BROW-045, BROW-053). The standard: «the app must feel perfectly like Telegram»
(`~/relay-builds/qa/TELEGRAM-PARITY.md`) and «no obvious bugs, UI/UX and everything».

## Design source

No mockup: follows Telegram's call bar (`CallStatusBarNodeImpl`, the in-call status bar of any screen during a call)
and, during a call, Telegram's minimized media panel under the bar. qa-chat's strip (commit d290642a4c) is the
starting point: violet while the agent works, orange when the person is needed.

| State | What the person sees |
|---|---|
| working | violet bar with Telegram's call waves; «**Агент работает** · DNS · корзина» / «**Agent working** · …» (13 pt, state semibold, the task regular) at the bottom of the bar; navigation bars moved down |
| needs you | the same bar turns orange (animated colour change, as a call going from muted to speaking): «**Нужны вы** · Запись МИД · Минск» / «**Needs you** · …» |
| person has the page | violet: «**Страница у вас** · …» / «**You have the page** · …» |
| done | violet: «✓ **Готово** · DNS · корзина» / «✓ **Done** · …» for 4 s, then the bar slides up and away as the call bar does when a call ends; the bars move back up |
| background tabs only | violet: «🌐 2 фоновые вкладки» (the app's background tabs, which the island also carried) |
| more tasks | the named task plus « +N» |
| during a call | the call's own bar on top; the agent's line is a 37 pt row under it in the same colours |

## Telegram reference

| Surface | Telegram screen it mirrors | Component used | Must match |
|---|---|---|---|
| The strip | the in-call status bar (any screen during a call) | `RelayAgentStatusBarNode: CallStatusBarNode` on `NavigationController.setForceInCallStatusBar`, background `CallStatusBarTintedBackgroundNode` (TelegramCallsUI: the same `CallStatusBarWavesLayer` as `CallStatusBarNodeImpl`) | bar height (status bar + 20 pt with a Dynamic Island, + 12 pt with a notch, 40 pt minimum, 22 pt in compact landscape: Display's own rule), 24 pt content line at the bottom, 13 pt white text, the waves and their motion, the slide in/out (`animatePosition` from −64 − overhang, 0.3 s), the navigation bars moving down, energy saving (flat bar) |
| Colour change working → needs you | a call's state change (muted → speaking) | `CallStatusBarWavesLayer.updateColors(animated:)` | animated gradient change, no jump |
| Strip during a call | Telegram stacks its music / live-location panel under the call's bar | `NavigationController.setInCallStatusBarAccessory` (Display, MATTERMOST) with a `RelayAgentStatusBarNode(placement: .row)` | the call's bar keeps the top and its tap; the row is `MediaNavigationAccessoryHeaderNode.minimizedHeight` (37 pt) tall, full width, under it; the bars move down by both |
| Tap | a tap on the call bar opens the call | the window's `inCallNavigate` (bar) or the row's own tap; VoiceOver's double tap through the strip view's `accessibilityActivate` | opens the task (one task needing the person, or the only task), else the task list (the tab overview). On a phone the bar's upper part is the system status bar, whose touches never reach the app (as with Telegram's call bar): the strip is tapped on its line of text; VoiceOver activates it directly |

### During a call: the choice and why

Telegram never shows two things in its status bar; during a call the call owns it. What Telegram does with a second
running thing during a call (music playing, live location shared) is a **panel stacked under the call's bar**, the
call's bar staying first. The strip does the same: when a call's node holds the bar, the agent's line becomes a row
under it (37 pt, Telegram's minimized media panel), with its own tap; the call's bar keeps its tap (opening the call).
When the call's bar leaves (call ended, or the call screen covers it), the strip goes back into the bar. Rejected:
*alternating* the bar's text between the call and the agent (Telegram never alternates its call bar, and the person
could not tell which one a tap opens), and *the floating pill* (the bug this replaces).

How it is placed: one rule, checked on every change of the agent's state and twice a second while a call runs (the
call's bar comes and goes with the call screen): «if the in-call bar holds someone else's node, the strip is the row
under it; otherwise the strip is the bar». Display's `StatusBar` now swaps a newly set node in place (before, a call
starting while the strip showed left the strip drawn while the call's node was held), and Relay removes the bar only
when it holds its own node, so the strip can never take a call's bar away.

How it was tested: the debug remote's `agent-browser do=fake-call on=1` puts a call-looking bar (Telegram's waves in
a call's blue, «QA Call 00:42») on the navigation controller with the same `setForceInCallStatusBar` call
`SharedAccountContext` makes for a real call; the strip only looks at which node holds the bar, so the fake and a
real call take the same path. A real LiveKit call on the simulator (mmdev calls plugin, two accounts) was not placed:
see «Not tapped, because».

## Acceptance flows

Standard invariants apply (create adds exactly one; close removes exactly that one; cancel/back changes nothing).
The agent's state is seeded with the debug remote's demo task (`agent-browser do=island-demo state=…`), which drives
the same model the strip reads; what the person does is real input.

**STRIP-F1.** An agent works while the person is on the chat list → sees the violet strip «Агент работает · DNS ·
корзина» at the top, the chat list's «Чаты» moved below it → opens a chat → still true: the strip is still there,
the chat's name, back button and avatar are below it; no floating island anywhere. (`strip/appears-working`)

**STRIP-F2.** The agent needs the person → the strip turns orange and reads «Нужны вы · Запись МИД · Минск» → still
true: the strip keeps its place and height (nothing jumps); nothing covered. (`strip/needs-you`)

**STRIP-F3.** Person taps the strip → the task opens: the only task or the one needing them (its page), else the task
list (tab overview) → closes the overview with «Готово» → still true: the strip is still there, saying the same, and
the chat list is unchanged. (`strip/tap-opens-task`)

**STRIP-F4.** The agent finishes → the strip reads «✓ Готово · DNS · корзина» (no step icon left) → after 4 s it
slides up and away → still true: the navigation bar is back where it was before the strip; no island appears.
(`strip/done-leaves`, `strip/regress-chat010-done`)

**STRIP-F5.** With the agent working, and needing the person, on the chat list (title, «Изм.»/Edit, the Hub hint,
compose), in a chat (name, back button with its counter, avatar), and in the browser (address field) → nothing in a
navigation bar is under the agent's state: no control's or title's frame (accessibility tree) and no bar text (OCR)
intersects the strip's frame → still true on a phone and on an iPad (split view, both columns' bars).
(`strip/nav-not-covered`, regressions `strip/regress-brow024-titles`, `strip/regress-brow044-hub-hint`,
`strip/regress-brow045-ipad-bars`, `strip/regress-brow053-edit-counter`)

**STRIP-F6.** A call starts while the agent works → the call's bar takes the top, the agent's line becomes the row
right under it, saying the same; nothing covered → person taps the row → the task list opens (not the call) → the call
ends → still true: the call's bar leaves and the strip goes back up into the status bar; no floating island at any
point. (`strip/during-call`)

Edge cases:

- 0 / 1 / many: no task: no strip; one: named; several: named + « +N»; a task without a page here: the tap opens the
  task list (it did nothing before).
- light / dark (the waves' dark appearance), RU / EN (Telegram's in-app language, `AgentBrowserSession.telegramLanguage`),
  Dynamic Type AX sizes (the bar's 13 pt follows Telegram's call bar, which does not scale; the bars below it do).
- iPhone with Dynamic Island, with a notch, without either (17e), landscape (22 pt bar, as a call), iPad split view.
- The minimized browser strip (bottom), Telegram's media player panel (under the navigation bar, moves down with it),
  a sheet over a screen (modal containers sit under the in-call bar and lay out below it, as during a call).
- Energy saving on: a still bar without waves (as the call bar).
- The waves' motion (PERF-004): they move only for a moment when something happens, then rest as a still frame
  (below, «Waves: bursts, not a loop»). Low Power Mode, the app in the background, the strip off-screen: no motion at
  all, the still frame.
- The Live Activity (the system Dynamic Island while the app is in the background) is unchanged.

## Things this could break

The call bar itself (Display `StatusBar` swap, `NavigationController` layout): a real 1:1 and group call's bar must
still appear, open the call on tap and leave when the call ends (calls area). The island's other users: the
background tabs' capsule (`islandActive` stays as before, so the capsule stays away while the strip carries the
background tabs), the task list, the tab overview, Live Activity. Screens that read `layout.statusBarHeight`
(every navigation bar, sheets, the browser).

## Testability

- The strip and the row: `relay-agent-status-bar` (button trait), label = its text, value = `working` | `needsYou` |
  `done` | `background`, hint «Открывает задачу агента» / «Opens the agent's task».
- The fake call's bar: `relay-debug-fake-call-bar` (debug remote only).
- Debug remote (setup only): `agent-browser do=island-demo state=working|needs|done|off [count=N] [title= site= bot=]`;
  `do=fake-call on=1|0`; `do=island-strip on=0|1` (the floating island back, as a fallback); the state dump has
  `strip` {enabled, placement bar|row|none, text, kind, callOngoing, fakeCall}.

### Not tapped, because

- `relay-debug-fake-call-bar` — the fake call's own bar: a tap on it goes to the call (Telegram's path), which the
  fake has none of; the real call's tap is unchanged code.
- A real LiveKit call (two mmdev accounts, the calls plugin) was not placed per run: costly on a simulator; the strip
  decides only by which node holds the bar, which the fake sets through the same call as `SharedAccountContext`.
- `relay-island`, `relay-island-open` — the floating island is no longer shown (debug fallback only).

## Design

- `RelayBrowserKit/RelayAgentStrip.swift` (pure): the strip's kind, words and tint from `RelayIslandModel`;
  `RelayIslandModel.Task.finishedAt` (set from `AgentTask.finishedAt` when the done panel comes); `doneLinger` 4 s,
  `nextChange` for the refresh. Words in `AgentStrings` (`agentWorking`, `stripHint`).
- `RelayAgentSessionRelay/RelayAgentStatusBar.swift`: `enabled` defaults to true (UserDefaults
  `relay.agent.islandStatusBar` only switches it off); `sync()` puts the strip on the bar or the row; the window's
  `inCallNavigate` opens the task only while the bar holds the strip; the fake call for the debug remote.
- `TelegramCallsUI/CallStatusBarTintedBackgroundNode.swift`: the call bar's waves in any two colours.
- Display: `NavigationController.setInCallStatusBarAccessory`, `forceInCallStatusBarNode`; `StatusBar` swaps a node in
  place and routes touches on the accessory row to it.
- `AgentBrowserSession.islandTapped`: a task it cannot open falls through to the task list.

## Waves: bursts, not a loop (PERF-004, 2026-12-21)

Telegram's call bar moves its waves for as long as it shows; a call is short and its waves follow the audio. An agent
task keeps the strip up for minutes, and the same waves (`LiquidGlassShapesLayer`, Metal, `SharedDisplayLinkDriver` at
60 fps) cost ~43 % of a core on the simulator for all of it: the render server compositing four dedicated Metal
surfaces a frame, the simulator's `backboardd` logging an `IOSurfaceQueryTransactionList` fault and an «Activity for
state dumps» activity for each of them (~1 100 messages/s, which `diagnosticd` then ingests), and Relay's main thread
drawing (~27 ms/s). So the strip keeps Telegram's look and motion, but in bursts:

| When | Waves |
|---|---|
| the strip appears; its state changes (working → needs you → done, «Страница у вас»); it names another task or « +N» | 2.5 s at full speed, then 0.9 s slowing to a stop |
| the agent's next step (the task's step icon changes) | 1.5 s, at most once every 30 s (a model's turn is a few seconds: every step would be a loop again) |
| otherwise | a still frame: the waves keep the shape they stopped in; the display link is off and nothing is drawn |
| Low Power Mode, the app in the background or going there, the strip out of the window | none; a burst under way stops where it is and does not resume |
| energy saving (`fullTranslucency` off) | the flat bar, as before |

The second loop of an agent task was the **page glow** (`RelayAgentPageGlow`, docs/relay-browser-v2.md 2.3): its
opacity breathing (60 fps, a shadowed outline round the full-screen web view) ran from a command until 20 s after the
last one, so for the whole task, on the page on the offscreen stage that nobody sees: with the waves at rest the
simulator still ran at ~34 %, the same IOSurface faults included. The glow now breathes only in a window and off the
stage (`AgentOffscreenStage.isStaged`, checked when the page moves between the stage and the screen), at 30 fps.

The log spam was the simulator's render server, not Relay: `backboardd` logs an «IOSurfaceQueryTransactionList got
non-success return from kernel» fault and an «Activity for state dumps» activity for every surface of every frame it
draws; it goes with the drawing. The debug state's `animations` lists every running layer animation in the app's
windows (views up the tree, key, duration, repeat, seen or not), for finding the next such loop.

`CallStatusBarWavesLayer.movesContinuously` (default on: Telegram's call bar is unchanged) and
`CallStatusBarTintedBackgroundNode.wavesMoveContinuously` / `playWaves(for:)` / `stopWaves()` carry it; the policy is
`RelayAgentStatusBarNode.update(strip:step:…)`. The debug state's `strip.wavesMoving` says whether the display link
runs. Scenario: `strip/waves-settle` (regression for PERF-004: the recorded band of the waves moves after a change and
is still 5 s later, `wavesMoving` false). Heat: `tools/relay_qa/perf/heat/` (branch `relay/qa-selftest`).

## Tests

- Unit: RelayBrowserKit `RelayAgentStripTests` (9: hidden, working RU/EN, needs-you first and orange, names, waiting
  and person-has-page, done then leaves with `nextChange`, done yields to work, background tabs, a put-away question).
- Scenarios: `tools/relay_qa/scenarios/strip/` (above), on `rc-fix` (iPhone) and `rc-fix-ipad` (iPad Pro 13).

## Checked (2026-12-15, build 709922e061; red on 1fe0345b29)

On `rc-fix` (iPhone, no Dynamic Island, 402 × 874) and `rc-fix-ipad` (iPad Pro 13, split view): chat list, Hub band,
a chat, the Apps drawer / Apps page (a sheet over a screen), the browser, Settings, the strip with the minimized
browser strip, during a (fake) call, light/dark, Russian (Telegram's language on the test account) and English
(`agent-browser do=language lang=en`), AX-XL. Screens: `~/relay-builds/qa/shots/strip/` and the runs' `shots/strip/`.

Not checked: landscape (the runner has no rotation; the bar follows Display's own call-bar rule, 22 pt in compact
landscape), Telegram's media player panel playing (no audio fixture; it is a navigation-bar accessory that moves down
with the bar, as during a call), a real LiveKit call (see «Not tapped, because»), iPhone Duo.

## Review and decisions

(none yet)
