# Background tabs for bot apps (plan, 2026-12-08)

Status: **plan, draft 2** (after the Fable design review, at the end). Branches: iOS `relay/background-tabs` (worktree
`~/Developer/relay-calls-integration/ios-bgtabs`, from `6dcd865dd4`), Android `relay-background-tabs` (worktree
`~/Developer/relay-android-wt/bgtabs`, from `dff1d264c`). Versions: server plugin 0.16.4 → 0.16.5, Hermes plugin
0.24.4 → 0.24.5 (the live Hub cards work also takes 0.16.5 / 0.25.0: whichever merges second takes the next number).

**Shipped together (2026-12-08):** live Hub cards and background tabs were merged on `relay/integrate-live-bg` /
`relay-integrate-live-bg` and released as **server plugin 0.16.6, Hermes plugin 0.25.1, skill 0.9.1** (0.16.5 and
0.25.0 / 0.24.5 were never released). A card run (origin `card` / `card-tap`, a snapshot page) may call
`relay.background.status` and `eval` on an open background tab, never `open`, `media` or `close`
(`RelayAppSchemeHandler.refusedInSnapshot(cardRun:)` and `RelayAppBackgroundTabs.allowed`), and the run's deadline
clamps the eval's timeout as it does a browse's. Hub's `RelayBackgroundRefresh` participant registry is the only
scheduler; background tabs register nothing.

## The problem

Vitalik (a Hermes bot) built an "Apple Music · Made for You" app: «Слушать» opens music.apple.com in a hidden tab
(`relay.browse(url, fn, {keep: 'player'})`), presses Play, and the track plays with the owner's subscription. It stops
when the person closes the app's card: kept pages belong to the app's screens (`RelayAppView.deinit` →
`native.closePages(appId, nil)` when the app's last screen goes), close after 5 min idle, on a memory warning, or when
a fifth page needs room. Nothing holds an audio session, `relay.json` cannot ask for any of it, and the person has no
place to see or stop a hidden tab.

Owner: "don't we have a technical ability to keep a background tab?" and "maybe we should generalize? not only audio?"

## Today (measured or read in code)

- Hidden pages (`RelayAppHiddenPage`): a `WKWebView` on the browser's store (or an isolated one), phone-sized, in a
  1 pt holder (alpha 0.01) at the bottom of the main window's root container: in the hierarchy, so not throttled.
  `mediaTypesRequiringUserActionForPlayback = .all`; `relay.browse`'s `fn` runs with `callAsyncJavaScript`, which
  WebKit runs as a user gesture (that is how Vitalik's Play worked: there is `_evaluateJavaScriptWithoutUserGesture`
  SPI precisely because the public calls carry one).
- Pool: `RelayAppNative.pages`, at most 4 (busy and kept), keyed by app + key + session.
- `UIBackgroundModes` already has `audio`, `fetch`, `voip`, `processing`, `remote-notification`;
  `BGTaskSchedulerPermittedIdentifiers` has `<bundle>.refresh` (`RelayBackgroundRefresh`: one `BGAppRefreshTask`,
  scheduled at every background entry, 25 s of `MattermostSync.backgroundRefresh`).
- Audio: Telegram's `ManagedAudioSessionImpl` is a stack of holders; the newest holder is activated, the previous one
  gets `deactivate(temporary)`; a `.voiceCall` holder is never displaced (pinned by `TelegramAudioTests`). When the
  stack empties the session is deactivated after 1 s. Telegram's `MediaManager` owns `MPNowPlayingInfoCenter` and
  `MPRemoteCommandCenter` for its own music/voice player and sets `isEnabled = false` on commands when it stops.
- Android: `NativeHelpers` (pure Java, JVM-tested) + `HiddenWebPage` (WebView in a 1 px holder on the activity's
  content root, `setMediaPlaybackRequiresUserGesture(true)`); `RelayAgentService` is a `specialUse` foreground
  service; Telegram's `MusicPlayerService` uses `MediaSessionCompat`; there is **no WorkManager** dependency.

## 1. The primitive: an app-owned background tab

A **background tab** is a hidden page owned by an app (not by one of its screens), addressed by a name the app picks.

- Outlives the app's page, its card, its tiles, the Apps tab and the Hub. Any surface of the same app (page, card,
  tile, live Hub card run) reattaches by name.
