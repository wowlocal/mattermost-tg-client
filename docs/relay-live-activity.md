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
