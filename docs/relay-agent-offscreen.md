# Relay Agent Browser offscreen

Status (2026-12-02): built in the Relay Lab and passing there (21 of 21 checks with real AXe touches); ported to
Relay but not yet built with Bazel (branch `relay/agent-offscreen`, after the widgets commit). Server plugin 0.8.2 and
the Hermes plugin changes are prepared, not installed. This document builds on
`docs/relay-agent-browser.md` (the contract, the session, the bar, the cover and the sheets). The section "Review"
records the second opinion and what it changed.

Since 2026-12-03 the stage holds a page per task (`docs/relay-agent-tasks.md`). The chip stacks the tasks, its tap
opens a task list, and one page is watched at a time. The single-page rules below now apply per task.

The owner asked for this:

> I don't like that we have to open full height webview for agent to use the browser. The agent should not require
> for it to be blocking other app interactions. I want all agent tools to be offscreen.

He then added two things:

- "Prevent the phone from sleep while agent is working on a task in a browser."
- "Agent requesting user interaction on a web page should be noticeable … the agent should be able to message on top
  of the webview what he wants from the user."

## What changes for the person

| Before | After (offscreen by default) |
| --- | --- |
| A bot's `open` pushes Relay's browser full height. Every command except reads maximizes it. | The bot's page runs in a web view that is not presented. A compact **agent chip** floats over Relay: a live thumbnail of the page, the bot's name, the site, and what it is doing. The person keeps chatting, switching tabs and typing. |
| The person minimizes the browser to get back to the chat. | Nothing to minimize. Tapping the chip **watches live**: the same web view moves into Relay's browser, without a reload, with the bar and the cover as today. Minimizing (or the bar's ⌄) sends it back offscreen, and the agent goes on. |
| The permission and code questions are sheets over the window, and they take the keyboard away. | They are **cards** that drop from the top, anchored to the chip, and nothing else is blocked. The person can go on typing in a chat and answer whenever they like. Touch-and-hold Allow still offers Always Allow. "Review code" opens the code sheet as before, but only on the person's tap. |
| `hand_over` brings the browser on top with the reason on the bar. | The chip goes into an **attention** state: an accent glow pulsing around it, one haptic, and an edge glow. A local notification goes out when Relay is in the background. Opening the chip shows the page with the bot's **request card**: its avatar and name, its message, Done / I can't / Stop, and the element it points at ringed. |
| The screen locks after the auto-lock delay, mid-task. | While the agent is working, the idle timer is off. The chip shows a small "Awake" glyph. |

Stop, Take over / Give back, Done, closing the page and the bot's `close` keep their meanings. Only their place
changes: Stop and Take over are on the chip's menu and on the bar while watching.

## Measurements (Relay Lab, iOS 27.0 simulator, iPhone 18 Pro, 2026-12-02)

`RelayLab/Sources/LabOffscreenProbe.swift` (launch environment `RELAYLAB_PROBE=offscreen`) puts one phone-sized
`WKWebView` on the browser's data store in each placement, one at a time. Each loads a probe page from a small server
on the Mac. The page:

- counts `requestAnimationFrame` callbacks and 10 ms `setInterval` ticks in 2 s windows;
- records `visibilityState` and its changes, the viewport, and `IntersectionObserver` and lazy `<img>` loads (one near
  the top, one 5000 px down);
- paints four fixed colour bands. 3 s after load it swaps their colours, and 4 s after load it scrolls a purple block
  to the middle.

Both changes happen wherever the placement put the page, which is what an agent's click and scroll do.

After 10 s, the probe takes a `takeSnapshot` (after screen updates), the agent's screenshot path, and checks the
bands, the purple middle and the share of the viewport in the expected colours. It then focuses an `<input>` in the
page from script while a native text field (a composer stand-in) is first responder.

Server and raw results were kept outside the repo.
The runs are these:

- `runs/nokb/`: nine placements, with no first responder and no keyboard.
- `runs/withkb-summary.txt`: all twelve first placements with the composer stand-in first responder from the start.
  Only a hand-written summary of this run is kept; its raw results were overwritten. It is the only source for the
  rows marked (k).
- `runs/kbmid/`: five placements, with the software keyboard raised halfway through each placement's run.
- `runs/background/`: the app sent to the background mid-run.

In the table, rAF and ticks are counts per 2 s (windows 1 to 4). "Lazy far" means the far image loaded and its
observer fired after the scroll. The snapshot column says whether the swapped bands and the purple middle were right,
with the share of the viewport in the expected colours in brackets.