- Lives until: the app closes it; the person stops it (indicator, app menu); the app is deleted or its new version no
  longer declares background tabs; the account signs out or another account takes the screen; Relay is terminated or
  the OS kills the web content process (the tab then reports `crashed` and goes). Tabs never come back after a
  relaunch (no persistence: a site's session lives in the browser store anyway).
- A separate pool from `relay.browse`'s pages: never evicted by `relay.browse`, never closed by the 5-minute sweep or
  the app's last screen. Limits: **2 per app, 4 in all**; at most **one playing** audio tab at a time (starting one
  pauses the other).
- Idle rule: a tab that is not playing and that no surface has called for **30 minutes** is closed (`reason: idle`),
  unless it declares `keepalive`. A memory warning closes idle non-playing tabs first (after `relay.browse`'s idle
  pages); a playing tab is never closed by Relay on its own.
- Both deletion paths close the app's tabs (the pull's tombstone and the local Delete both reach `forgetLocally`,
  review 16).

### JS API (`relay.background`, in every app page and widget)

```js
const r = await relay.background.open('player', 'https://music.apple.com/…', {
  capabilities: ['audio'],          // what it may do; each must be declared in relay.json (below)
  label: 'Apple Music',             // what the person sees in the indicator (default: the site's host)
  fn: async () => { document.querySelector('[data-testid=play]')?.click(); return true; },  // optional, as relay.browse
  args: [], waitFor: '…', timeout: 30000, session: 'shared', interactive: true, world: 'page',  // as relay.browse
  reload: false,                    // an open tab with the same name is reused (no reload) unless reload or a new url
});
// → {ok, value, tab: Status}      errors: RelayBackgroundError {code, message, ...} (relay.browse's codes plus below)

await relay.background.eval('player', fn, {args, timeout, world})   // fn in the tab (a user gesture on iOS) → value
await relay.background.media('player', 'toggle')     // play | pause | toggle | next | previous | seek (value: s)
await relay.background.status('player')              // Status | null ; status() → [Status] of the app
await relay.background.close('player')               // close() closes all of the app's tabs → {ok, closed}
relay.background.on((e) => …)                        // = addEventListener('relay:background', e => fn(e.detail))
```

`Status`: `{name, url, title, label, capabilities, state, since, last_used, session, media?, last_message?}`.
`state`: `loading | ready | playing | paused | needs_person | crashed | closed`. `media`: `{playing, title, artist,
album, artwork, position, duration, actions}` from the page's Media Session API (or the playing element; display
only), `playing` from WebKit's own media state.

