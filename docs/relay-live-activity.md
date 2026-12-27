# Relay Live Activity: the agent in the Dynamic Island and on the lock screen (plan, 2026-12-13)

Status: **plan, draft 1** (before the Fable review). Owner (2026-12-13): "current implementation looks nice, and a real
Dynamic Island could really improve the UX when we hide the app". The in-app island (docs/relay-browser-v2.md, 3.2)
stays as it is; this adds an ActivityKit Live Activity for when Relay is not on screen. iOS first; Android later (an
ongoing notification is the counterpart).

Branch `relay/live-activity` (from `relay/browser-v3`), worktree `~/Developer/relay-calls-integration/ios-browserv2-hub`.

## What the person sees

One activity per account while agent work or background tabs exist (not one per task: the system shows one
activity per app in the Dynamic Island anyway, and a phone holds few). Its content follows the in-app island's model
(`RelayIslandModel`, RelayBrowserKit): the same front task, the same words.

| State | Compact (leading · trailing) | Minimal | Expanded / lock screen |
|---|---|---|---|
| working | bot initial · step icon (▶N when background tabs) | bot initial | the step in the chat's words («👆 Нажимаю «В корзину»»), «Виталик · DNS · корзина», elapsed time (`Text(timerInterval:)`, no updates needed) |
| waiting / person has the page | bot initial · ✋ | ✋ | «Страница у вас» / «Виталик ждёт» |
| needs you | bot initial · «Нужны вы» in orange | orange ✋ | orange: «Нужны вы · Запись МИД · Минск», the request («Введи код с картинки…»), «Открыть» |
| confirm (2.4) | bot initial · «?» purple | ? | «Виталик спрашивает · dns-shop.ru», the title («Перейти к оформлению?»), «Открыть» |
| done | ✓ · «9 шагов» | ✓ | «✓ 9 шагов · 4 мин», the first line of the answer; then it ends (dismissal after 15 min) |
| background tabs only | app icon · ▶N | ▶ | «Roveband · играет» · ▶/⏸ (iOS 17 `Button(intent:)` → an App Intent the app runs) |

- A tap (`widgetURL`, and a `Link` on «Открыть») opens `relay://agent?task=<id>`: the app watches that task's page
  (`AgentBrowserSession.openTask(id:)`), or the overview when there are several and none needs the person.
- Several tasks: the front one is the one the in-app island shows (needs-you first, then working); the expanded view
  adds «и ещё 2» and the tap opens the overview.
- Dark/light, the lab's colours (purple #7B61FF, orange #FF9F0A); bot avatar = initial on the bot's colour (no network
  images in an activity; an App Group file with the avatar later, if wanted).

## Lifecycle

- **Start.** ActivityKit starts an activity only while the app is in the foreground (`Activity.request`), or by a
  push-to-start (iOS 17.2+). Start it when the first agent task becomes live or the first background tab plays, while
  Relay is open (the usual case: the person just asked the bot). While Relay is in the foreground the system shows
  no Dynamic Island for it (the in-app island does the job); the lock screen shows the activity.
- A task that starts while Relay is in the background (a cloud task, a scheduled job): push-to-start from the server
  (phase B) on 17.2+; otherwise the activity starts the next time Relay is opened.
- **Update.** From the app while it runs (it keeps running in the background while it drives a page or plays a
  background tab: the agent's keep-awake and audio sessions): on every island-model change, coalesced to at most one
  update per 2 s, the needs-you, confirm and done changes at once. From the server by APNs while the app is
  suspended (phase B).
- **End.** All tasks done/stopped and no background tab: the done state for its dismissal window, then `end`. The
  person's Stop in Relay ends it at once. The system ends any activity after 8 h (then it stays on the lock screen up
  to 4 h): the app starts a new one when it comes back with work still live. A `staleDate` of 10 min after the last
  update greys it ("Relay не отвечает") when the app died.
- One activity per account (multi-account: the active account's; the others' work shows in-app).

## Code

