# Relay Agent Browser: parallel tasks

Status (2026-12-03): design for iOS and Android, revised after the critical review (section "Review" at the end). It
builds on `docs/relay-agent-browser.md` (contract v2, the session, Hermes, the browsing context) and
`docs/relay-agent-offscreen.md` (the stage, the chip, the cards, keep-awake). The Android counterparts are
`docs/relay/AGENT-BROWSER.md` and `docs/relay/AGENT-OFFSCREEN.md` in the Android repo, which link here.

The owner asked: "we support multiple webview pages? parallel agents working on a different tasks without conflict".
The answer was no. He said: "yes. it's important."

Today, per account, there is **one agent page** (with its popup stack) and **one serial command queue** shared by every
bot and every task. A second task's `open` takes over the first task's page, and a slow `wait` in one task holds up
every other task.

## What changes for the person

| Before | After |
| --- | --- |
| One chip: "Vitalik · github.com". A second task of the same or another bot drives that same page. | One chip per account still. With one task it is today's chip. With two or more it is a **stack**: the front task's thumbnail and lines, the edges of the others behind it, and a count ("3"). Tapping it opens a **task list** anchored to the chip: one row per task, "Vitalik · flights" over "github.com · Typing in Search…", with its thumbnail and dot. |
| Watching shows the one page. | Tapping a row watches that task. **One page is watched at a time.** The others go on offscreen; a small "2 more" pill stays up while the person watches, so they can switch. |
| Stop, Take over and the request card act on the one page. | Each row has a menu (touch and hold, or its ⋯): Watch, Take over, Stop. The list's footer has "Stop all". A hand-over shows its request card on its own page only; the glow, the front card and the notification name the task that needs the person ("Vitalik · flights needs you"). |
| — | At most **N live pages per account** (N measured below). A new page beyond that closes the oldest idle page; if none is idle, the bot's tool waits for a free slot for up to a minute, then hears `busy`. |

## Terms

- **Task:** one bot's line of work on the person's phone. Its **key** is `(bot user id, task id)`. The task id comes
  from the command (`task`); a command without one belongs to the bot's **default task** (task id `""`): today's
  behaviour, one page per bot.
- **Task page:** the task's agent page and its popups (a stack, as today's `pageStack`, at most 3 deep: a 4th popup
  is refused like a popup blocker and reported in `dialogs`). A task has at most one stack.
- **Task title:** a short label the bot may give (`task_title`, at most 40 characters on one line). The person always
  sees the bot and the **real site**; the title is extra: "Vitalik · flights" over "github.com · …". Without a title
  the first line is "Vitalik" and the site line carries the host.
- A task is **live** while its stack has a page (staged, watched or in transit).
- A live task is **evictable** when all of these hold: no command of it runs or waits in its queue; no question of it
  is up; the person does not have its page (hand-over, Take over); no page of its stack is watched or in transit; and
  its last command ended at least **90 s** ago (the model thinks 10 to 90 s between steps,
  `docs/relay-agent-offscreen.md` "Keeping awake"). Otherwise it is **busy**.

## The protocol (contract v2, additive only; server plugin 0.9.0)

### Bot → plugin

`POST /v2/commands` gains three optional fields beside `action`:

```
{"id", "user_id", "channel_id", "action", "args", "timeout_ms",
 "task": "<1–64 of [A-Za-z0-9._:-]>",   optional; absent or "" = the bot's default task. Invalid: 400 bad_request
 "task_title": "<text>",                optional; the plugin cleans it (control and format characters removed,
                                        whitespace collapsed, cut to 40 characters); the device cleans it again
 "root_id": "<post id>"}                optional; the thread the conversation is in: the plugin's notes for this
                                        command (hand-over ends, eval runs) are posted as replies in that thread
```

Plugin 0.8.4 and older decode with `encoding/json`, which ignores unknown fields (`main.go` `checkCommand`), so a new
bot against an old plugin runs in the bot's default page.

### Plugin → device

The command event carries `task` and `task_title` when set. Nothing else changes.

### Device → plugin

- The ack says what the device supports: `POST /v2/commands/{id}/ack {"device_id", "contract_version": 2,
  "features": ["tasks"]}`. A device sends `tasks` only while it runs a page per task (offscreen on). The plugin keeps
  the list in the command's record.
- **Several devices of one person:** the first ack wins a command. A device acks a command that names a task at once
  if it holds that task's page, or if the command is `open`/`navigate`; otherwise it waits 500 ms first (as
  `app_report` does), so the device that has the page wins the task's later commands.