In the tab's **isolated world** (`world: 'isolated'` in `eval`; the site's own scripts cannot reach it, review 12)
Relay adds `relayTab.post(data)`: code the app installed there (a `MutationObserver` on a price, a chat counter) posts
values back; each post reaches the app's open surfaces as a `relay:background` event (`{name, kind: 'message',
data}`) and is kept as `last_message` (≤ 64 KB JSON, at most 4 posts a second). That is how a kept-warm session streams
into the app's page, tile or (through `status`) a live Hub card while Relay runs.

Events (`relay:background` on every open surface of the app): `{name, kind: 'state' | 'media' | 'message' |
'closed', status, reason?}`; `closed` carries `reason`: `app | person | idle | memory | crashed | removed | account |
limit | capability`. Every open, eval, media, close and closing reason also goes to the app's activity log
(`relay_app_log`, kind `background`, review 20).

Errors (new): `not_declared` (a capability the head's `relay.json` does not list), `needs_tap` (`open` that creates an
audio tab without a person's tap in the calling page: `navigator.userActivation` `isActive || hasBeenActive`, as
`relay.agent.task`; reattaching to an open tab needs none, review 13), `limit` (2 per app / 4 in all), `no_tab`
(eval/media on a name that is not open), `snapshot` (a snapshot may only call `status`).

Why a new namespace rather than `relay.browse(…, {scope: 'app'})`: kept browse pages keep their current semantics
(evictable cache); a background tab is a different object with an owner-visible lifetime, capabilities and a status,
and bots get one obvious API to read about. Internally both use the same hidden page and the same browse flow
(load → settle → waitFor → blockers → hand-over to the person → fn). `send` was dropped (review 12): `eval` covers it.

Transport: `POST /__relay/background/{open,eval,media,status,close}` through the app's scheme handler, answered from a
Task like the other helpers (`RelayAppSchemeHandler.nativePaths`). Origins: section 4.

## 2. Capabilities (`relay.json`)

```json
{ "background": ["audio", "keepalive"] }
```

`"background_audio": true` is accepted as `["audio"]`. Unknown names are a `bad_manifest` on push ("background lists
audio, keepalive"); the device ignores unknown ones. A tab without capabilities is allowed for any app (a foreground
hidden tab that outlives screens); each capability must be in the **head's** manifest at the call, and a new head that
drops one ends what depends on it (the audio tab is closed; a keepalive tab falls back to the idle rule).

`refresh` (periodic background runs) is **not** in v1 (review 7): scheduling belongs to the live Hub cards work, whose
card runs may `relay.background.eval` an existing tab (section 4).

What each one gives, honestly:

| capability | foreground (Relay on screen) | background (another app, home screen) | locked |
|---|---|---|---|
| none | runs | **iOS:** suspended a few seconds after Relay leaves the screen, resumes on return (sockets usually drop; the site reconnects). **Android:** keeps running while the process lives (cached; timers throttled, Doze may cut network; no guarantee) | as background |
| `audio` | plays | **iOS:** audio-only `<audio>`/`<video>`-without-video-track elements keep playing (`UIBackgroundModes` audio; Relay holds a mixable silent keep-alive while the tab plays and 30 s after, so track gaps do not suspend Relay). **Video elements with a video track and Web Audio (`AudioContext`) are paused by WebKit in the background** (YouTube stops at lock). Lock-screen controls come from WebKit's own Media Session support (*device check*). After a phone call while locked, resuming is best effort. **Android:** foreground service `mediaPlayback` (started at `open`) + MediaSession notification with controls | as background |
| `keepalive` | never idle-closed | **iOS:** cannot be honoured: Relay could keep itself running with silent audio, but WebKit suspends the web content process of a page in a backgrounded app anyway, so the page would not run; suspended like "none". **Android:** foreground service (`specialUse`, the agent's pattern) keeps the process and the page; no wake lock in v1, so with the screen off the CPU may sleep and timers stop (the socket stays; Doze applies) | as background |

Picture in picture (video), location and background refresh are **later**.

## 3. Audio

### iOS

WebKit plays a page's media out of process on its own audio session (attributed to Relay), not on Relay's
`AVAudioSession` (review 1). So Relay does **not** push a non-mixing playback holder for the tab (that would interrupt
WebKit like another app's audio would) and does not pause/resume the page itself on interruptions: WebKit already
pauses on an interruption and resumes when the interrupter deactivates with `notifyOthersOnDeactivation`.

- **Web view of an audio tab** (a fresh one when `open` asks for audio; an existing tab without audio is replaced):
  `allowsInlineMediaPlayback = true`, `allowsPictureInPictureMediaPlayback = false`,
  `mediaTypesRequiringUserActionForPlayback = []` (sites that make a new element per track; the tap rule on `open`
  stands in, review 6).
- **Tabs without `audio`** are made silent: `setAllMediaPlaybackSuspended(true)` at creation and a document-start
  script that refuses `AudioContext` / `webkitAudioContext` (the suspension does not stop Web Audio, measured for agent
  pages), so an `eval` (a user gesture) cannot start sound in a tab the person cannot hear-stop (review 3).
- **State, ground truth:** `WKWebView.requestMediaPlaybackState` (`none | playing | paused | suspended`) polled every
  2 s while an audio tab lives (also the watchdog for a GPU-process crash, which fires no termination callback).
  **Metadata** from a page-world document-start observer (wraps `navigator.mediaSession.metadata` /
  `setActionHandler` / `playbackState`, `HTMLMediaElement.prototype.play`, element events, `AudioContext` state) posted
  to a `relayBackgroundMedia` handler, throttled; it may be spoofed by the site and is only used for display.
  `__relayMediaAction(action, value)` calls the page's Media Session handler, else the playing element.
- **Guard against Relay's own audio (review 3):** a self-started `play()` (auto-advance) would activate WebKit's
  session over a call or a recording. While a call is ongoing (`hasOngoingCall`) or Relay records
  (`ManagedAudioSession.getIsRecordingActive`, polled with the state), Relay calls `setAllMediaPlaybackSuspended(true)`
  on audio tabs and `false` afterwards (WebKit resumes what it suspended). Relay's own voice/music playback interrupts
  WebKit's session as another app would; an auto-advance during a voice message can take the audio back (accepted).
- **Keep-alive (review 6):** while an audio tab plays and for 30 s after it pauses, Relay pushes a
  `ManagedAudioSession` holder `.play(mixWithOthers: true, once)` and plays a silent `AVAudioPlayer` loop, so a gap
  between tracks or a network stall does not let iOS suspend Relay. Mixable: it never interrupts WebKit's session. It
  is pushed only while none of Relay's own audio is active (no call, recording or playback holder: pushing over a
  recording would stop it). A newer Relay holder (a voice message, a call) displaces it for good: the silent player
  stops, that audio keeps Relay running, and when it ends `ManagedAudioSession` deactivates the session with
  `notifyOthersOnDeactivation`, which lets WebKit resume the page; the pool's next tick (2 s) pushes the holder again.
  DEBUG switch `bgtabs do=keepalive on=0|1` for the device check.
- **Now Playing:** WebKit's own (it publishes Media Session metadata and handles remote commands). Relay does not
  write `MPNowPlayingInfoCenter` in v1 (review 4); if the device check shows no entry, a Relay-side entry is the
  follow-up.
- Crash or jetsam of the web content process (WebKit's termination callback, checked on every 2 s tick): the tab
  closes with reason `crashed` and the keep-alive's tail runs out. A GPU-process crash fires no callback: the media
  state poll then reads `none`, the tab shows as not playing (`ready`) and the keep-alive ends after its tail; it is not
  reported as `crashed` (review 17, partly).

### Android

- `HiddenWebPage` for an audio tab: built on `MutableContextWrapper(applicationContext)` (review 10: a destroyed
  activity is not leaked; the base is swapped on attach), `setMediaPlaybackRequiresUserGesture(false)` (Android's
  `evaluateJavascript` is not a gesture; the tap rule stands in), the same observer script reporting through a
  WebMessageListener (`__relayTab`, main frame only for media). Tabs without `audio`:
  `setMediaPlaybackRequiresUserGesture(true)` stays, and `AudioContext` / `speechSynthesis.speak` are refused.
- Android 13+ builds the media controls from the session's `PlaybackState`, so Stop is a custom action there
  (`relay.stop`), not a notification button.
- `RelayBackgroundTabsService` (TMessagesProj): one foreground service, `foregroundServiceType="mediaPlayback|
  specialUse"`, **started at `open`** (the tap rule means Relay is in front, review 9) and held while an audio or
  keepalive tab lives; the type follows the tabs with a second `startForeground`. MediaStyle notification for an audio
  tab (artwork, title, play/pause/next/previous, Stop) from `MediaSessionCompat` mirrored from the page's state
  ("Relay keeps <label> open" + Stop for keepalive).