- **`submodules/RelayLiveActivityKit`** (new, Foundation + ActivityKit only, iOS 16.1+ by `@available`): `RelayAgentActivityAttributes` (`ActivityAttributes`: the account id, the bot name) and its
  `ContentState` (mode, title, step text, step icon, site, message, counts, started-at, done summary): a small Codable
  struct (< 4 KB, the push limit). A pure mapping `RelayIslandModel → ContentState` lives in RelayBrowserKit with
  tests (Mojo).
- **Extension** `Telegram/RelayLiveActivity/` (SwiftUI): `RelayLiveActivityWidget` (`ActivityConfiguration` with the
  lock-screen view and `DynamicIsland { … }`), a `WidgetBundle` with only it. Strings: the ContentState carries the
  words (already in the person's language), the extension has none of its own except «Открыть» / «Нужны вы» from
  RelayBrowserKit's AgentStrings (linked in).
- **App** (RelayAgentSessionRelay): `RelayLiveActivityController` subscribes to the session's island-model changes
  (the hook `updatePresence` already calls), the progress feed (done) and the background tabs; starts, updates, ends;
  collects `pushTokenUpdates` (and on 17.2+ `pushToStartTokenUpdates`) and registers them with the server plugin.
  The `relay://agent` link in `MattermostLinks`.
- **Info.plist**: `NSSupportsLiveActivities = YES`, `NSSupportsLiveActivitiesFrequentUpdates = YES` (a higher push
  budget; the person can turn it off in Settings).

## Build (Bazel) and signing

- `ios_extension(name = "RelayLiveActivityExtension", bundle_id = "{telegram_bundle_id}.Widget", …)` beside the
  existing (unembedded) Telegram `WidgetExtension`, with an Info.plist `NSExtensionPointIdentifier =
  com.apple.widgetkit-extension`, `provisioning_profile = "@build_configuration//provisioning:Widget.mobileprovision"`,
  and added to the app's `extensions`. rules_apple builds WidgetKit extensions already (Telegram's widget target is
  kept buildable here), ActivityKit is an SDK framework: nothing new in the rules.
- The bundle suffix `.Widget` is chosen because the build system already maps it to `Widget.mobileprovision`
  (`build-system/Make/BuildConfiguration.py`, `copy_profiles_from_directory`); a new suffix would need that table
  changed too.
- **What the owner must create (blocker for a device build; the simulator needs nothing):**
  1. An App ID `org.relaychat.Relay.Widget` (explicit) in team H8QG3CBM96. Capabilities: none required (Live
     Activities need no entitlement); App Groups `group.org.relaychat.Relay` only if we later pass avatars.
  2. Provisioning profiles for it: Development (with the devices of the existing development profile) and App Store.
  3. Both in the codesigning repository the device builds read (`--gitCodesigningRepository`, encrypted like the
     others), so `build-input/configuration-repository/provisioning/` gets `Widget.mobileprovision`.
  Without them a device build fails at signing the extension; the extension can be left out of device builds by a
  flag until then.
- APNs: no new key. The team's APNs auth key (`.p8`, the one relay-calls signs VoIP pushes with) signs Live Activity
  pushes too (topic `org.relaychat.Relay.push-type.liveactivity`).

## Push updates (phase B, server plugin `org.relaychat.browser`)