- The result of every command carries `task` (absent for the default task), for the device's own bookkeeping and the
  smoke's cross-talk checks.
- The result of `close` carries `channel_pages`: how many live pages this bot still has from that channel on the
  device (see "The bot+channel binding").

### Plugin → bot

- Every view of a claimed or finished command carries `client_features`: the claiming device's list (`[]` from a device
  that sent none).
- When a command named a task and the claiming device has no `tasks` feature, the view adds `"task_ignored": true`
  and a `warning`: "the person's Relay app runs every task in one page (an older app, or its offscreen mode is off):
  do not run two browser tasks at once for this person".

### Hand-overs

- The record (`ho:<id>`) gains `task_title` and `root_id`, copied from the command whose result started it;
  `GET /v2/handovers/{id}` returns them. The note names the task when it has a title ("Carol gave the page back
  (flights)") and is posted in `root_id`'s thread when there is one. A hand-over ended before its record existed has
  neither (as today).
- On the device, each person-wait (`RelayAgentBrowserStore.PersonWait`) records its task key, and Done, I can't, Give
  back and Stop end **only that task's** waits. A relaunch still ends all of them `app_lost`.

### The bot+channel binding

A bot drives one person's browser per channel at a time (`bind:<bot>:<channel>`, `handover.go`). Today a successful
`close` unbinds. With tasks, the plugin unbinds on a `close` result only when it has no `channel_pages` (an older
device) or `channel_pages` is 0.

### Results and errors

| Code (existing `error` field) | When | What the bot is told |
| --- | --- | --- |
| `busy` (new) | `open`/`navigate` would make a page while N tasks are live and none is evictable, or while the bot already has its own cap of live pages (N − 1) | "the person's phone is running as many browser tasks as it allows (3); try again in a minute". `retry_after_s` (30) and `tasks_running` (a count). **Never other bots' names, titles or sites.** The task gets no page. |
| `no_browser` (existing) | a command that needs a page, in a task without one | as today. If the task's page was evicted in the last 10 minutes: `task_closed: "evicted"` and `last_url`: "your page for this task was closed to make room for another task; open it again (it was at <url>)". |
| `stopped` (existing) | the person stopped **this task** | as today; the bot's other tasks keep running (see "Stop"). |
| `person_in_control` (existing) | the person has **this task's** page | as today; the bot's other tasks run. |

`status` answers, besides today's fields, `tasks`: **this bot's** tasks on the device, `[{task, title, url, state:
working|idle|person|closed}]`. There is no `watched` state: a bot is never told whether anyone is looking
(`docs/relay-agent-offscreen.md`, "The protocol"). `status` and `close` on a task without a page answer `ok` (as today:
"no browser is open"), with `task_closed` when it was evicted.

`close` closes this task's stack only. `close {all: true}` closes all of this bot's tasks: their running commands end
through their epoch and answer `no_browser` (`task_closed: "closed"`), their queued commands likewise.

### Compatibility

| Bot | Plugin | Device | Behaviour |
| --- | --- | --- | --- |
| old (no `task`) | any | new | the bot's default task: one page per bot. Two old bots no longer share a page. |
| new | 0.8.4 | any | the plugin drops `task`; the device runs the bot's default page; the view has no `client_features`. Hermes says nothing (it cannot tell), and each conversation's commands share the bot's page as today. |
| new | 0.9.0 | old (or offscreen off) | the device ignores `task`: one page as today; the view says `task_ignored`, and Hermes tells the model once. |
| new | 0.9.0 | new | a page per task. |

Rollout: Hermes first (harmless everywhere), then the plugin, then the devices.

## The device (both platforms)

### What stays per account, what becomes per task

Everything the session keeps as one value today and that a command, a page or a person-control touches becomes per
task. The review found these singletons (iOS line numbers at `f3ada8a995`, `AgentBrowserSession.swift`):

| Per task (`AgentTask`) | Per account (the session) |
| --- | --- |
| the queue, the running command, `executing`, `cancelStoppedRun`, `runningOnOwnApp`, `takenOverDuringRun`, its epoch value | the plugin events, claims, dedupe (`seenIds`, `resolvedIds`, `cancelledIds`), delivery, the store of phases |
| the page stack (`browser`, `pageStack`), the executor (its index map is per page), `urlObservation` | the permissions per bot (Allow while any page of the bot lives, Always Allow, site grants) |
| the bot of the task (`activeBot` today: every name on the cover, the bar, the request card, the attention notification, the chip, Stop comes from `task.bot`, never from "the active bot") | the prompt queue: consent cards per bot with waiters, the code sheet queue (one at a time) |
| `handOver`, `handOverMessage`, `handOverIndex`, `handOverCanDecline`, `takenOverSince`, `takeOverId`, `refusedWhilePersonHasPage`, `giveBack`, `personTimer`, `personControlPage` | the presence overlay: one chip, one list, one edge glow (on while **any** task needs the person) |
| the bar and the cover (shown only on the watched page), the request card | the epoch counter (one session-wide counter; each task records the value it runs under) |
| attention (`attentionPending`, `attentionNotified`), the activity line, the thumbnail, the title | the cap, eviction, the background task (held while any task's command runs), lifecycle observers |
| the keep-awake token, `lastCommandEndedAt`, `keepAwakeTimer`, the idle-close timer | `AgentKeepAwake` (already counts holds) |
| the dialogs a page raised (already per page) | the watched page (at most one), the evicted-task memory (key → `last_url`, 10 minutes) |

A task record exists while it has a live page or a queued or running command. Records go away with their last page and
command; only evictions are remembered (10 minutes). Nothing about tasks survives a relaunch except the person-waits,
which end `app_lost` as today.

### The executor's host is the task

`AgentBrowserHost` (`AgentBrowserExecutor.swift`) carries no command or task, and today the session answers every
callback from `runningCommand` and `browser`. Each task owns its `AgentBrowserExecutor` and **is its host**:

- `agentWebView(open:url:)`: the task's top page, or a new staged page for the task (through the cap).
- `agentInterruption()`: the task's own Stop (its epoch moved), its cancel, the person having **its** page.
- `agentCloseBrowser()` (the bot's `close`, a frozen page): closes **this task's** stack only.
- `agentHandOver`, `agentActivity`, `agentApproveEval`, `agentConsole`, `agentPendingHTTPAuth`: this task's page and bot.

### One command per page

Every command takes the **lock of the page it acts on** (one per `AgentPageHost`) for its whole execution. Two tasks
never drive one DOM, even where they share a page:

- a bot's own app (`app_open`, and a task without a page falling back to the bot's app on top): two tasks of one bot
  take turns on it;
- **offscreen off** (the escape hatch): every task's target is the one visible browser, so they take turns there.
  No separate "one queue per account" path is needed, and the person's browser keeps today's behaviour.

### Running concurrently

- A claimed command goes to its task's queue. Each task runs its queue in order, one command at a time, as the whole
  account did. Tasks run **concurrently**: iOS, each task's runner is its own `Task` on the main actor, interleaving
  at every `await`; Android, a runner thread per live task (state stays on the session thread, as today).
- Commands that need no page (`page_text`, `status`, `widget_report`) run beside the queues, as today.
- The plugin's `resolved` and `cancel` events find the command in any task's queue by id.
- `wait` and other long commands hold only their own task (and their page's lock).

### Permission and Stop

- **Allow** (a tap) allows the bot while it has any live page or a command between its Allow and its page (a count per
  bot). The permission and the bot's site grants end when the count reaches 0, never because another task is between
  pages. An **eviction** does not end the permission: an evicted task reopens without asking again within the idle
  close window (5 minutes). The card says so: "…while it has a page open".
- **Stop on one task:** that task's queue and running command answer `stopped`, its hand-over ends `stopped`, its pages
  close (a watched page stays as the person's own browser, as today), its keep-awake goes. The **bot** is then marked
  "ask before any new page": its other running tasks keep going, but any new page (a new task name included) asks the
  person again, even for an always-allowed bot, and its `eval` asks again (`isTrusted` is false while marked). The
  mark is persisted as today's `askNextTime` when that was the bot's last live task; only the person's Allow clears it.
- **Stop all** (the list's footer; Android's notification action): today's Stop for every task and bot.
- **Stop and Forget Permission** stays per bot; in a row's menu it reads "Stop all of Vitalik's tasks and forget".
- **Take over / Give back:** per task. Only that task's commands answer `person_in_control`.
- **Hand-over:** per task, with its request card on its page, its person-wait, its attention.

### Prompts

- **Consent** belongs to the bot: one card, with a list of waiters (commands of any of its tasks). The card names the
  sites waiting ("It wants to open github.com and en.wikipedia.org"). It lives until the last waiter's deadline; a
  waiter's cancel, Stop or deadline removes only that waiter. One answer answers all waiters.
- **Code (eval)**: one code card or sheet at a time; the others queue, each with its own deadline. A deadline or cancel
  ends only its own prompt.
- The iOS overlay gets the one-card-at-a-time queue the Android presence already has. Prompts are keyed by command id
  (today: one `consentCard`/`consentResolve` and one `evalCard`/`evalResolve`/`evalSheet` slot each).
- Stop of a task, an account switch: deny that task's (or every) prompts.

### Which task a command goes to

1. `task` from the event (empty → the default task).
2. A command for a key with no record makes the record (it then has a queued command).
3. `app_open` and commands on the bot's own app (`relayapp://`) run in the task's queue, on the app's page lock.
4. `open`/`navigate` with a URL: the task's page if it has one, else a new page on the stage (through the cap; the cap
   is checked before the consent card and again when the page is made).
5. Any other command: the task's page; none → `no_browser` (with `task_closed` after an eviction). A task never acts
   on another task's page or on the person's own browser.
6. `open` without a URL and no page: at the person's own browser's address, or DuckDuckGo (as today).

### The cap and eviction

- **N** live task pages per account, popups counted with their stack. N comes from the measurements below; the build
  has a constant (`AgentBrowserSession.maxLivePages`, Android `AgentSession.MAX_LIVE_PAGES`) and a DEBUG override.
- **Per bot:** a bot has at most N − 1 live pages when N > 1, so one bot can never take every slot.
- A task that needs a page while N are live (or its bot is at its own cap):
  1. the **oldest evictable** page closes (by its last activity), preferring the requesting bot's own tasks. The
     person's watched page, person-held tasks, tasks with a question up and busy tasks are never evicted;
  2. if none is evictable, the command answers `busy`.
- A person-held task (hand-over, Take over) that nobody watched for 30 minutes ends as if the person closed it
  (`browser_closed`, with its note), so forgotten hand-overs cannot keep the phone full.
- On a memory warning (iOS `didReceiveMemoryWarning`, Android `onTrimMemory` ≥ `RUNNING_LOW`) every evictable page
  closes and N drops by one for 10 minutes.
- The person is told when a page is evicted: the chip shows "Closed Vitalik · flights to make room" for 4 s, and
  VoiceOver announces it.

### The chip and the list

- **One task:** today's chip. **Two or more:** the stack (front card, the others' edges, the count). The front card is
  the task needing the person (the oldest request), else the one working most recently.
- **Tap precedence:** a put-away question first (it comes back); else with one task, watch it; else open the list.
- **The list** is modal while open: a dimming layer under it catches taps outside, which only close the list (they
  never act on what is underneath). Rows: thumbnail, "<bot> · <title>" (or "<bot>"), "<site> · <activity>", the dot
  (blue working, grey idle, accent needs you), the Awake glyph. Row tap: watch. Row menu: Watch, Take over, Stop, and
  for an always-allowed bot "Stop all of <bot>'s tasks and forget". Footer: "Stop all".
- **While watching** a task, the bar and the cover are that task's, and the request card when it is handed over. If
  other tasks are live, a compact pill ("2 more", with the accent dot when one needs the person) sits at the top
  trailing corner under the status bar, clear of the bar and the request card; its tap opens the list. Picking
  another task switches: the watched page goes back to the stage and settles (the unwatch's transit ends, at most
  1.5 s), then the other is pushed. A page in transit counts as watched for eviction.
- A popup opened by the watched page stays with it: "watched task" means any page of its stack.
- **Refusals** (share sheet, clipboard, passkeys, payments) are lifted only while the task is person-held **and**
  watched; putting a person-held page back on the stage restores them.
- **Thumbnails** refresh only for the front card and, while the list is open, its rows.
- **VoiceOver:** the stack's label counts ("3 agent tasks: Vitalik, flights, needs you; Vitalik, github.com, working;
  Other bot, idle. Double-tap to show them."); rows have custom actions (Watch, Take over, Stop); the list is a modal
  container with escape (two-finger Z) closing it; attention and eviction are announced.

### Attention

- The chip glows while **any** task needs the person (the glow is an OR over tasks; ending one task's attention never
  turns it off while another needs the person). The front card is that task: "Needs you: <message>". Several at once:
  the oldest is in front, and the count badge turns the accent colour.
- The haptic and the edge glow fire once per request. The local notification names the task ("Vitalik · flights needs
  you"), its user info carries the account and the task key, and **its tap watches that task** (iOS needs the
  response handler: today the `relayAgent` user info is written and read nowhere). If the task is gone or another
  account is on screen, the tap opens the list.
- The "paused: Relay is in the background" notification lists the tasks ("2 agent tasks paused…").

### Keep-awake and the background

- Each task holds its own token while it works (today's rule, per task: from the first command that acts until 3
  minutes with no command; released at once on its Stop, its hand-over, its Take over, a task-ending error). The
  phone sleeps only when no task holds (`AgentKeepAwake` counts).
- iOS: `beginBackgroundTask` while any task's command runs.
- Android: the foreground service is up while any task holds. Its notification lists the tasks (`InboxStyle`, one line
  per task: "Vitalik · flights — github.com — needs you" / "— working"); its title is "Vitalik needs you" when any task
  does, else "2 agent tasks are browsing". The 10-minute cap and the background-claim rules apply per task (a second
  task or bot claimed while the service is up follows the same rule as the first). Stop in the notification is Stop
  all. Attention notifications have an id per task key, and their `PendingIntent` request code (or data URI) carries
  the task, so each opens its own task.

### The browsing context

- A visit records `{driver, bot, task}`: `driver: bot` with the bot's name and the task's title for every page of a
  task's stack while the bot has it; `driver: person` for the person's own browser, and for a task's page while the
  person has it (hand-over, Take over: today's rule, the trail the person browses is theirs). Visits coalesce only
  when all three match, so tasks never overwrite each other's attribution.
- Bot visits never become the context's `page` or its live browser (`liveScreen`): those are the person's. In
  `recent` they keep their `driver` and `bot`. A bot's task title is included only in posts to **that** bot's DM;
  other bots' entries carry no title.
- What a DM was told (`attached`) is keyed by channel and thread root, so the second thread of a DM gets the context
  too.
- `page_text` reads the person's own browser (`personBrowser()`, not the top `BrowserScreen`, which may be a watched
  task page), or a page of the **asking bot's** own task; never another bot's page. The resign-active snapshot uses
  the same rule.

### DEBUG remotes (both platforms)

`agent-browser do=state` gains `tasks: [{key, bot, task, title, url, live, evictable, idleS, watched, personHas,
attention, queue, running, epoch}]`, `maxLivePages`, `keepAwake.holds`, `evicted`. New verbs: `do=watch task=<key>`,
`do=stop task=<key>`, `do=stop-all`, `do=takeover task=…`, `do=giveback task=…`, `do=done task=…`,
`do=task-list on=1|0`, `do=max-pages n=…`, `do=memory-warning`. A key is `<bot user id>/<task id>` (the default task:
`<bot>/`). Without `task=` the verbs act on the only task, or the front one.

## Measurements (to choose N)

Relay Lab (iOS 27 simulator 58C08412) and emulator-5554 (API 35), 1 to 6 task pages on the stage, each loading a real
heavy page (en.wikipedia.org article, github.com repository page, a news site), idle 30 s, then all scrolling every
2 s. iOS: physical footprint of the app and each WebKit process, CPU idle and active. Android: `dumpsys meminfo` of the
app and the renderer processes, CPU. Simulator and emulator memory says little about a phone; the numbers choose a
safe N and the phone run checks it (with the person's browser, the widget pool and `relay.browse` pages present, and
energy with N pages under keep-awake): "Unverified until a phone run".

(Results and the chosen N: filled in from the runs.)

## Hermes (`relay_browser` 0.12.0)

- Every `client_browser_*` tool (and the `relay_app_*` tools that send commands) sends `task`:
  - **auto:** `"s." + sha256(scope)[:20]`, where scope is `HERMES_SESSION_KEY` (platform, chat and thread: two
    threads, two DMs, two bots never share it). In a **subagent** (`delegate_task`), whose session key is the
    parent's, the scope adds the child's id (the handler's `task_id` kwarg, `sa-…`/`subagent-…`), so parallel
    children get their own pages. Outside a gateway session (CLI): no task (the default page).
  - **explicit:** every tool takes an optional `task`, a short name ("flights"). The id is the auto id plus
    `"." + slug` (the slug at most 24 characters, the id at most 64), so names are per conversation; the name is also
    the title. Once a conversation has used names (in the last 30 minutes), a call **without** `task` there is
    refused with "name the task: flights, hotels", so a forgotten name never clicks an index on another page.
  - `client_browser_open` takes an optional `title` (1–3 words) for the conversation's auto task.
  - `/new` keeps the conversation's page and title (the session key does not change).
- `root_id`: the thread (`HERMES_SESSION_THREAD_ID`), so notes land in the conversation's thread.
- `busy`: the tool **waits inside the call** (every 10 s, up to 60 s, honouring /stop) and retries; only then does it
  return `busy`, and the guidance says to tell the person the phone is busy.
- `task_closed: evicted`: "open the page again at last_url".
- `task_ignored`: one line for the model, once per person: "This person's Relay app runs one browser page for all
  your conversations: do not browse for two conversations or jobs at once."
- Unknown outcomes (`_previous_outcome`) are keyed by `(user, channel, task)`.
- Wakes: the plugin has one wake per bot and channel; Hermes keeps every session waiting on it and tells each.
- The context note says which bot and task drove a page.

## Android

The same design. The places to change are the table in `docs/relay/AGENT-OFFSCREEN.md`, "Single-page assumptions",
and the review's Android points:

| Android place | Change |
| --- | --- |
| `AgentSession.java` `browser`, `activeBot`, `agentHost`, `barShown`, `codeLine`, `drivingPage`, `drivingBot`, `ownedPage`, `personControl` | `AgentTask` per `(bot, task)`; the executor per task, the task its host |
| `queue`, `running`, `executing`, `runNext`, the one blocking runner thread | a queue and a runner thread per live task; state stays on the session thread (the ~40 `onSession` hops stay valid) |
| `handOverId`, `takenOverSince`, `requestCard`, `personHasPage()` | per task; person-waits carry the task |
| `consentPrompt`, `evalPrompt`, `allowedBots` | consent per bot with waiters, code prompts queued; permission per bot with the live-page count |
| `pageDialogs`, `ownedPage`, `drivingPage` | keyed by page |
| `idleCheck`, `offscreenTarget`, `settle` | over the tasks' pages |
| `KeepAwake.java` `runs`, `computeHolds`, background claims per bot of the one run | a `Run` per task; holds = any task working; background claims per task; the notification as above |
| `RelayAgentStage` `root(account)`, `open`, `top`, `inTransit`, `forceVisible` | `Entry.task`; by task key |
| `RelayBrowserHost.agentPage()`, `AgentHost` | `agentPage(taskKey)` |
| `RelayAgentPresence` `AccountState`, `shownCard`, `requestView` | the stack, the list, the "more" pill, cards per bot/command, a request view per task |
| `RelayAgentNotifications` fixed ids and request codes | the service notification stays one (InboxStyle); attention ids and request codes per task key |
| `RelayAgentWatch.pendingAccount` | carries the task key |
| `RelayAgentUi.currentBar`, `RelayAgentAwake.wakeLock`, `RelayAgentService.feed` | unchanged (one watched page; process-wide, fed with the union of the tasks' holds) |

The debug broadcast (`org.relaychat.DEBUG_AGENT`) gets the same verbs as the iOS remote. N pages forced visible with
the screen off are measured on the emulator and marked for the phone run.

## Testing

### Smoke `--tasks` (iOS `tools/relay-agent-browser-smoke.py --tasks`; the Android smoke's `--tasks`)

1. **Two tasks at once, different sites, interleaved.** Task A on the test shop (`127.0.0.1:8893`), task B on a
   second site (`127.0.0.1:8919`). Two threads send interleaved commands. Every result's `url` host and `task` belong
   to its own task; each page's `window.__loadId` is unchanged across the run.
2. **A slow task does not block.** A runs `wait {seconds: 10}`; B's three commands meanwhile each answer within 3 s.
3. **A randomized interleave:** 3 tasks × 30 commands from 3 threads, random order and timing; invariant: every
   result's URL host is its task's site.
4. **The chip lists the tasks:** the stack with the count (screenshot), `do=task-list on=1` (screenshot, accessibility
   labels).
5. **Watching one while another works:** watch A; B runs open/click/type and answers; the "more" pill shows; switching
   to B from the list puts A back without a reload (its `__loadId`).
6. **Per-task Stop:** Stop B during a `wait`: B's `wait` and queued command answer `stopped`; A goes on; B's next
   `open`, and an `open` under a new task name of the same bot, both ask again (the card).
7. **Per-task hand-over, two at once:** A and B both hand over; the front card is the older; watching A shows A's
   request card only; Done on A ends only A's hand-over (`done`, the note names A's title, in its thread); B's
   hand-over is still `active`; Stop on B ends B's only.
8. **Take over one while another runs:** Take over A; A's commands answer `person_in_control`; B's run.
9. **Cap and eviction:** with `do=max-pages n=2`: A busy, B evictable (DEBUG idle override), C opens → B evicted
   (`task_closed: evicted`, `last_url`), A untouched, no new consent card for B's reopen. A and C both busy: D's
   `open` answers `busy` (counts only). Per-bot cap. Then the real N.
10. **Keep-awake counting:** A and B working: holds 2; Stop A: held; B's gap passes: released.
11. **Default task:** two commands without `task` share one page, not A's or B's.
12. **Unknown and closed tasks:** `snapshot` in a never-opened task: `no_browser`; `status`/`close` there: `ok`;
    `close {all:true}` with a queued command in another task: that command answers `no_browser`.
13. **Two bots at once:** the smoke bot and a second bot (a second token, or the Android-only bot) each with a task;
    consent once per bot; neither's `status` lists the other's task; `busy` names no other bot.
14. **Concurrent evals:** two tasks' evals: one code card at a time, each answered separately.
15. **Cancel across tasks:** cancelling B's queued command leaves A's queue.
16. **A popup inside a task** (`relay-browser-popups` test page): it stays in its task's stack; closing the task closes
    both; the other task is untouched.
17. **Relaunch with two tasks:** both running commands answer `app_restarted`; both hand-overs end `app_lost`.
18. **Background and foreground** with two tasks running.
19. **Offscreen off:** two tasks take turns on the visible browser (page lock); `client_features` lacks `tasks`.
20. **Attribution:** `do=context`: A's and B's visits are `driver: bot` with their titles; a page carol opened herself
    (`do=browse`) is `driver: person` and is the context's `page`; `page_text` from the smoke bot never reads the
    second bot's page.
21. **Notification tap** (iOS: Relay in the background, the attention notification for B, open it): B is watched.

Android also: the foreground notification lists both tasks (`dumpsys notification`, a screenshot), and each attention
notification opens its own task.

### Compatibility runs

- The currently installed (old) app build against plugin 0.9.0: the default smoke mode passes, and a command with a
  `task` gets `task_ignored`.
- The new build against plugin 0.8.4 (reinstalled briefly): the default smoke passes (`task` dropped).

### The real-model scenario (iOS `relay-e2e-campaign.py` scenario 18; Android the same against bob)

Carol asks the relaybrowser bot (a real model) in **two threads of her DM at the same moment** (replies under two
existing root posts: in a DM only a reply makes a thread). The answers cannot come from memory: each request names a
local page with a nonce (the smoke's two test sites serve `nonce-a.html` and `nonce-b.html` with a random code word
and a random number generated per run), e.g. "Open http://127.0.0.1:8893/nonce-a.html and tell me the code word" and
"Open http://127.0.0.1:8919/nonce-b.html and tell me the number in the table". Pass: both answers carry the right
nonce; the device's event log shows the two tasks' commands **overlapping** in time (one task's command started while
the other's page was live); no result names the other task's site; no `person_in_control`, `stopped` or `busy`. A
second run uses the owner's style of request on real sites (Wikipedia and GitHub) and is reported as illustration.
The relaybrowser profile posts answers flat in the DM (no thread reply mode), so answers are matched by content, not by
thread.

### Unit and Go tests

- iOS `RelayAgentSessionTests` (`TaskTests`): two tasks' queues run concurrently with a fake host; a long `wait` in
  one does not delay the other; Stop on one leaves the other and marks the bot; eviction picks the oldest evictable,
  prefers the requester's own, respects the per-bot cap, never evicts busy/person-held/watched/questioned tasks, and
  keeps the permission; `busy` when none is evictable; the evicted memory; keep-awake holds count; consent coalesced
  per bot with waiters (a waiter's cancel or deadline does not deny the others); code prompts queued; a hand-over
  refuses only its task; Done on one of two hand-overs ends only its person-wait; the page lock (two tasks on the
  bot's app take turns); the epoch; the default task; `close {all}`; `status` lists only the bot's tasks without
  `watched`.
- Android: the same as JVM tests of `AgentSession`.
- Go: `task`/`task_title`/`root_id` validation and cleaning, the event, `client_features`, `task_ignored`, the
  hand-over's title and thread, the binding kept while `channel_pages` > 0.
- Hermes: the task id from a session key and a subagent, explicit names and the refusal without one, `busy` retried in
  the call, `task_ignored` told once, per-task unknown outcomes, wakes told to every waiting session.

### Everything else still passes

iOS: every `relay-agent-browser-smoke.py` mode, `relay-browser-popups-check.py`, `relay-lab-check.sh`, the unit
tests. Android: its suites.

## Unverified until a phone run

Memory, energy and thermal cost of N live pages on a real iPhone and Android phone; WebContent jetsam with N pages;
N pages forced visible with the Android screen off; the notification tap from the lock screen.

## Review

A critical review (Fable, 2026-12-03) of the first draft found 7 blocking problems, 18 important and 6 minor ones, and
proposed 7 cuts. All were taken into the design above except where noted.

| # | Finding | Change |
| --- | --- | --- |
| 1 | The executor's host could not tell tasks apart; `agentCloseBrowser` would close every page, `agentInterruption` tested the bot | "The executor's host is the task" |
| 2 | Many session singletons were missing from the per-task table (`activeBot` naming everything, per-command flags, timers, the glow) | The table lists them; names come from `task.bot`; the glow is an OR |
| 3 | The permission ended whenever one task was between pages; eviction would re-prompt | A per-bot live-page count; eviction keeps the permission |
| 4 | Per-task Stop was escapable by a new task name, and an always-allowed bot stayed trusted | Stop marks the bot "ask before any new page", persisted as `askNextTime` with its last task |
| 5 | Ending one hand-over ended every person-wait | Person-waits carry the task |
| 6 | One consent slot and one code slot; coalesced waiters would be denied by one deadline | Consent per bot with waiters; code prompts queued; a card queue on iOS |
| 7 | Two queues could still drive one page (the bot's app, offscreen off) | A lock per page; no separate offscreen-off path |
| 8 | 20 s "thinking" eviction would destroy tasks in progress; forgotten hand-overs; one bot evicting all | 90 s; own tasks first; per-bot cap N − 1; 30-minute person-held end |
| 9 | `busy` could not be acted on (Hermes has no wait tool) | Hermes waits inside the call; the device checks the cap before consent |
| 10 | `watched` in `status`, other bots' names in `busy`, other bots' titles in `relay_context` | Removed |
| 11 | `page_text` could read another bot's watched page | `personBrowser()` or the asking bot's own task |
| 12 | Context attribution holes (recent without driver, coalescing, liveScreen, hand-over trail, per-channel `attached`) | "The browsing context" |
| 13 | The title replaced the real site | The site is always shown; titles are cleaned, not refused |
| 14 | One task's `close` unbound the channel; `close {all}` undefined | `channel_pages`; `close {all}` defined |
| 15 | Offscreen-off devices would claim `tasks`; several devices | `tasks` only while offscreen; the page holder acks first |
| 16 | Subagents share the session key | The child's id joins the scope; calls without a name refused once names are used |
| 17 | Wakes per channel, notes at the channel root, app memory per chat | Wakes tell every session; `root_id` for notes. App memory per chat (`current_app`) is unchanged: it concerns the bot's apps, not pages; noted as a follow-up |
| 18 | The real-model scenario could pass from memory, assumed threads, and raced | Nonce pages, replies under two roots, overlap from the event log, content matching |
| 19 | iOS notification taps were never handled | The response handler with account and task |
| 20 | Chip and list underspecified (placement while watching, pass-through taps, precedence, VoiceOver) | "The chip and the list" |
| 21 | Switching raced the unwatch transit; refusals stayed lifted on the stage | Settle first; refusals only while person-held and watched |
| 22 | Android: threads, background claims, notification states, request codes | "Android" |
| 23 | Simulator memory says little; popups uncounted; no memory-warning path | Stack depth 3; memory warnings evict and lower N; phone run listed |
| 24 | Per-task epochs could restart; unlimited page-less records | One session counter; records only with a page or a command |
| 25 | Test gaps | Smoke cases 3, 6–8, 12–21 and the compatibility runs |
| 26–31 | `status`/`close` on a closed task, thumbnails, slug length, popups of a watched page, the forget label, a note without a record | Taken |
| 32 | Cut `GET /v2/clients` and `dev:<user>` | Cut |
| 33 | Cut the task echo, `task` on hand-over end, `tasks` in the event's features | Cut in the plugin. The device still puts `task` in its results (the smoke's cross-talk check reads it). |
| 34 | Cut most `task_closed` reasons and tombstones | Only evictions are remembered |
| 35 | Cut the Go "old shape" test | Cut |
| 36 | Cut the CLI `HERMES_SESSION_ID` fallback | Cut |
| 37 | Cut `title` on `open` | **Kept**: the owner's own example is "Vitalik · flights", and with the site always shown beside it (#13) a title cannot hide where the page is |