- **No audio focus request** (review 8): Chromium's WebView takes focus itself when media plays; Relay mirrors state
  into the MediaSession only. Telegram's own player and calls take focus from the WebView as from any app.
- When the activity is destroyed while tabs live, their WebViews are detached (kept by the pool) and re-attached to
  the next activity's content root. **Device check.**

## 4. Shared with the live Hub cards

- **Scheduling stays with the Hub plan** (review 7): no participant registry, no job here. A card run (origin `card`
  in that plan) may call `relay.background.status` and `relay.background.eval` on a tab that is already open (never
  `open`, `media` or `close`), so a kept-warm session can feed a live Hub card while Relay runs or wakes.
- The rule here: origin `snapshot` → `status` only; any other non-app origin → `status` and `eval`; `app` and
  `widget` → everything.

## 5. Visibility and control

- **Indicator** (iOS: a small capsule on its own passthrough overlay over the window's root, presented like the agent
  chip; bottom centre above the tab bar and the keyboard, at most 280 pt wide, so it stays clear of the agent chip,
  which lives on the side edges; Android: the same capsule over the main activity, plus the service's notification):
  - one tab: the app's emoji on its colour + "Apple Music · Song — Artist" (audio) or "music.apple.com · open";
    play/pause (audio) and ✕ (Stop);
  - several: "2 background tabs" + the playing one's title; ✕ stops all; a tap opens a list: each row with the app,
    label, what it is doing (Playing / Paused / Keeping the session / Needs you / Open), play/pause, **Show page**
    (opens the tab's current address in Relay's browser on the same session: how the person signs in again or sees
    what a hidden tab shows, review 14), Open app, Stop; footer "Stop all".
  - Shown whenever any tab is alive (the owner asked never to have hidden audio). Accessibility ids
    `relay-background-pill`, `relay-background-list`.
- App menus: the app's capsule ⋯ and its tile's long-press get "Stop Background Tab" (or "… Tabs (2)") while the app
  has one. There is no Settings ▸ Apps screen today; the indicator's list is the global place.
- Stop = close the tab (pause media first, then remove the web view; the keep-alive and the Android service end with
  the last tab that needs them).

## 6. Safety (light: owner build, no new prompts)

- Only apps whose head declares a capability get it (device check + plugin validation); no capability needed for a
  plain background tab (it is visible in the indicator like any other, and silent).
- An `open` that creates an audio tab needs a tap in the calling page (`needs_tap`).
- Closed on app deletion (both paths), sign-out (`account.loggedOut`), account switch (`suspendOffscreen`), a head that
  drops the capability, and Relay's termination. The person can always Stop.

## 7. Overlap with the live Hub cards (`relay/hub-live`)

| shared piece | live Hub cards | background tabs | plan |
|---|---|---|---|
| background scheduler | runs due cards in the `BGAppRefreshTask` / Android periodic work | none in v1 | the Hub plan owns scheduling (review 7) |
| offscreen runner | fresh widget page per run (`RelayHubLiveRunner`) | long-lived tab, separate pool | separate objects; both on `environment.hostView()`; Hub runs are one at a time, tabs ≤ 4 |
| widget → data path | `relay.widget.card(fields)` | a card run may `relay.background.status` / `eval` an open tab | a card can show a kept-warm tab's value without another path |
| `RelayAppNative.respond` / scheme handler | adds origin `card` (browse like `snapshot`) | adds `/__relay/background/*`; `snapshot` → status only; other non-app origins → status + eval | small textual merge conflict in the same switch / `refusedInSnapshot` |
| versions | 0.16.5 / 0.25.0 | 0.16.5 / 0.24.5 | the second merge takes the next number (Hermes 0.25.1 if this lands after) |

## 8. Bot side

- **Server plugin** (`infra/relay-browser/server/widgets.go` `parseManifest`): validate `background` (a list of known
  names, no duplicates) and `background_audio` (boolean); expose `background` in the version info (`appVersionInfo`)
  so `relay_app_list` can show it. Plugin 0.16.5, tests in `widgets_test.go`.
- **Hermes** (`tools/hermes-relay-browser`): plugin 0.24.5; skill `references/apps.md` gets "Background tabs": when to
  use one and which capability (music the person starts → `audio`; a logged-in page kept open while the person uses
  Relay, a long task the person started, a page whose values stream into the app or a live Hub card → no capability,
  or `keepalive` when it must survive Relay leaving the screen, which only Android honours), the API, the UI pattern
  (Play/Stop/status: render from `status()` on load, listen with `relay.background.on`, feature-detect
  `relay.background`), what does not work (video and Web Audio in the background on iOS, no background refresh) and the
  honest platform table; `SKILL.md` gets a short pointer. `relay_app_push`'s description mentions `background`. Skill
  baseline / guard updated as its tests require.

## 9. Implementation map

iOS (new files keep the change separable):
- `RelayAppsCore/RelayAppBackgroundTabs.swift`: the pool, limits, lifecycle, status, events, idle sweep, routes, the
  media state poll and the guards; `RelayAppBackgroundScripts.swift`: the observer, the silencer, `relayTab.post`;
  a `RelayBackgroundAudioHosting` protocol (keep-alive on/off, call/recording state) set by the Relay adapter.
- `RelayAppNative.swift`: route `/__relay/background/*`; make the browse flow callable on a given page; the memory
  warning also reaches the tabs.
- `RelayAppPage.swift`: `relay.background` in the bridge; `nativePaths`; a weak registry of live pages for events.
- `RelayAppModels.swift`: manifest `background` (parser revision 6).
- `RelayAppsManager.swift`: close on delete / capability dropped.
- `RelayAgentSessionRelay/RelayAgentBackgroundTabs.swift`: `installBackgroundTabs()` (indicator controller, the
  keep-alive through `ManagedAudioSession` + silent player, call and recording state, sign-out / account switch,
  DEBUG `bgtabs` remote), deps `TelegramAudio`.
- `RelayAppsCore/RelayBackgroundIndicator.swift`: the capsule and the list (Telegram-free, also for the Lab).
- App menus (capsule ⋯, tile long-press): one item each.

Android: `relay-agent` (pure Java: `BackgroundTabs` pool/limits/state/status/events, `AppManifest` `background`, JVM
tests), `relay-agent-android` (`HiddenWebPage` audio config + observer + application-context wrapper, routes in
`AppNative`, bridge JS), TMessagesProj (`RelayBackgroundTabsService`, indicator, manifest entries).

## 10. Tests

- Swift (SwiftPM `RelayAppsCore`): manifest parse (`background`, alias, unknown), limits, idle rule, origin rules,
  tap rule, state from WebKit's media state, keep-alive window (playing + 30 s), guard decisions (call / recording →
  suspend), status JSON, bridge script contains the API, scripts' string checks.