| Placement | rAF / 2 s | 10 ms ticks / 2 s | visibilityState | viewport | lazy far | snapshot (share) | snapshot ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| visible, on top of the window (reference) | 120 | 157–159 | visible | 402×874 | yes | right (0.98) | 40 |
| 1 pt clipped holder, alpha 0.01, bottom of the window (today's `relay.browse`) | 118–120 | 154–155 | visible | 402×874 | yes | right (0.98) | 38 |
| full size, alpha 0.01, on top, no touches (k) | 120 | 154–157 | visible | 402×874 | yes | right (0.98) | 40 |
| full size, alpha 0, on top (k) | 119–120 | 150–154 | visible | 402×874 | yes | right (0.98) | 35 |
| full size, behind the root view (index 0 of the window) | 119–120 | 151–155 | visible | 402×874 | yes | right (0.98) | 38 |
| **full-size holder behind the root view, alpha 0.01** (the design's stage) | 120 | 154–158 | visible | 402×874 | yes | right (0.98) | 48 |
| full-size holder behind the root view, alpha 0 | 119–120 | 148–154 | visible | 402×874 | yes | right (0.98) | 51 |
| laid out off screen (x = width + 100) (k, and `kbmid`) | 120–121 | 155–159 | visible | 402×874 | yes | right (0.98) | 49 |
| a window below the app's (level normal − 1) | 119–120 | 153–156 | visible | 402×874 | yes | right (0.98) | 45 |
| the same window at alpha 0 (k) | 120 | 155–159 | visible | 402×874 | yes | right (0.98) | 34 |
| `isHidden = true` in the window | 120 | 148–152 | visible | 402×874 | yes | **transparent (0)** | 30 |
| a hidden window (`isHidden`) (k) | **0** | **2** (8 in the first) | **hidden** | 402×874 | **no** | right (0.98) | 34 |
| detached (never in a window) | **0** | **2** (7 in the first) | **hidden** | 402×874 | **no** | right (0.98) | 32 |
| reparented: below → shown on top → below | 116–120 throughout | 154–159 | visible | 402×874 | yes | right in all three | 38–45 |

What this says:

- **The rule:** WebKit runs a page at full rate when its web view is in a window that is shown, and is not `isHidden`
  itself. Alpha (0 included), clipping, being covered, and being outside the window's bounds make no difference to
  timers, animation frames, `visibilityState`, lazy loading or layout. Out of every window (or in a hidden one),
  `visibilityState` is `hidden`, rAF stops, timers fire about once a second, and lazy loading and
  `IntersectionObserver` do not fire for content scrolled to. The page is throttled, as Android's detached WebView is.
- **`takeSnapshot` paints in the web process.** It is right in every placement except `isHidden` (a transparent
  picture): clipped to 1 pt, covered, alpha 0, out of bounds, and even detached. Content changed and scrolled to while
  offscreen came out right in every one. The lesson from the widgets, that "WebKit only paints what is on screen",
  concerns the live layer tree, not `takeSnapshot`. The live tiles matter only for the moment the page is shown, which
  is why the stage is full size: see "The stage".
- **Reparenting does not reload.** Across window below → visible → window below, the page's random load id and
  `performance` navigation entry stayed the same, rAF never dropped, and every phase's snapshot was right.
- **The person's keyboard reaches the offscreen page too.** This corrects the first draft, after the review.
  - With the software keyboard raised mid-run (`runs/kbmid/`), every placement saw `visualViewport` shrink from 874 to
    546 (the keyboard is 328 pt): the visible reference, the 1 pt holder, the stage, the window below and off frame
    alike. WebKit applies the keyboard to every in-window web view.
  - The snapshots stayed right in all of them (0.98).
  - The one wrong snapshot was the visible reference in the first keyboard run (share 0.61: fixed bands moved up,
    bottom white). The keyboard appeared there while that page was loading, and this did not happen again.
  - So a page that sizes itself by `visualViewport` (a sticky bottom bar) lays out as if the keyboard were up while
    the person types in a chat. Its layout viewport and `innerHeight` do not change.
- **A script focus did not take the person's input, with the software keyboard.**
  - In every placement and both keyboard runs, `element.focus()` from script focused the page's input
    (`document.activeElement`), and the native composer stayed first responder (`composerKept`). WKWebView starts an
    input session on a script focus only after a user gesture.
  - This is measured only with the software keyboard. With a hardware keyboard, WebKit may start one for a script
    focus. That is unmeasured, because switching the simulator's hardware keyboard has hung its IO before
    (`tools/sim-hardware-keyboard.m`).
  - With a hardware keyboard, it does take it. In Relay (simulator 50C89706, smoke `--offscreen` 2b, 2026-12-03),
    the agent's `click` and `type` on a page `<input>` made the staged page first responder. AXe types as a hardware
    keyboard, so the person's next keys went into the hidden page (its input read `agent@example.comafter`). This is
    the same as Android's focusable offscreen WebView. The first fix, a 10 Hz guard that resigned the page and
    refocused the person's last field, was replaced after the independent review (see "Focus" in the design): the
    staged web view now refuses the first responder at the source.
- **In the background** (Settings brought to the front 8 s into a run): the page ran at full rate for about 5 s,
  until the scene went to the background. It then turned `hidden` (rAF 0, timers 1/s) and turned `visible` again when
  Relay came back, with its state intact (`runs/background/`). This was on the simulator, which does not suspend apps
  as a phone does: see "Sleep, lock and background".

The same matrix on Android (API 35 emulator, the Android lead's
`android-ab/probes/RESULTS.md`): attached and not `INVISIBLE` gives full rate at 1 px, alpha 0, covered or off screen
alike. Detached or `INVISIBLE` decays rAF to about 3 fps, while timers stay at full rate, which is unlike iOS.

Not measured on the simulator, and to measure on a phone (the owner's device run, "Unverified" below): GPU cost of the
stage, memory, thermal state, how long WebContent keeps running after a lock.

## Design

### The stage

**Where the page lives:** the agent's page is a full-size page screen in the **stage**. The stage is a plain
`UIView` at index 0 of the host's window root container (Relay: `mainWindow.hostView.containerView`, where the WEB
proxy carrier and `relay.browse`'s pages already live; the Lab: its window). It has:

- the window's bounds, and autoresizing;
- alpha 0.01, `isUserInteractionEnabled = false` and `accessibilityElementsHidden`;
- `clipsToBounds`.

Under the opaque root it is never seen. At 0.01 it also stays invisible where a presentation uncovers the window's
background: Telegram's card sheets scale the root down and show what is behind it. 0.01 rather than 0: the WEB proxy
carrier found zero alpha "not equivalent" on devices, and the simulator showed no difference.

**Parked between commands (PERF-002, 2026-12-19):** at 0.01 the stage's pages are composited into every frame in which
anything on screen animates (the island's spinner turns for a whole agent turn and 20 s after it; rc-3's otter breathes
whenever it shows), for as long as a page is held (5 minutes after its task's last command). Measured on the simulator
(render server, `backboardd`): 25 % with the spinner and a held page against 11 % for the spinner alone and 0 % once
nothing moved, plus an `IOSurface` log flood in `diagnosticd`. So the stage is at 0.01 only while a command runs or
queues, and at alpha 0 (`AgentOffscreenStage.isParked`) from 2 s after the last one: a parked page adds nothing to a
frame. Snapshots of a parked page (thumbnails, the tab overview) are right, as the table measured at alpha 0. Still to
measure on a device (LabOffscreenProbe's `behind_root_alpha0`): whether WebKit throttles a page at alpha 0 there; if it
does, a parked page's timers slow and its `visibilityState` is hidden between commands, which is acceptable while the
model thinks, as Android's detached WebView.

The stage is full size rather than a 1 pt holder. The two measured the same for timers, layout and snapshots, so this
choice is not proven by the measurements:

- Its viewport is the size the person's browser will have.
- WebKit's live tiles cover the whole viewport, so watching should show a painted page in its first frame. That is
  not measured: the reparent test used a window below, and not the stage with a `BrowserScreen`.

The stage is not a separate window either. One more window at a level below the app's measured the same, but:

- Telegram's presentations look for the page's window (`ViewController.window`, alerts, the HTTP sign-in dialog). That
  is also the stage's risk; see the dialogs below;
- an extra window takes part in key-window, status-bar and scene bookkeeping;
- AXe and VoiceOver enumerate windows.

`AgentOffscreenStage` (core, Telegram-free) owns the view: `attach(page:)`, `detach(page:)`, `layout`. The host
gives the page's container (Relay: `BrowserScreen.view`, laid out with the window's `ContainerViewLayout`; the Lab:
`LabBrowserViewController.view`) and keeps the page's controller alive.

**One agent page per account:** the agent's page (`agentPage`) is the session's own. It is never the browser the
person opened. A bot that wants the person's page gets its address from the browsing context and opens it in its own
page (the same website data store, so the same sign-ins). That is what keeps the agent off the person's screen. The
earlier rule "`open` uses the browser on top" is kept only when the offscreen setting is off (below), or when the
person is watching the agent's page (then that page is on top).

Commands work on the **target**:

- `open`/`navigate` with a URL target the agent's page. It is made on the stage if there is none.
- `app_open` targets the bot's app, which is visible on purpose (as today).
- Any other command targets the last target. With none, the bot's own app on top (as today) is the target.
- With no target at all, the command answers `no_browser`. Its detail names the address the person's browser shows,
  so the bot can `open` it, or read it with `page_text`.
- `open` without a URL and no agent page opens the agent's page at the address the person's live browser shows, or at
  DuckDuckGo.

**Watching:** tapping the chip calls `screens.watch(page)`. The page leaves the stage and is shown as the host shows a
browser: Relay pushes the same `BrowserScreen` on the root navigation, and the Lab presents its browser. The bar and
the cover come with it, as today.

Minimizing the page while the agent's session is active, or the bar's new ⌄, calls `screens.unwatch(page)` (the page
goes back to the stage). The agent continues, and the chip comes back. Relay's browser minimize gesture is routed by
a hook (`BrowserScreen.relayMinimizeOverride`, checked first in `Node.minimize`). The agent's page leaves the
navigation with `filterController` and goes to the stage, instead of `minimizeViewController` moving its view into
Telegram's minimized container, where WebKit marks it hidden. That was measured for a minimized opener under a popup:
8 timer ticks in 3 s. Offscreen, no lifecycle method runs (no `.disappearing`), and none is needed for loading: the
screen's node makes its web view and loads on first access, and lays it out on the first `containerLayoutUpdated`.
Closing the watched page (✕) closes the agent's page as before: the permission ends, and a hand-over ends
`browser_closed`.

**Pages the page opens:** a popup, `window.open` or `target=_blank` on the agent's page gets a second `BrowserScreen`
with WebKit's configuration and its opener kept, as on screen. While the opener is on the stage, the popup goes on
the stage too, over it (a stack of offscreen pages; the agent's `visiblePage` is the stage's top). Watching shows the
top one. When the popup closes (`webViewDidClose`, then `close`, then `dismiss()`, which with no navigation
controller only sends `.closing`), the coordinator takes it off the stage, and the opener is the top again.

**Dialogs a page raises while offscreen** are the risk of the stage. The page's screen is in the main window, so
Telegram's `present(in: .window(.root))` finds that window and shows the page's dialogs over the person's chat.
Without a navigation controller, the paths that need one silently do nothing. The audit of `BrowserScreen.swift` and
`BrowserWebContent.swift` found these:

- JS panels (`:1430`, `:1458`, `:1492`), the HTTP sign-in (`:1082`), download confirmations and progress (`:933`,
  `:979`, `:1033`), and the save sheets would all show over the chat;
- camera and microphone would get WebKit's system prompt (`.prompt`, `:1426`);
- a non-http link (`:955`) would leave Relay for another app;
- a popup (`open(url:configuration:new:)`, `:1582`) would lose its opener and get `null`, because there is no
  navigation controller to push it on;
- Telegram's OAuth, its toasts and `openPeer` would do nothing.

Relay's `BrowserWebContent` therefore gets `relayHeadless`, set by the screen while it is on the stage:

- JS panels are answered at once: `alert` with OK, and `confirm`/`prompt` cancelled. The text is kept as a line in the
  next result (`dialogs`), so the bot knows.
- An HTTP challenge is kept pending (`relayPendingHTTPAuthHost`, as today) and not shown. The result carries the
  `http_auth` blocker, and the bot hands over.
- Downloads are cancelled, and a non-http navigation is cancelled. Both are reported in `dialogs`.
- Camera and microphone are denied.
- A popup goes through `BrowserScreen.relayOpenOffscreen` (set by the coordinator), which puts the new screen on the
  stage over its opener, with WebKit's configuration and the opener kept.

The view is added to the stage in the same main-thread turn that loads it, so no WebKit callback ever finds it
outside a window (a panel then would be dropped, with its handler never called). When the person watches, a pending HTTP sign-in is presented then.

Added after the independent review (2026-12-03), each with a probe in smoke `--offscreen` (10–17):

- **The file picker** (a click on `<input type=file>`, or a script's `input.click()`) showed iOS's Photo Library /
  Choose File menu over the person's chat. `BrowserWebContent` now implements WebKit's open-panel delegate
  (`webView(_:runOpenPanelWith:…)`, iOS 18.4+) and answers it with no files, but only while headless:
  `responds(to:)` hides the method otherwise and the delegate is set again when `relayHeadless` changes (WebKit reads
  which methods exist when the delegate is set), so a page the person uses keeps WebKit's own picker. The agent's
  result fails with `file_input_blocked` and says to hand the page over. Below iOS 18.4 there is no public refusal
  (see "Unverified").
- **What a staged page can reach** (audited after the reviews; the agent's taps count as user gestures, so a page
  nobody watches could otherwise act on them):
  - WebKit's own UI that needs a gesture and has no delegate: the share sheet (`navigator.share`), full screen and
    picture in picture, the passkey sheet (`navigator.credentials`), the payment sheet; and the clipboard
    (`navigator.clipboard`, `execCommand('copy'|'cut'|'paste')`) and Web Audio, which `setAllMediaPlaybackSuspended`
    does not stop (measured: an `AudioContext` ran on a staged page). These are refused by the **agent page script**
    (`relayAgentPageScriptSource`), a user script in every frame of the agent's pages only, never of a page the person
    opened. It is added when the page is first staged and stays while the person only watches (sound, sharing and
    full screen stay off on a page the bot drives). **While the person has the page** (a hand-over, Take over) its
    refusals are off, so they can share, copy, sign in with a passkey or pay; they come back when the bot has the
    page again, and Stop turns them off for good. The switch reaches the current documents too: the script installs a
    non-writable `__relayAgentPage(key, refusing)` that does nothing without the page's key, a random value only the
    app and the script's closure hold; the app calls it in the main frame and in every subframe the script reported,
    and takes the script out of (or puts it back in) the controller for the documents loaded next. Each refusal
    tells the native side only which kind it was (`relayAgentPage`, one-way, so the page gets no answer; the text the
    bot reads in `dialogs` is the app's, never the page's).
  - Geolocation: iOS 27's delegate refuses it while staged, with no script, so nothing on the page differs; below
    iOS 27 the agent page script denies it (no public delegate refuses it there, and WebKit's prompt would show over
    the person's screen).
  - Telegram's bridges (`performAction`'s `oauth_request`, `contentInterface` and `blobInterface`, which save files)
    refuse while headless and tell the bot; `cancellingTouch` only cancels a gesture.
  - Panels, downloads, camera and microphone, other-app links and popups: as above.
  - What a page can still learn: that it is an agent's page (the script's functions are not native code, and
    `relayAgentPage` exists), and, as before, that a JS dialog was answered at once. It cannot ask whether anyone
    watches: the first version of the geolocation and audio shim asked the native side (a reply handler that answered
    staged or not), which any page could poll, and every Relay page carried it; the independent re-review found it,
    and it is gone.
- **A crashed page:** implementing `webViewWebContentProcessDidTerminate` turned off WebKit's own reload for every
  page, the person's too. Now every page is reloaded there as WebKit did, at most twice in two minutes (a page that
  keeps crashing stays blank). An agent's page fails the agent's next result with `page_crashed`.

**Closing:** every end of the agent's page closes the whole stack, the page and the openers under it: the bot's
`close`, Stop (a page the person watches stays, as their own browser: the host releases it, so it is no longer
watched, staged or headless), the idle close, `app_open` (the bot's app takes over) and an account switch
(`closeAgentPages`). The session forgets the pages first, so a popup's own close event that comes after finds no
opener to bring back. The host's close sends the browser's `.closing` (the browsing context keeps the page's last
text, as for a ✕), stops its loading and media (`relayTearDown`), and lets it go: the page ends when its web view is
released, which the DEBUG state checks (`closedWebViewsAlive`, the closed pages' web views still alive). A first
version also navigated the closed page to `about:blank`; measured on a popup, that navigation never finished, and
WebKit kept the web view, and the popup's page with it, running unseen (smoke 12 caught it by the page's beacon).
Before the review only the top page was closed: the opener stayed on the stage, kept running, and became the agent's
page again when the person closed a later one.

**In transit:** the person's minimize takes a moment (the navigation animates the page out; the Lab's dismissal does
the same) before the page is on the stage again. In that moment it is neither watched nor staged. The hosts keep it
as "in transit" (`isInTransit`), the session counts it as alive, and a command that comes then waits for it to land
(at most 2 s) instead of answering `no_browser` and orphaning the page.

**Focus:** a staged page never takes the keyboard. Relay's `WebView` and the Lab's `LabWebView` refuse
`becomeFirstResponder` while staged (`relayStaged`); WebKit's content view asks its web view to become first
responder for a focused element, so the agent's focus never starts an input session and the person's keyboard, and a
keyboard they dismissed, stay as they are. The page keeps its own focus (`document.activeElement` is the field the
agent focused); `document.hasFocus()` is false while staged, as for any page in the background. This replaced the
first fix, a 10 Hz guard that resigned the page and focused the person's last field again: it raised keyboards the
person had dismissed, blurred the agent's field (comboboxes closed), ran a timer whenever anything was staged, and two
accounts' guards fought. On a **watched** page the person may type while the bot works: the page script tells the
person's input from the agent's (the agent's events are synthetic, `isTrusted` false). While the person focused a
field with a tap, or pressed keys, in the last 4 s, the bot's `type`, `press`, `select` and `set_checked` answer
`person_typing` and do nothing (never `click`: a tap mixes no text). Done, I can't, Give back and putting the page away
clear it at once. After a `type` on a watched page the field is read back, and if it does not show the bot's text
(she typed meanwhile) the result says `person_typing` with what it shows. The first version kept a field the person
had tapped as theirs until it lost the focus: after a hand-over on a field that did not navigate, every bot command
answered `person_typing` (the re-review found it; smoke 18 checks it).

**Several accounts:** one account is on screen at a time. When another account becomes active, the others' sessions
suspend (`suspendOffscreen`): their pages close, their questions are answered no, a hand-over ends `browser_closed`,
their chip goes and their keep-awake is released; saved permissions stay. A suspended session claims no commands, so
its bots hear `client_unavailable` at once; it resumes when its account is on screen again. Not handled: two
accounts' agents working at once on one screen.

**Whose browsing:** every page of the agent's, the opener under a popup included, is the bot's in the browsing
context (history and `relay_context`): an OAuth callback that lands in the staged opener while the popup is in front
is recorded as the bot's visit, never the person's (`isAgentPage` covers the openers; smoke 20).

**Where the one-page-per-account assumption lives** (for the planned page per task, several at once): the session's
`browser` (the page commands act on) and `pageStack` (its openers), `runningCommand` and the one `queue`,
`activeBot`, `handOver`/`takenOverSince` (one person-control at a time), `requestCard`, the chip (`presence`, one
`AgentPresenceState`), `lastCommandEndedAt`/`taskEpoch`/`executingEpoch` and the session's one keep-awake token,
`idleCloseTimer`, and in the hosts `watchedScreen` (one watched page) and the browsing context's "bot drives the
agent's page". These would become per task. Already per page or shareable: the stage (any number of pages; `pages`
is a list), `AgentKeepAwake` (counted holds, one per holder), the hosts' `stagedScreens` and `transitScreens` lists,
`closeAgentPages` (takes a list), and the page notes (`takeDialogs` per page).

**The offscreen setting:** `AgentBrowserSession.offscreen` (default on; DEBUG remote `agent-browser do=offscreen
on=0|1`). With it off, everything is as before (full-height browser, sheets). It is the escape hatch while the stage
is new on phones.

### The chip, the cards and the request card

The core's `AgentPresenceOverlay` is a full-screen passthrough view. Its `hitTest` returns nil outside the chip and
the cards, so touches go to whatever is under it. The host shows it above its content:

- **Relay:** a Telegram overlay controller presented `in: .window(.root)` that lets touches through, like
  `UndoOverlayController`, with the status bar ignored. It gets the window's layout (safe insets, `inputHeight`).
- **The Lab:** a full-screen window at `.normal + 1` with a passthrough root, which AXe sees.

**The chip:** a capsule about 44 pt tall, made of these parts.

- A 30×40 thumbnail of the page. It is a `takeSnapshot` at a width of 90 px, taken after each command and every 2 s
  while a command runs; about 30–50 ms on the simulator, and nothing while idle.
- A status dot: blue while working, grey while idle, the accent colour for attention.
- "Vitalik · github.com" over the activity line ("Typing in Search…"). The activity line is replaced by "Needs you:
  …" when the bot asks.
- a small "Awake" glyph (`bolt.fill`) while keeping the phone awake.

It sits at the trailing edge and can be dragged to either edge and up or down; the place is remembered per device. It
stays above the keyboard and the tab bar, using the layout's `inputHeight`. It is visible on every Relay screen
(chats, the other tabs, the Apps tab, settings) because it is over the root. It hides while the person watches the
page, since the bar is there instead.

- **Tap:** watch.
- **Touch and hold:** a menu with Watch, Take over, Stop, and Stop and Forget Permission (for an always-allowed bot).

A question card swiped away also keeps the chip up, page or not (the first command's permission comes before any
page): it says "Waiting for your answer", and its tap brings the card back.

The chip shows while a bot has the agent's page: from its first command until `close`, Stop, the page closing, or 5
minutes with no command (then the page is closed as `close` would; the bot's next command reopens it). It is
VoiceOver-labelled ("Vitalik is browsing github.com. Double-tap to watch.").

**Cards:** these replace the sheets. A card drops from the top under the status bar, full width minus margins, and
is anchored to the chip by its accent.

- **Permission:** "Vitalik wants to use your browser" over "It wants to open github.com", with the old prompt's
  detail in a "More" disclosure, and the buttons Don't Allow / Allow. Touch and hold on Allow gives the Always Allow
  menu (a `UIButton` menu, as before).
- **Code:** "Vitalik wants to run code on github.com" over "The bot says: <purpose>" and the first 3 lines of the
  code, with Don't Allow / Review…. Review opens the code sheet (`RelayAgentEvalSheet`) unchanged, at the person's tap,
  so the code is never approved without being seen.

Cards never take the keyboard away, and the person can keep typing. A card can be swiped up to put it away for now.
The chip then keeps a badge, and tapping it brings the card back. Unanswered at the command's deadline, a card counts
as Don't Allow, as the sheets did. Several questions queue; one card shows at a time.

**Attention** (`hand_over`, and `relay.browse` pages that need the person):

- the chip's ring pulses in the accent colour (a `CABasicAnimation` on a shadow and border, 1.2 s);
- a 2 pt glow runs along the screen's edges (a passthrough layer in the overlay, at 35% opacity, breathing slowly);
- one `UINotificationFeedbackGenerator.warning` fires.

It stays until the person opens the page, the bot cancels, the hand-over ends, or the command's deadline passes.
There is no repeated haptic. When Relay is in the background (or goes there while one is waiting), a **local
notification** goes out once with the bot's name and message. Tapping it opens Relay, which watches the page. The
notification is posted by the host (Relay: `UNUserNotificationCenter`, with the authorization Relay already has; the
Lab: the same, after its own request).

**The request card on the page:** when the person watches a page handed over to them, a card sits over the web view
in the bot's voice. It shows:

- the bot's avatar (the host's, else its initials) and its name;
- the message, for example "Please sign in to GitHub. I'll continue after you're signed in.";
- Done, I can't, and Stop.

It is placed like this (the same rule as on Android):

- **Without `index`:** docked at the bottom of the watched page, above the keyboard and the home indicator. At the top
  it covered a sign-in page's own "Continue as …" button.
- **With `index`:** on the side of the page away from the ringed element.
- **Either way:** it folds to a one-line strip (the chevron), and it can be dragged between top and bottom.

The element the bot points at (`index` from its last observation) is ringed with PageScript's highlight (the same
ring the agent's taps use), and scrolled into view. The bar is still there underneath for Take over / Give back
during a normal drive. During a hand-over, the request card carries the actions.

**What I can't does:** the hand-over ends with the new state `declined` (server plugin 0.8.2, a note "Carol couldn't
do it"). The Hermes watcher injects a constant text ("The person could not do what you asked on the page. Ask them in
the chat what went wrong; do not retry the same thing."). Against plugin 0.8.1, which refuses `declined`, the device
ends it `done`. Either way the bot's next result begins "The person tapped I can't after Ns."

### The protocol (contract v2, additive only)

- **`hand_over {reason, message?, index?}`:**
  - `message` is one sentence in the bot's voice, for the person, shown on the request card and in the notification.
    Without it, the card shows `reason`. Without either, it shows "<bot> needs you to finish something on this page.
    Tap Done when you're finished."
  - `index` is an element from the latest observation, ringed on the page.
  - The device keeps all of this in the command's args. The plugin passes args through unchanged, so plugin 0.8.1
    needs nothing for it.
- **Results** carry, once, `dialogs` lines for JS dialogs answered offscreen. Old bots ignore unknown fields.
- **New error codes** (existing field, new values): `file_input_blocked` (the page opened a file picker: hand over),
  `page_crashed` (the page's process ended; snapshot again), `person_typing` (the person is typing on the page they
  watch), and `stopped` for a command that was running when the person tapped Stop (it used to answer success, e.g.
  "waited 4s, then the person stopped you"). Hermes' guidance (`relay_browser/__init__.py`, `GUIDANCE`) says what to
  do on each in one sentence. There
  is **no** `person_watching` field. The first draft had one, but the review pointed out that it tells an untrusted
  model when nobody is looking. The bot needs no new field: it learns that the person took the page from
  `person_in_control` and `taken_over`, as before.
- **Hand-over end state `declined`:**
  - Server plugin 0.8.2 handles it: validation, the note, and `v2_test.go`.
  - The plugin also sends `features: ["handover_declined"]` in every command event. The request card shows "I can't"
    only when the hand-over command carried that.
  - Against 0.8.1, which would turn "I can't" into `done`, the button is not shown, so the bot is never told
    "continue" for a refusal. The device also falls back to `done` on a 400.
  - Roll out in this order: Hermes first (its watcher's text for `declined`, since an older Hermes maps an unknown
    state to the "expired" text), then the server, then the device.
  - Installing on mmdev needs the lead's OK.
- **Hermes** (`client_browser_hand_over`): the schema gains `message` ("one sentence, in your own words, saying
  concretely what the person should do on the page and that you'll continue after; e.g. 'Please sign in to GitHub —
  I'll continue once you're in.'") and `index`, and the guidance says to use both. Old bots that send only `reason`
  keep working. These edits need the lead's coordination, since the relaybrowser profile loads the plugin live.

### Sleep, lock and background

**Keeping awake:** the session holds a **keep-awake** for the whole run. That is from the first command that acts on
the page until 3 minutes pass with no command, so the model's thinking between steps (10 to 90 s) never meets a 30 s
auto-lock. A command waiting for the permission does not start a run, so a bot the person has not allowed never keeps
the screen on. The hold also applies in Low Power Mode. That is the owner's choice, and the 3-minute gap bounds it.
The chip always shows the "Awake" glyph while the hold is on.

- The hold starts with the task's first command that acts (the permission answered), not when it ends.
- The hold is released at once on Stop (also while a command is still running: the command then answers `stopped`
  and does not start the hold again), `close`, the page closing, a hand-over (waiting for the person), Take over, an
  account switch, the app going to the background, and when 3 minutes pass without a command. A result that ends the
  task releases it too: `denied`, `stopped`, `page_frozen`, `page_crashed`, `no_browser`, `timeout`, `cancelled`,
  `not_allowed`, `unavailable`, `person_in_control`, `app_restarted`. A step that failed on the page (a stale index,
  `action_failed`) does not: the bot's next command follows within seconds.
- The 3-minute gap is the timeout that keeps it from ever staying on.
- Holds are counted: `AgentKeepAwake` is reference-counted across the account's sessions.
- The host turns the count into the system's idle timer:
  - Relay uses `applicationBindings.pushIdleTimerExtension()`, Telegram's own counted extension, which voice
    recording and calls also use.
  - Other code writes `isIdleTimerDisabled` directly: `ShareController`, the chat import and LegacyUI. So the DEBUG
    state reports the real value, and the hold is asserted again whenever Relay becomes active.
  - The Lab uses the same counting directly on `UIApplication.isIdleTimerDisabled`, restoring the value it found.
- A relaunch starts with no hold, so a crash cannot leave it on.
- The DEBUG state has `keepAwake: {held, reason, since, idleTimerDisabled}`.

**Lock and app switch:** a manual lock or switching apps still sends Relay to the background, and iOS suspends it.

- When the app resigns active while a command runs, the session asks for `beginBackgroundTask` ("agent command") and
  ends it when the command's result is delivered, or at expiration. It does not run new commands from the queue in
  the background, because the page is being suspended anyway.
- What happens to a task in flight:
  1. The running command finishes if WebKit lets the page run (on the simulator, about 5 s at full rate, then 1 Hz
     timers).
  2. Its result is posted while the background task lasts.
  3. Otherwise it is posted when Relay comes back, if it is still before the deadline.
  4. If the app is killed, the next launch answers `app_restarted` with its phase (existing durability).
- While Relay is in the background, a command is not claimed at all. The bot gets `client_unavailable` after the 8 s
  ack window, instead of a claim that sits queued until its deadline (up to 900 s). When Relay is suspended,
  nothing arrives, which has the same result.
- Going to the background while the agent works posts one notification, "<bot> paused: Relay is in the background,
  so the task on <site> is paused. Open Relay to let it continue." Becoming active takes it back.
- How long WebContent keeps running after a lock on a phone is not measurable on the simulator (`simctl` cannot
  lock). The owner's device run measures it with the DEBUG state's events.

**A way to keep going longer exists, and is not adopted:** Relay has the `audio` and `voip` background modes, because
of calls. Keeping an audio session alive, or a fake call, to run the agent in the background would be against App
Review guideline 2.5.4 (background modes only for their purpose) and is a rejection risk. A legitimate option on iOS
26 and later is the continued-processing task (`BGContinuedProcessingTask`: user-initiated, with a system progress
UI). It keeps the app's process running, but whether WebKit keeps its WebContent process unsuspended under it is
unknown (WebKit takes its own process assertions). This is noted only: nothing like it is adopted without the owner.

### What stays visible, and why

| Path | Offscreen? | Why |
| --- | --- | --- |
| Bot browser commands (open, navigate, snapshot, click, type, select, scroll, press, back, forward, reload, extract, screenshot, wait, eval, hover, page_text) | **yes**: the agent's page on the stage | the owner's request |
| `relay.browse` (bot apps' hidden pages) | yes, already: a 1 pt holder, measured right for snapshots above. Its "needs the person" page (a sign-in) is unchanged: it opens Relay's browser with the bar, because it comes only while the person uses that app in front (an app in the background answers `needs_person`), so it answers what they are doing | non-blocking otherwise; moving it to the chip is a follow-up |
| `relay.fetch` | no UI | |
| `widget_report`, `page_text` | no UI | |
| `app_open` | **visible**: it shows the bot's app | the bot opens the person's own tool for them on purpose |
| `app_report` | not shown (reads an open app, or the widgets offscreen) | |
| `widget_snapshot`, `app_snapshot`, `chat_widget_snapshot` | not shown: fresh pages in the widget host's holder, or Telegram's runtime with no view (docs/relay-widget-snapshot.md) | the bot's way to look at what it made, instead of `app_open` |
| Commands on the bot's own app when the person has it open | on that app, visible, cover while running | the person is looking at their app |
| Permission and code questions | cards (non-blocking); the code sheet only on Review | the person must see code before approving it |
| `hand_over` | chip attention, then the page with the request card on the person's tap | needs the person, but only when they choose |
| The bar and the cover | only on a watched page | nothing to cover while offscreen |
| A page's JS dialogs, HTTP sign-in, pickers | answered or deferred offscreen, shown while watching | |

Once the offscreen setting is on, nothing in the session presents modally without the person's action. The exceptions
are these:

- `app_open`, on purpose;
- the code sheet, which shows only after the person taps Review;
- `relay.browse`'s sign-in page, which comes while the person uses that app.

### Android notes

What carries over:

- **The stage:** keep the WebView attached and VISIBLE at full size, in a holder at alpha 0.01 behind the content
  (`FrameLayout` index 0), not `INVISIBLE` or detached. Detached or `INVISIBLE`, rAF decays to about 3 fps (the
  Android lead's matrix); unlike iOS, timers stay at full rate.
- **Screenshots:** offscreen screenshots need `View.draw()` into a bitmap, or CDP's `Page.captureScreenshot`.
  PixelCopy sees only what is on screen. The iOS finding that the snapshot paints in the web process has no Android
  equivalent.
- **Watching:** reparenting a live WebView into the visible browser works without a reload (measured there).

What is still open on Android:

- the viewport of a clipped holder (use full size);
- native input and IME while offscreen. Make sure a script `focus()` does not raise the IME over the person's chat,
  since Android's WebView may show the keyboard for a programmatic focus when the view is focusable; set
  `isFocusable = false` on the staged WebView;
- background: `onPause`/`pauseTimers` stop everything, so the stage must not call them while an agent works.

From the independent review of the iOS build (2026-12-03), likely on Android too:

- a staged page's `<input type=file>` (WebChromeClient `onShowFileChooser`) must answer null while staged and tell the
  bot `file_input_blocked`;
- every end (close, Stop, the idle close, an account switch) must close the opener under a popup too, and stop it;
- a page moving back from the person's screen to the stage must count as alive in between;
- stop input at the source (`isFocusable = false` while staged) rather than taking the focus back on a timer;
- while the person types on the watched page, refuse the bot's input (`person_typing`) rather than mix it in;
- Stop during a running command: release the keep-awake at once and answer `stopped`.

What has an Android equivalent:

- **Keep awake:** `FLAG_KEEP_SCREEN_ON` on the activity window, counted the same way.
- **The chip:** a view in the activity's decor or overlay. `SYSTEM_ALERT_WINDOW` is not needed.
- **Attention:** `HapticFeedbackConstants.REJECT` or `CONFIRM`, and a notification channel "Agent requests".

### Testing

- **`relay-agent-browser-smoke.py --offscreen`** (`--udid`, `--axe`) checks these, with screenshots:
  1. A bot opens the test shop, searches and adds to the cart. Meanwhile AXe scrolls carol's DM and types and sends a
     message, and the chat stays frontmost (`agent-browser do=state` has `stage: offscreen`, and the screenshot shows
     the chat with the chip).
  1b. With carol's composer focused and the software keyboard up, the bot clicks and types into a page `<input>`.
     Her next keystrokes must land in her composer, and the page input must hold only the bot's text. On Android, a
     focusable offscreen WebView took the focus there. On iOS only a script `focus()` is measured so far.
  2. `screenshot` and `snapshot` are full size (the image's size is the window's, the viewport's is the stage's), and
     right (the shop's header and its search result are in the picture).
  3. Tapping the chip shows the page with no reload (a `window.__loadId` set before stays the same) and the bar.
     Minimizing sends it back while a `wait` and then a `click` run, and both answer.
  4. The permission card shows over the chat. AXe types in the composer while it is up, then taps Allow. The code
     card, then Review, then the code sheet, then Run Once.
  5. A hand-over with `message` and `index` while carol is in a chat: the glow (screenshot), one haptic (the DEBUG
     event), Relay in the background gets the notification (`simctl` push log and the DEBUG event), tapping the chip
     shows the request card with the message and the ring, and Done ends the hand-over (`done`, and the plugin's
     note).
  6. The keep-awake is held during the run and released after: Stop, an error (`page_frozen`), a hand-over, the
     2-minute gap (a DEBUG `keep-awake-gap` override shortens it), and a relaunch mid-command.
  7. Backgrounded mid-command: the result arrives once Relay is back, the queue is empty, and no phase is left over.
- **The existing modes** (default, `--eval`, `--extras`, `--permissions`, `--durability`, `--apps`,
  `--native-helpers`, `--context`, `--widgets`) pass with offscreen on. The sheets' DEBUG answers (`do=allow`,
  `eval-once` …) answer the cards. Modes that tap the page itself (`--extras`' cover hint, Take over) first watch the
  page (`do=watch`).
- **The review's probes** (smoke `--offscreen` 10–17, on `offscreen-probe.html`, served by the smoke itself on
  127.0.0.1:8919 with a `/tick` beacon that shows whether a page still runs): the file picker after a click on
  `<input type=file>` and after a script's `click()`; geolocation and Web Audio on a staged page; `close` and Stop
  with a popup over its opener (both closed, the stage empty, no beacon after, no snapshot lands on the opener); a
  `snapshot` 0.25 s into the unwatch; Stop during a running `wait` (keep-awake released at once, the wait answers
  `stopped`); carol typing in the watched page's field while the bot types (`person_typing`, her text intact); a
  keyboard she dismissed staying down while the agent clicks and types offscreen (the DEBUG state's
  `firstResponder`); a crashed page (DEBUG `crash-page`, WebKit's test SPI) staged and watched.
- **Unit tests** (`RelayAgentSessionTests`, `xcodebuild test -scheme RelayAgentSession` in
  `submodules/RelayAgentSession`): the session with a fake host and plugin (`OffscreenStateTests`): `close`, Stop
  and an account switch close the opener under a popup and leave the stage empty, and a late close event brings
  nothing back; Stop while watching releases the watched page and closes the rest; a page in transit is not dropped
  and a command waits for it; a page closed in transit never lands; Stop during a running `wait` releases the
  keep-awake at once and the wait answers `stopped`; what ends a task; the coded page notes; a permission card swiped
  away before any page keeps a chip. And the hand-over `declined` tests.
- **Offscreen off** (the escape hatch): default, `--extras` and `--permissions` also run with `do=offscreen on=0`.
- **`relay-browser-popups-check.py`** passes unchanged (it uses the person's own browser).
- **`relay-lab-check.sh`** passes.
- **`relay-e2e-campaign.py`** gains two scenarios:
  - **16:** carol asks the relaybrowser bot (a real model) to research a real website while she keeps chatting in
    another DM (AXe types and sends). The bot's report arrives, she never saw the page, and the chip was up the whole
    time.
  - **17:** a login wall: the bot hits a sign-in page and hands over in its own words. The test reads the `message`
    from the device's DEBUG state and the card, carol signs in through the request card and taps Done, and the bot
    carries on.
- Evidence (screenshots with an `index.json`) is kept outside the repo.

### Results (2026-12-03, simulator 50C89706, mmdev plugin 0.8.3, Hermes 0.11.0)

Evidence: `report-shots/offscreen/index.json` in the scratchpad.

**Relay smoke `--offscreen`: 35 of 35 passed on the build rebased onto `600462ea3b`.** On the way there it found two
product bugs, both fixed:

- **The focus leak:** with a hardware keyboard, the staged page took the person's keys. Now `AgentFocusGuard`
  prevents it (see "Focus").
- **A crash:** the DEBUG remote crashed on a non-JSON value.

It also found test mistakes, all fixed in the test:

- the composer has no label;
- the tree truncates values;
- a scrolled page's collapsed header needs scrolling to the top before the sheet swipe;
- the chat list needs a moment after a fresh launch.

**The existing modes passed with offscreen on**, on the build before the rebase:

| Mode | Result |
| --- | --- |
| default | 7 steps |
| `--extras` | 60 / 0 |
| `--permissions` | 26 / 0 |
| `--eval` | all 5 cases, through the code card and Review |
| `--durability` | 54 / 0 |
| `--apps` | 32 / 0 |
| `--native-helpers` | 74 / 0 |
| `--context` | 46 / 0 |
| `--widgets` | 88 / 0 |
| `--tg-widgets` | 42 / 0 |
| `--agent` | 68 / 0 |

After `--agent`, the relaybrowser `config.yaml` was `cmp`-identical to its backup. On the rebased build, the default
mode and `--offscreen` passed again, and so did these:

- `relay-browser-popups-check.py`: 33 / 0;
- `relay-lab-check.sh`: ok;
- the unit tests (`RelayAgentSessionTests`): 4 / 4;
- the Lab scenario (21 / 21) and the Lab's other checks (`lab-extras.json`).

Two modes changed on purpose:

- In `--native-helpers` and `--context`, the bot no longer drives the person's own browser. It gets `no_browser`
  naming that browser's address, or works in its own staged page.
- `--extras` and `--permissions` watch the page or use the chip's menu where they used to tap the full-height
  browser.

**Real model (the relaybrowser bot in carol's DM):**

- **17, the login wall: 4 / 4.**
  - The bot handed the page over at the sign-in form with its own message, "Please sign in on the page and tap Done so
    I can check your balance."
  - The chip went into attention over the chat, and the request card showed the message, with the password field
    ringed.
  - carol signed in under the card and tapped Done, and the bot read the balance (42).
- **16, research while carol writes in another chat: 4 of 5.**
  - The bot opened the Wikipedia article in her Relay browser offscreen and answered "April 24, 1990" and "2.4 m".
  - No browser was ever pushed over her chat, and the chip showed the work.
  - The fifth check expected two of her messages within a 45 s turn, and one was sent. The threshold is now at least
    one.
  - The earlier attempt had the bot pick NASA's site and leave out the launch date (model behaviour; rerun once, as
    agreed).

### Results after the independent review (2026-12-03, simulator 50C89706, mmdev plugin 0.8.4)

Evidence: `report-shots/offscreen-fix/index.json` in the scratchpad.

| Suite | Result |
| --- | --- |
| smoke `--offscreen`, with the review's probes 10–17 | 51 / 51 |
| default | 7 steps |
| `--extras` | 60 / 0 |
| `--durability` | 54 / 0 |
| default, offscreen off | 7 steps |
| `--extras`, offscreen off | 60 / 0 |
| `--permissions`, offscreen off | 26 / 0 |
| `relay-browser-popups-check.py` | 33 / 0 |
| `relay-lab-check.sh` | ok |
| the Lab scenario | 21 / 21 |
| unit tests (`RelayAgentSessionTests`) | 15 / 15 (11 new) |

On the way, the probes found two more things, both fixed:

- **The first page teardown leaked a popup** (see "Closing"): the closed popup's navigation to `about:blank` never
  finished, and WebKit kept its web view and page running (its beacon went on for minutes). Without that navigation
  both pages are released at once; the DEBUG state's `closedWebViewsAlive` stays empty.
- **The keep-awake began only when a task's first command ended**, not while it ran (the unit test of Stop
  mid-command found it).

The simulator's IO (AXe and `simctl io`) hung once mid-run; it was shut down and booted again, as before.

### Results after the re-review (2026-12-03, simulator 50C89706, mmdev plugin 0.8.4, offscreen on)

Evidence: `report-shots/offscreen-fix2/` in the scratchpad.

| Suite | Result |
| --- | --- |
| smoke `--offscreen`, with probes 10–20 | 55 / 55 |
| default | 7 steps |
| `--permissions` | 26 / 0 |
| `--eval` | all cases as expected |
| `--apps` | 32 / 0 |
| `--native-helpers` | 74 / 0 |
| `--context` | 46 / 0 |
| `--widgets` | 88 / 0 |
| `--tg-widgets` | 50 / 0 |
| real model, scenario 16 | 5 / 5 |
| `--agent` | 68 / 0; relaybrowser `config.yaml` `cmp`-identical to its backup, `relay_widgets` kept |
| unit tests | 18 / 18 |
| `relay-lab-check.sh` | ok |

The simulator's IO hung once more (during `--tg-widgets`); it was shut down (its `launchd_sim` ended), booted
again, and `--tg-widgets` ran again.

### Unverified until a phone run

- the stage's GPU, memory and thermal cost (a full-size page under the root, 4 more WebContent processes from
  `relay.browse` on top);
- whether WebKit on a phone throttles a page under an opaque root (the simulator composites on the Mac's GPU, and
  iOS might cull occluded layers. Culling does not change WebKit's visibility, but that is not measured on a phone);
- how long the page runs after a manual lock, and whether `beginBackgroundTask` keeps WebContent alive (WebKit takes
  its own process assertions);
- the haptic;
- notification delivery on a locked phone.
- the file picker below iOS 18.4: WebKit has no public refusal there, so a staged page's file input would still
  show the picker (iOS 18.4 and later refuse it);
- Web Audio made in a subframe while the page was watched keeps playing after the page goes back to the stage (the
  suspend event reaches the main frame); new contexts in any frame are suspended;
- the person's swipe-down on a watched page that is scrolled down: the browser's header is collapsed then, and a swipe
  on it scrolls the page. Scroll to the top (the header expands), then swipe the header down; or tap ⌄ on the bar.
  The simulator test does that (smoke `--offscreen` 4), so check how it feels with a finger.

## What was built

| Piece | Where | What |
| --- | --- | --- |
| The stage | `RelayAgentSession/AgentOffscreenStage.swift` | `AgentOffscreenStage` (the view at the back of the root container; `install` before every use) and `AgentKeepAwake` (the counted hold; `systemHold` for the host). |
| The chip, the cards, the glow | `RelayAgentSession/AgentPresence.swift` | `AgentPresenceOverlay` (passthrough), `AgentPresenceChip` (thumbnail, status, the Awake glyph, a context menu), `AgentPromptCard` (armed 0.7 s after it appears; swipe up to put away), `AgentEdgeGlowView`. |
| The request card | `RelayAgentSession/AgentRequestCard.swift` | The bot's avatar or initial, name, "on <host>", message, Done / I can't / Stop, collapsible and draggable; `AgentText.clean`. |
| The session | `RelayAgentSession/AgentBrowserSession.swift` | `offscreenEnabled`, target selection, the cards in place of the sheets, attention, the request card, `declineHandOver`, keep-awake, background (no claims, a background task, the paused notification), the popup stack, `dialogs`, the idle close, DEBUG state. New host protocols in `AgentSessionHost.swift`: `AgentOffscreenScreens`, `AgentPresenceHosting`. |
| Focus | `BrowserUI/BrowserWebContent.swift` (`WebView.relayStaged`), `RelayLab/LabBrowserViewController.swift` (`LabWebView`), `RelayAgentBrowser/PageScriptExtras.swift` (`personTyping`, `fieldShows`) | A staged web view refuses the first responder; on a watched page the person's typing is told from the agent's (see "Focus"). The 10 Hz `AgentFocusGuard` is gone. |
| Closing and transit | `AgentBrowserSession.swift` (`closeAgentPages`, `suspendOffscreen`, `waitForAgentPageInTransit`), the hosts' `isInTransit`, `releaseAgentPage` | Every end closes the page and its openers; a page on its way back to the stage stays alive; Stop releases a watched page; an account switch suspends the other accounts. |
| The bar | `AgentBrowserBar.swift` | ⌄ (`relay-agent-browser-minimize`): back offscreen. |
| The command | `RelayAgentBrowser/AgentBrowserCommand.swift` | `features` from the event. |
| Relay | `RelayAgentSessionRelay/RelayAgentOffscreen.swift`, the coordinator, `RelayAgentBrowserDebug.swift` | `BrowserScreen` staged and pushed, popups on the stage, the minimize override, the overlay controller, `pushIdleTimerExtension`, notifications. DEBUG: `do=watch`, `unwatch`, `offscreen on=`, `keep-awake-gap s=`, `request-done`, `request-cant`, `request-stop`, `js which=agent`, and state fields `stage`, `stagePages`, `stageInWindow`, `stageUnderRoot`, `presence`, `chipVisible`, `attention`, `requestCard`, `handOverMessage`, `keepAwake`, `idleTimerDisabled`, `notifications`. |
| Relay's browser | `BrowserUI/BrowserWebContent.swift`, `BrowserScreen.swift` | `relayHeadless` (panels, the HTTP sign-in deferred, downloads, camera, microphone, geolocation, other-app links, media suspended, process termination), `relayMinimizeOverride`, `relayOpenOffscreen`, `relayTakeDialogs`. |
| The Lab | `RelayLab/Sources/LabAgent.swift`, `LabBrowserViewController.swift`, `LabOffscreenProbe.swift` | The host (stage, watch by presenting, a passthrough window for the chip), the browser's ⌄, the probe. |
| Server plugin 0.8.2 | `infra/relay-browser/server/{handover,commands}.go`, `v2_test.go` | `declined`, `features`; `go test -race ./server` passes. |
| Hermes | `tools/hermes-relay-browser/relay_browser/__init__.py` | `client_browser_hand_over` `message` and `index`, the guidance, the `declined` text. |
| Tests | `tools/relay-agent-browser-smoke.py --offscreen` (with the review's probes, `tools/relay-agent-browser-testpage/offscreen-probe.html`), `tools/relay-e2e-campaign.py` 16 and 17, `submodules/RelayAgentSession/Tests/RelayAgentSessionTests/` | See "Testing". |

## Review

A second opinion (Fable, effort high) read this design against the code before it was built. It answered "not
ready to build as written": five blockers and seven high-priority points. What changed because of it:

| # | Correction | What was done |
| --- | --- | --- |
| 1 | Detecting a closed page by the session's weak reference fails once the host keeps the page strongly, and a page removed from the navigation by other means (a notification tap's `setViewControllers`, an account switch) would be detached, throttled, and believed watched. | The hosts keep an explicit state: staged (in the stage's list), watched (one explicit field, set when shown and cleared when sent back or closed), or closed. The session drops a page that is neither (`dropClosedAgentPage`, before every command). In Relay, a removal that is not ✕ puts the page back on the stage (the port). |
| 2 | Unwatch through `filterController` is not free of lifecycle: it runs `viewWillDisappear` and `.disappearing`, and removes the node; the minimize hook on `Node.minimize` would also catch programmatic minimizes (popups, t.me links). | Relay (the port): hook only the person's gesture (`requestMinimize`, and the bar's ⌄), wrap the stage moves in `setIgnoreAppearanceMethodInvocations`, and move the view to the stage in the removal's completion. Watch the window: the agent page's `view.window` must never be nil while staged. |
| 3 | Headless mode was fail-open, and the audit missed some cases: geolocation raises a system alert below iOS 27; audio plays (`mediaTypesRequiringUserActionForPlayback = []`) and takes the audio session; t.me and tg:// links navigate the person's app; a killed WebContent process is a silent blank. | Deny by default at the closures `Node.pushContent` gives `BrowserWebContent` while staged (`present`, `presentInGlobalOverlay`, `openAppUrl`, `getNavigationController`, `minimize`), plus: mute media while staged, the geolocation shim and the iOS 27 delegate (as the WEB proxy carrier does), and `webViewWebContentProcessDidTerminate` answering `page_crashed`. The alternative the review prefers (the agent owning a bare `WKWebView` that `BrowserScreen` adopts when watched) was weighed and not taken for now: it needs an adopt/release seam through `BrowserWebContent`'s delegates, KVO and user scripts, while the stage keeps popups, HTTP sign-in and Instant View as they are. It stays the fallback if headless gaps keep appearing. |
| 4 | The background story was weaker than the UX implied: offscreen invites leaving Relay, and on a phone the task then stops within seconds; commands claimed in the first background seconds sat queued until their deadline; a hand-over notification only works if it was already waiting. | Nothing is claimed in the background (fast `client_unavailable`), queued commands wait for the foreground, and leaving while working posts one "paused" notification. The doc says plainly that the task stops when Relay leaves the foreground on a phone. |
| 5 | The keyboard and focus conclusions were not supported: only the first placement saw the keyboard appear; the stage was not in the keyboard run; rows from that run were unlabeled; the hardware keyboard state was not recorded. | Re-measured with the keyboard raised mid-run in each placement (`runs/kbmid/`). The finding reversed: the keyboard shrinks `visualViewport` everywhere, the stage included, and the snapshots stay right. The table's rows are now labelled by run. The hardware keyboard stays unmeasured, stated as such. Staged pages get `scrollsToTop = false`. |
| 6 | Index 0 of the root container is not stable: setting the root inserts the new root at 0, above the stage. | `AgentOffscreenStage.install(in:)` runs before every use, and the Relay port runs it again on the root's change. |
| 7 | The full-size rationale was unproven. | Stated as a choice, not a measurement (see "The stage"). An rAF and `visibilitychange` probe across watch, unwatch and the swipe-down in Relay's own window is part of the port's tests. |
| 8 | Session semantics: precedence; losing the person's visible page; the idle close ending a hand-over; Take over from the chip doing nothing without a bar; Stop leaving a staged page; the browsing context recording the agent's navigations as the person's; one page per account. | The agent's page comes first, then the bot's own app on top. The idle close never runs during a hand-over, Take over, a card, or while watched. The chip's Take over watches first. Stop closes a staged page (a watched one stays as the person's). The browsing context records the agent's page as the bot's (the port). One page per account stays: a second bot takes it over, as with the one browser before. Adopting the person's own page ("let the bot use this page") is noted as a follow-up. |
| 9 | Cards: one dropping in at a bot-chosen moment catches a tap meant for what was under it; bot text in native chrome; a swiped-away card reports `denied`. | Buttons are armed 0.7 s after a card appears. Bot text (name, purpose, message) loses bidi and invisible format characters and is capped (`AgentText.clean`). The page's real host stands beside it (the eval card's title, the request card's "on <host>"). An unanswered card still answers `denied` at the deadline, as the sheet did; the detail says nobody answered. |
| 10 | Keep-awake: waiting for the permission counted as working; Low Power Mode; other direct writers of the idle timer. | The permission wait and the other writers are fixed as described in "Keeping awake". **Overridden by the owner (through the lead):** the review's "only while a command acts" and "skip in Low Power Mode" are not taken. The owner asked to prevent sleep "while agent is working on a task", and the gaps between commands are the model thinking. So the hold covers the whole run until 3 minutes without a command, and Low Power Mode too. The chip shows it. Not done: a cap by the time since the person's last touch (an unlocked, awake phone in a pocket). |
| 11 | Protocol: the `done` fallback for "I can't" invites a retry loop; an old Hermes maps unknown states to "expired"; `person_watching` tells an untrusted model when nobody watches; `dialog` and `dialogs` both appeared; a stale `index`. | "I can't" shows only with the plugin's `features: ["handover_declined"]`. The rollout order is in "The protocol". `person_watching` is dropped. It is `dialogs` throughout. The ring is in the page, so it goes with a navigation. |
| 12 | Tests prove less than they claim: nothing measures full rate inside Relay's window; the simulator never suspends; popups, JS dialogs, geolocation, audio, process kill, rotation and the offscreen-off switch are untested; `do=allow` skips hit-testing; global DEBUG switches on shared simulators. | Covered by the test plan below. Cards are answered with real AXe taps (the Lab scenario already does). DEBUG switches are reset at the end of each mode. Background checks are labelled as simulator-only. |

What the review checked and agreed with:

- WebKit's visibility comes from being in a shown window and not `isHidden`; iOS WebKit has no occlusion signal.
- Rejecting a second window is right.
- The plugin passes `args` through unchanged (`commands.go:168`), and 0.8.1 refuses unknown end states with 400.
- `dismiss()` without a navigation controller only sends `.closing`.
- A popup loses its opener without a navigation controller.
- The agent's input is synthetic script events.
- Not adopting `BGContinuedProcessingTask` or the audio and VoIP modes is right.

### Second review (independent, of the built code, 2026-12-03)

An independent reviewer ran the suites (all passed) and its own probes on the simulator, and answered no-go: the
probes found real bugs. Each is fixed, tested, and checked again with a probe like the reviewer's (smoke
`--offscreen` 10–17, `tools/relay-agent-browser-testpage/offscreen-probe.html`).

| # | Finding | Fix | Test |
| --- | --- | --- | --- |
| 1 | An agent `click` on `<input type=file>` (or a script's `click()`) on a staged page showed the Photo Library / Choose File menu over the person's chat. | WebKit's open-panel delegate answers no files while headless (iOS 18.4+); the result fails `file_input_blocked` and says to hand over. | smoke 10 |
| 2 | `stop()`, `agentCloseBrowser()` and the idle close closed only the top page: the opener under a popup stayed on the stage, kept running, and became the agent's page again later; the host's close sent no `.closing`. | `closeAgentPages` closes the whole stack on every end, forgetting it first; the host's close sends `.closing` and stops the page. | smoke 12; unit `testCloseClosesTheOpenerUnderAPopup`, `testStopClosesTheOpenerUnderAPopup`, `testSuspendClosesEverythingAndHidesTheChip` |
| 3 | A command during the unwatch (up to 1.5 s, neither watched nor staged) dropped the page: `snapshot` 0.25 s after `unwatch` answered `no_browser` and orphaned it. | The hosts keep the page "in transit"; it counts as alive, and a command waits for it to land. | smoke 13; unit `testACommandDuringUnwatchKeepsThePage`, `testClosingAPageInTransitClosesIt` |
| 4 | Stop during a running command kept the phone awake up to 3 minutes (the command's end set the gap's start), and an interrupted `wait` answered success. | A task epoch: Stop releases at once, a command that was running answers `stopped` and does not hold again; the results that end a task release too (see "Keeping awake"). The hold now also starts with the task's first command, not its end. | smoke 14; unit `testStopDuringARunningCommandReleasesTheKeepAwakeAtOnce`, `testWhatEndsTheTask` |
| 5 | Implementing `webViewWebContentProcessDidTerminate` disabled WebKit's reload for the person's own browser too, and `page_crashed` was never reported. | Every page reloads there; staged pages at most twice in two minutes; the result fails `page_crashed`. | smoke 17 (DEBUG `crash-page`) |
| 6 | A permission card swiped away before the first page could not be brought back (the chip needed a page). | The chip shows while a put-away card waits, page or not. (Since BROW-050 the permission question is Telegram's alert, which cannot be put away: docs/relay-consent-alert.md; the strip says «Нужны вы» while it waits, unit `testAPermissionAlertKeepsTheStripOnNeedsYou`.) | unit `testAConsentCardSwipedAwayBeforeAnyPageKeepsAChip` (removed with the card) |
| 7 | The 10 Hz focus guard raised a keyboard the person had dismissed, blurred the agent's field, ran in the default run-loop mode only, and two accounts' guards fought; while watching, the bot's `type` mixed into the person's typing (`bot@example.comppbpc…`). | The staged web view refuses the first responder (no timer); on a watched page the person's input is told apart and the bot's input answers `person_typing`, and a `type` is read back. | smoke 2b, 15, 16 |
| 8 | Geolocation was refused only on iOS 27+ (the doc's shim did not exist); Web Audio played on staged pages. | First a shim in every frame that asked the native side; after the re-review, the agent page script on agent pages only, with no answer a page can poll, and iOS 27's delegate for geolocation (see "What a staged page can reach"). | smoke 11 |
| 9 | Stop while watching left `watchedScreen` set. | The host releases the watched page (`releaseAgentPage`). | unit `testStopWhileWatchingKeepsThePageAsThePersonsAndClosesTheRest` |
| 10 | Several accounts: each had its own stage, chip and guard. | Another account becoming active suspends the others (`suspendOffscreen`); the limits are in "Several accounts". | unit `testSuspendClosesEverythingAndHidesTheChip` |

**The re-review** (same reviewer): 9 of the 10 verified with its own probes, #10 partial, and one new must-fix. The
lead added two items from the Android review. Fixed:

| Finding | Fix | Test |
| --- | --- | --- |
| Must-fix: after a hand-over, a field the person had tapped stayed theirs until it lost the focus, so every bot command answered `person_typing`. | A 4 s window for the tap as for the keys; Done, I can't, Give back and putting the page away clear it; `click` is never refused. | smoke 18; unit `testOnlyTypingActionsWaitForThePerson` |
| The shim's reply handler let any page ask whether a person watches, and every Relay page carried the shim (a fingerprint). | No reply handler; the agent page script only on agent pages, removed when Stop leaves the page to the person; geolocation by iOS 27's delegate without a script. | smoke 11, 19 |
| The person's own pages reloaded after every crash. | At most twice in two minutes, as WebKit did. | (code) |
| A suspended account kept claiming commands. | No claims while suspended; claims again when the account is back. | unit `testASuspendedAccountClaimsNothing` |
| Android: page→native bridges on a staged page (the share sheet over the chat). | Audited (see "What a staged page can reach"): share, clipboard, full screen, picture in picture, passkey, payment and Web Audio refused by the agent page script; Telegram's OAuth and file-saving bridges refused while headless; the bot is told. | smoke 19 |
| Android: an opener's navigation under a popup recorded as the person's. | The openers count as the agent's pages. | smoke 20; unit `testAnOpenerUnderAPopupIsStillTheAgentsPage` |

**Before the commit** (the reviewer's go, with one should-fix): during a hand-over or Take over the person could not
use a passkey, a payment, the share sheet or the clipboard on the page either, although the bot was told to hand the
page over for exactly that; and after Stop the current document kept refusing until it reloaded. Both fixed with the
script's keyed switch (above); smoke 21 checks the person's own Copy during a hand-over, the bot refused again after
Done, and her Copy after Stop; unit `testTakeOverLiftsTheRefusalsUntilGiveBack`. The notes handler stays in the
controller while the person has the page (one per controller, `relayControllersWithNotes`): a second one under the
name made WebKit raise (Relay crashed at Done, smoke 6 caught it), and a replaced one no longer reached the documents
already loaded (smoke 19 caught it). Then: smoke `--offscreen` 57 / 57, default 7 steps, `--extras` 60 / 0, unit tests
19 / 19, `relay-lab-check.sh` ok (`report-shots/offscreen-fix3/`).