- The device registers each activity's push token: `POST /v2/live-activities {device_id, account activity id,
  token, environment}` (and the push-to-start token per device); `DELETE` when it ends.
- The plugin sends `apns-push-type: liveactivity` pushes (HTTP/2, provider token: the relay-calls `apnsSender` code,
  copied) only while the person's Relay is not present (the plugin's device presence, `cloudPresence`); while it is,
  the app updates the activity itself (no double updates, no budget spent).
- What the plugin knows without the app: the commands (action, task, title), hand-overs and confirmations (needs you
  / done / declined), the cloud browser's pages, and the chat's progress posts (`relay_progress` props: a new
  `MessageHasBeenPosted` / `MessageHasBeenUpdated` hook for bot posts in DMs with a person who has an activity).
  From these it builds the same ContentState (a Go copy of the mapping, with shared test vectors like the phrase
  vectors).
- Priority: 10 for needs-you, confirm and done (with an `alert` so the screen lights up: «Виталик: нужны вы»),
  5 for steps (budget-free); steps coalesced to one push per 15 s. `stale-date`, `dismissal-date` for done.
- Configuration: `APNsKeyPath`, `APNsKeyID`, `APNsTeamID` in the browser plugin's settings (as relay-calls).
- Push-to-start (17.2+) for a cloud task while Relay is closed: `event: start` with the attributes.

## Limits and budget

- 8 h active per activity; 4 KB payload; the system throttles frequent priority-10 pushes (hence 5 for steps and
  `NSSupportsLiveActivitiesFrequentUpdates`); local updates from a running app are not budgeted but are coalesced to
  spare the battery (2 s).
- iOS 16.1+ (Dynamic Island on 14 Pro and later; lock screen on every 16.1+ iPhone); the app's minimum is 15.0, so
  everything is `@available(iOS 16.1, *)`, push-to-start 17.2, interactive buttons 17.0.
- The person can turn Live Activities off for Relay in Settings: `ActivityAuthorizationInfo().areActivitiesEnabled`;
  then nothing is requested and the plugin sends nothing.

## Privacy

- The lock screen is seen by anyone holding the phone. What the activity can show: the bot's name, the task title,
  the step in plain words, the site, the hand-over request. Never typed text (Phase 1: secret fields are never
  echoed), never page content.
- Default: everything above on the Dynamic Island (the unlocked phone), and on the lock screen the step text and the
  request marked `.privacySensitive()` (redacted while the phone is locked when the person has "Allow Access When
  Locked" off, as for notification previews; to be checked on a device). A Relay setting «Подробности на заблокированном
  экране» (on/off) for when that is not enough.
- Push payloads carry the same words as the progress post the person already receives in the chat; nothing new
  leaves the server.

## Phases

- **A (iOS, local updates):** the kit, the extension, the controller, the deep link, Info.plist; simulator (the
  simulator shows Live Activities and the Dynamic Island on a 14 Pro+ device type). Scripted checks: the debug remote
  reports the activity's state; screenshots of the lock screen and island (the simulator can lock).
- **B (server push):** registration, the APNs sender, the progress-post hook, push-to-start; Go tests with a fake
  APNs; a real push on a device (the simulator accepts `xcrun simctl push` for a liveactivity payload, for the
  device side).
- **C:** the ▶/⏸ App Intent for background tabs; avatars through the App Group; Android's ongoing notification.

## Open questions for the review

1. One activity per account versus per task (the plan: one, the front task, like the in-app island).
2. Start when the task starts (foreground) versus only when the app goes to the background (ActivityKit forbids
   requesting in the background, so "only in the background" is impossible without push-to-start).
3. The lock-screen privacy default.
4. Whether the done state should end the activity at once when the person has seen the answer in the chat.

## Review and decisions (Fable, high effort, 2026-12-13)

16 findings, 2 blockers; all accepted. Where this section and the draft above differ, this section wins.

1. **(blocker) The app does not run in the background.** Keep-awake is only `isIdleTimerDisabled`; at
   `didEnterBackground` tasks commit to the cloud or are paused with a notification
   (`AgentBrowserSessionOffscreen.swift` ~1513–1613); WebKit suspends the pages; only an audio background tab keeps
   the process. → The activity gets honest modes **paused** («Виталик ждёт, пока вы вернётесь») and **inCloud**
   («☁ Виталик продолжает в облаке»); the app writes the true state inside the existing background task at
   `didEnterBackground`; the elapsed timer runs only while a task really runs (`Text(timerInterval:)` with a
   `pauseTime`).
2. **(blocker) Presence is per user, not per device** (`cloud.go` `cloudPresence`: any websocket, a Mac too). → A
   per-device **driver** flag: the app posts "server drives" at background and "app drives" at foreground
   (`POST /v2/live-activities/<id>/driver`); the server pushes steps only while it drives; needs-you, confirm, done
   and end are pushed regardless (the device ignores older ones, 3).
3. **Ordering.** Every update carries the server event time as `aps.timestamp` (push) and in
   `update(_:alertConfiguration:timestamp:)` (local, 17.2+; on 16.2–17.1 local updates are only made while the app
   drives); never the phone's clock for a server event. `apns-expiration` 0 for steps, ~1 h for transitions.
4. **The source is not `RelayIslandModel`** (it leaves out the watched task, has no step text, start time, done,
   confirm or paused; `updatePresence` returns early without a host). → `RelayActivityModel` in RelayBrowserKit, built
   from all live tasks + the progress feed + background tabs, fed from a hook before those guards; tested on Mojo.
5. **Floor 16.2** (`ActivityContent`, `staleDate`, `request(attributes:content:pushType:)`). The view renders
   `context.isStale` itself; a stale date only while updates are expected (working), not for needs-you / waiting /
   paused.
6. **End and relaunch.** Done: `end(finalContent, dismissalPolicy: .after(now + 15 min))` at once (the app need not
   be alive later). At launch: enumerate `Activity<…>.activities`, adopt the one that matches, end orphans,
   resubscribe to `pushTokenUpdates`.
7. **No push-to-start** (needs an alert, token only while the app runs, unreliable after force-quit). A cloud task
   started while Relay is closed already pushes the bot's chat message.
8. **One alert, not three** for needs-you: while an activity is live, its alert (priority 10 with `alert`) replaces
   the local `relay-agent-*` and "paused" notifications; those stay when `areActivitiesEnabled` is false or the
   request failed. The island's `collapsed` flag suppresses a repeat alert.
9. **Privacy: two tiers in `ContentState`.** "Allow Access When Locked" hides Live Activities entirely (it does not
   redact) and `.privacySensitive()` is unreliable there. Lock-screen default: bot, state, step icon, step count,
   time; no title, site or request. Details (title, step words, request) only in the Dynamic Island / unlocked, or on
   the lock screen when the setting «Подробности на заблокированном экране» is on. Alert title/body generic
   («Виталику нужны вы»). Truncate texts by bytes (Cyrillic = 2 B), total < 4 KB with the attributes.
10. **ContentState JSON**: integer epoch seconds (the system decodes with a default `JSONDecoder`: a `Date` would be
    seconds since 2001); test vectors decoded in Swift. No Go renderer: `relay_progress.current` and `summary` arrive
    rendered.
11. **Budget**: priority 5 is unbudgeted but opportunistic; the device reports `frequentPushesEnabled` to the server.
    Local updates in the foreground are mostly invisible: update on state change and once at resign-active.
12. **Extension `minimum_os_version = "16.2"`**, no shared frameworks, tiny deps.
13. **rules_apple**: the fork hard-codes `-e _NSExtensionMain` (no `provides_main`): copy the hand-written `@main`
    wrapper from `Telegram/WidgetKitWidget/TodayViewController.swift` (~929). **Spike an empty appex first**
    (Telegram's widget has never been embedded here).
14. **`.Widget`**: fine; Telegram's `WidgetExtension` target is replaced (two targets cannot share the id). Owner
    creates the App ID `org.relaychat.Relay.Widget` (no capabilities) and a profile per signing type actually used
    (development, ad-hoc if used, App Store). Team: the device builds read
    `ios-device/build-input/configuration-repository/variables.bzl` (team H8QG3CBM96, bundle org.relaychat.Relay);
    the repo's `build-config/*.json` placeholders are not what ships.
15. **APNs sender**: `voip.go` hard-codes `voip`, priority 10 and a collapse id → parameterise; one sender, not a
    third copy of the team key: the browser plugin asks relay-calls to send (plugin-to-plugin `PluginHTTP`), or a
    shared Go package with the key read once. Register `bundle_id`, `environment`, session per device (as
    `voipDevice`); `/v2/config` says whether the server can push. `xcrun simctl push` does not deliver Live Activity
    payloads: phase B is tested through sandbox APNs with the real key on a device or simulator.
16. **Accounts and the link**: one app-wide activity; the account in `ContentState` and in the link
    (`relay://agent?account=…&task=…`), routed before the server-link parser and after the app lock.

### Revised phases

- **A (iOS, local, simulator):** spike the empty appex (13); `RelayActivityModel` + tests (4, 10); the extension
  (12); the controller (1, 5, 6, 8, 16); the two privacy tiers (9); honest states: working, paused, inCloud,
  needs-you, confirm, done.
- **B (server, cloud tasks):** registration + driver flag (2), the one APNs sender (15), transitions at 10, steps at
  5 with timestamps (3); tested through sandbox APNs.
- **C:** play/pause `AudioPlaybackIntent` for background tabs (app_intents metadata on both bundles), avatars via
  the App Group, Android's ongoing notification.

### Open questions, answered

1. One activity for the app, the front task + «и ещё N».
2. Start at task start in the foreground; the state written at background (1) keeps it honest.
3. Lock screen: the generic tier; details behind the setting.
4. Done after the answer was seen: end `.immediate` when the chat was on screen when the answer came, or when the
   person opens it; else 15 min.

## Phase A as built (branch `relay/live-activity-a`)

- **Spike.** `//Telegram:RelayLiveActivityExtension` (`{telegram_bundle_id}.Widget`, minimum 16.2, no shared
  frameworks; links Foundation, SwiftUI, WidgetKit, ActivityKit) replaces Telegram's `WidgetExtension` and is in the
  app's `extensions`; the `@main` wrapper as in `TodayViewController.swift`. Simulator builds pass
  `--disableProvisioningProfiles`, so `provisioning_profile` selects None and the build needs no profile.
- **Simulator install.** The whole-`.app` copy (`install-browserv2bar-sim.sh`) does not register a *new* extension:
  `Activity.request` throws `unsupportedTarget` until the app has been installed once with `xcrun simctl install`
  (which keeps the data container); later copies keep the registration. `simctl io screenshot` leaves the Dynamic
  Island out: shots of it use AXe's `screenshot`. iOS asks «Allow Live Activities from Relay?» on the lock screen the
  first time, and later «continue to allow?» under the activity.
- **Device builds** need `Widget.mobileprovision` (App ID `org.relaychat.Relay.Widget`, no capabilities) in the
  profiles the device scripts copy; `copy_profiles_from_directory` maps `.Widget` to it and Make.py writes the
  provisioning `BUILD` from the directory, so nothing else changes.
- **Code.** `RelayActivityModel` / `RelayActivityContent` / `RelayActivityLink` (RelayBrowserKit, swift-testing,
  `Resources/activity_vectors.json`); `RelayAgentActivityAttributes` (`submodules/RelayLiveActivityKit`); the
  extension's SwiftUI (`Telegram/RelayLiveActivity`); the session's side (`AgentBrowserSessionActivity.swift`:
  `activityTasks()`, `activityHook`, called first in `updatePresence` and at resign-active, background and active);
  `RelayLiveActivityController` (RelayAgentSessionRelay); `relay://agent` in `MattermostLinks.swift`, routed in
  `openCheckedExternalUrl` before `mattermostOpenLink`, after the passcode lock.
- **The setting** «Подробности на заблокированном экране» has no screen yet (the agent's switches have none): it is
  the DEBUG remote's `activity-details on=1|0` (UserDefaults `relay.liveActivity.lockDetails`).
- **Checks.** `tools/relay-browser-v2-shots.py --only activity`; the debug remote's `activity*` commands
  (RelayAgentBrowserDebug.swift).

## Phase B as built (branch `relay/live-activity-b`)

- **One sender (decision 15).** The browser plugin never reads the APNs key: org.relaychat.calls 0.3.0 parameterises
  its sender (`apnsPush`: push type, priority, expiration, collapse id) and answers `GET /apns/status` and
  `POST /apns/send` to other Relay plugins only (`p.API.PluginHTTP`; `Mattermost-Plugin-ID` on an allowlist, and no
  session, user or client address, which every request from outside has; checked on mmdev: an outside request with
  the header gets 403). The key stays where it is configured (APNsKeyPath / APNsKeyID / APNsTeamID, plugin settings
  or `/opt/relay-calls/plugin-config.json`). Chosen over a shared Go package: one process holds the key and the
  provider token, and the browser plugin needs no settings of its own. An activity's push token is 128 bytes (the
  route takes up to 256; VoIP's 32).
- **The browser plugin 0.17.0** (`liveactivity.go`, `liveactivity_content.go`, `livepush.go`): `POST
  /v2/live-activities`, `POST /v2/live-activities/{device_id}/driver` (app | server, with the content the app just
  showed as the baseline), `DELETE /v2/live-activities/{device_id}?activity_id=`, `GET` (DEBUG, tokens cut). One KV
  record per person (`la:<user>`, a device each, 13 h), an index (`la-users`) the post hook checks in memory first.
  `/v2/config`'s features gain `live_activities`, and `live_activity_push` while the calls plugin can send.
- **What moves the content.** The bot's commands (`createCommand`'s hook: the task to the front unless the person is
  wanted on another; paused while the server drives, `cloud` with the site when the cloud browser holds it; `close`
  and `status` change nothing), `hand_over` (needs you, or confirm with `args.confirm.title`; the same request again
  alerts no more, another request's words go quietly at 5), a hand-over refused because no Relay is online (the
  person's suspended Relay has no WebSocket: the refusal still pushes needs you, which is what brings them back;
  not when the bot's session in that chat is with another person), the hand-over's end, and in the bot's DM with the person (`MessageHasBeenPosted` /
  `Updated`, bot posts only, from the front task's bot or one bound to the person in that chat; the plugin's own notes
  marked `relay_browser_note` and skipped) the `relay_progress`
  post (running: the step's words and count, paused → working while the bot works on; finished: done with its
  summary) and the bot's next plain post (the answer's first line). Writes of the progress post are ordered by its
  `updated` (hooks can come out of order); a post written since the task started counts whatever its `started` (the
  segment's first step, which may precede the task).
- **Pushes.** Steps and other moves at priority 5, expiration 0, only while the server drives, one per 15 s (the
  newest content when the window ends); needs you and confirm at 10 whoever drives (~1 h expiration), the generic
  alert («Виталику нужны вы» / «Откройте Relay») only while the server drives; done at 10 as `event: end` with a
  dismissal 15 min later, sent 3 s after the finished progress post so the answer can come along (while the app
  drives, done is an update: the app ends the activity from its own tasks). Every push's `aps.timestamp` is the
  event's server time, reserved in the store before it leaves (one flush at a time per device, each later than the
  last), also the content's `u`; working content carries a 10 min stale date. Payloads are written without HTML
  escapes and shortened to fit 4 KB. A push waiting in a timer is recorded (`pending`) and sent after a plugin
  restart. Driver changes carry the app's increasing `seq`; an older one arriving late is ignored. 410 / BadDeviceToken / Unregistered / DeviceTokenNotForTopic and a gone
  session drop the registration.
- **Shared vectors.** `submodules/RelayBrowserKit/Tests/RelayBrowserKitTests/Resources/activity_push_vectors.json`
  (byte-identical copy in `infra/relay-browser/server/testdata/`): what the Go tests pushed; Swift decodes them with a
  plain `JSONDecoder`, keeps all 19 keys, renders the lock-screen and island lines, and makes the same alert.
- **The app** (`RelayLiveActivityController`): `pushType: .token` (falls back to none), `pushTokenUpdates` and
  `frequentPushEnablementUpdates` → `POST /v2/live-activities` with the plugin of the activity's account (moved when
  the account changes); driver "server" after the hide's content is written, inside a background task of its own
  (retried while it lasts); a `.stale` activity is still shown (only ended or dismissed tears it down);
  "app" at active, before the app's own update (forced then); DELETE when the activity ends; local updates with
  `update(_:alertConfiguration:timestamp:)` on 17.2+, none while the server drives before 17.2; an activity the server
  ended as done is not restarted for the same task within a minute; environment from `MattermostPushDevice`. DEBUG:
  `activity.push` (token prefix, registration, driver, support, log) and `activity-server` (the plugin's view).
- **Simulator (iOS 27, Apple silicon):** ActivityKit issues a push token and sandbox APNs delivers Live Activity
  pushes with Relay terminated (`tools/relay-browser-v2-shots.py --only activity-push`: needs you with its alert and
  the end show on the island and the lock screen). A **priority-5** push is accepted by APNs but never shown on the
  simulator (not within 66 s, expiration 0 or 1 h; the same content at priority 10 shows within 8 s), so steps are
  unverified there. Untested: a device, production APNs, `frequentPushesEnabled` off, the budget, iOS 16.2–17.1.