- Go: manifest validation; version info carries `background`.
- Hermes: skill/doc guard tests; version strings.
- Android JVM (`relay-agent`, `--no-daemon --max-workers=1`): the same rules on `BackgroundTabs`, `AppManifest`.
- mbp-128: iOS simulator build + smoke (`tools/relay_background_tabs_smoke.py`): a test app with `background:
  ["audio"]` opens a tab on a local page that plays a generated WAV in `<audio>` with Media Session metadata; close the
  card → still `playing`; `media pause/play`; Stop from the indicator (DEBUG remote); delete → closed; limits. Android:
  build + the JVM suite there.
- **Device (owner, short script in the report).** No device spike before code (review 2 rejected: the phone and its
  owner are off limits for this agent); instead every branch the spike would choose is a DEBUG switch, so one device
  session decides: keep-alive on/off, Now Playing present or not, lock with two track changes.

## 11. Risks and unknowns

1. **WebKit in the background (biggest).** Expected: audio-only elements keep playing with the audio mode and the
   keep-alive; video tracks and Web Audio pause. If audio stops at lock even with the keep-alive, the remaining options
   are worse (a pause/resume trick on `didEnterBackground`).
2. **Now Playing**: relying on WebKit's; if it does not publish one for a third-party app, a Relay-side
   `MPNowPlayingInfoCenter` entry from the observer's metadata is the follow-up.
3. **Keep-alive holder** `.play(mixWithOthers: true)`: pushing it deactivates Telegram's own active holder (a voice
   message playing when the person starts music in a tab pauses; accepted). It never sits above a call (a call's
   holder is pushed later and is never displaced).
4. **Memory**: a music site's web content process is large; jetsam in the background kills it first → `crashed`
   (reported; the keep-alive stops).
5. **Hidden page host**: the 1 pt holder lives in the main window's root container; the account switch closes tabs.
6. **Android**: a WebView re-attached after its activity died, OEM battery killers, Android 14+ FGS rules (the service
   starts at `open` in the foreground; `specialUse` needs the manifest property).

## Status (2026-12-08)

- iOS: implemented (`RelayAppBackgroundTabs.swift`, `RelayBackgroundIndicator.swift`, `RelayAgentBackgroundTabs.swift`,
  hooks); SwiftPM `RelayAppsCore` tests pass (BackgroundTabsTests); the simulator app builds on mbp-128; simulator
  smoke `tools/relay_background_tabs_smoke.py` (MacBook side: `tools/relay_background_tabs_sim_setup.sh`, a dedicated
  clone of the signed-in Relay sim). Independent Opus review done; its fixes are in.
- Server plugin 0.16.5 and Hermes 0.24.5 (skill 0.8.3): done, tests pass.
- Android (`relay-background-tabs`): see the branch.
- Waits for a device: everything in "Device check" below (background and lock-screen behaviour cannot be checked on a
  simulator).
- **Note for the live Hub cards merge:** this plan no longer adds the `RelayBackgroundRefresh` participant registry
  (review 7): the Hub branch adds it. Origin `card` gets `status` **and** `eval` on `/__relay/background/*` (not
  status only), so a card run can read a kept-warm tab.

## Review (Fable, 2026-12-08) and what changed

Accepted:
1. WebKit plays on its own audio session: no non-mixing Relay holder, no Relay pause/resume on interruptions (WebKit
   does both); the 10-minute resume rule and the 60 s tail are gone.
3. Guard: audio tabs are suspended (`setAllMediaPlaybackSuspended`) during calls and recordings; tabs without `audio`
   are always suspended and refuse `AudioContext`.
4. Now Playing left to WebKit in v1; no Relay entry, no dedupe.
5. The table says video and Web Audio stop in the background; the observer reports `AudioContext` too.
6. Keep-alive (mixable holder + silent player) is the default while playing and 30 s after; audio tabs need no gesture
   per play.
7. `refresh` cut; the Hub plan owns scheduling; card runs may `eval` an open tab.
8. Android: no audio focus request; MediaSession mirrors the WebView.
9. Android: the service starts at `open`.
10. Android: tabs on an application-context wrapper.
11. Android `keepalive` worded honestly (no wake lock in v1).
12. `send` dropped; `relayTab.post` only in the isolated world; WebKit's `requestMediaPlaybackState` is the truth for
    `playing`.
13. Tap rule `isActive || hasBeenActive`, reattach exempt.
14. "Show page" in every row.
16. Both deletion paths close tabs.
17. Crash / GPU-process watchdog through the media state poll; the keep-alive stops.
19. Resume after a locked call is best effort (table).
20. Activity-log entries; version note.

Rejected or changed:
2. A device spike first: not possible here (the owner's phone is off limits to this work, the build host has only
   simulators). Replaced by DEBUG switches for every branch it would decide and a short device script.
15. One shared overlay with the agent chip: rejected to keep the work separable from the agent's presence code (and
   from the parallel Hub work); the capsule sits bottom centre, the chip on the side edges.
18. iOS `keepalive` through silent audio: rejected: it would keep Relay running, but WebKit still suspends a
   backgrounded app's web content process, so the page would not run; the table says why.

## Device check (owner, ~15 minutes, iPhone with a debug or TestFlight build of this branch)

Needs an app with `"background": ["audio"]` whose «Слушать» button calls `relay.background.open('player',
'https://music.apple.com/…', {capabilities: ['audio'], fn: <press Play>})` (Vitalik's Apple Music app after he moves it,
or the skill's example). Note for each step what you hear and see.

1. Tap «Слушать». The music plays; a capsule appears at the bottom: the app, "Playing · Song — Artist", ⏸, ✕.
2. Close the app's card, then switch to Chats. Still playing; the capsule stays.
3. Lock the phone. Still playing? Is there a lock-screen player (title, artwork, ⏯, ⏭)? Do ⏯ and ⏭ work?
4. Wait for two track changes while locked (the gap is where iOS could suspend Relay). Still playing?
5. Unlock, open a chat, play a voice message. The music pauses for it; after it ends, does the music come back?
6. Record a voice message. No music while recording; afterwards it resumes or stays paused (say which).
7. Get a call (or make one). The music never plays over the call; after the call, note whether it resumes.
8. Ring/silent switch to silent: still plays.
9. Tap the capsule: the list shows the tab with Play/Pause, Show Page, Open App, Stop. Tap Show Page: Relay's browser
   opens music.apple.com signed in. Back, tap Stop: the music stops and the capsule goes.
10. Start it again, then long-press the app's tile: "Stop Background Tab" stops it.
11. Start it again and leave the phone locked 20 minutes. Still playing?

If 3 or 4 fail: debug builds can turn the keep-alive off and on (`tools/relay-remote.py <udid> bgtabs do=keepalive
on=0|1`, `bgtabs do=state` shows the holder and the silent player); tell us which way it failed. If there is no
lock-screen player in 3, WebKit does not publish one for Relay and a Relay-side Now Playing entry is the follow-up.
