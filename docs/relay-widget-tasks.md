# Widget tasks: a button in an app that sends an agent to do a job in the browser

Owner's request (2026-12-05): "make coffee beans purchase is tricky. if we do it via browser then purchase button may need
to spawn an agent that would start in a web browser and using preconfigured url and clear predefined instructions do the
purchase. check if we have that kind of capability in widgets if not then add".

Versions: server plugin 0.14.0, Hermes plugin `relay_browser` 0.22.0, skill `relay` 0.5.0 (merged into `relay/newera`:
0.15.0, 0.23.0, 0.7.0). Branches: iOS
`relay/widget-tasks` (from `relay/agent-browser` 4f71851add), Android `relay-widget-tasks` (from `relay-agent-browser`
16e7f0f86). Everything is additive: a new route family, a new app-call kind, new JS functions, a new tool.

## What existed (the capability check)

| Need | Before | Gap |
| --- | --- | --- |
| A widget reaches its bot | `relay.agent.tell(event, data)`: fire-and-forget, batched (2.5 s), injected as one fenced turn into the app's chat session (the DM's current session) | No id to follow, no state, no result path, no cancel. The turn runs in the DM's shared session, mixed with whatever the person talks about there. |
| The bot drives the browser | `client_browser_*`, a page per conversation (task id from the session key), hand-over with the request card, Take over, Stop | Nothing ties a browser job to the widget that asked for it. |
| A result lands in the app | `relay.agent.call/ask(…, {into})` writes a tool's or a completion's value into app data | Only for one tool call or one completion, within 60–600 s; not for a multi-step agent job that waits on the person. |
| A topic per job | Bot topics: a DM thread is a topic and its own Hermes session | A plugin cannot open a new session: Hermes injects only into a session that already holds a person's message ("a plugin can continue a chat, not open one"). |
| Purchase confirmation | Skill guidance: hand over payment | Nothing per app, nothing the person can see or set. |

So the reading in the brief is right: `tell` can wake the bot, but there is no "run this browser job with these
instructions and report back to the widget" primitive. This adds it.

## The model

An **app task** is one run of a job an app defines: a start URL, instructions, success criteria, parameters and a
confirm policy. The widget starts it; the plugin keeps its record; the bot runs it as its own conversation in a new
topic of the bot's DM; the bot reports state and the result; the result is written into the app's data.

```
widget ──relay.agent.task({…})──▶ Relay ──POST /v2/app-tasks──▶ plugin
   plugin: record atask:<id>; topic root (bot) "🛒 Buying coffee beans" + card; title; the person's start post (reply)
   Mattermost ──posted──▶ Hermes adapter: a reply in a thread → that thread's session (one topic = one session)
   Hermes (relay_browser): the start post is a task → the turn gets the task brief; status → running
   bot: client_browser_* (its own page, titled), relay_task_update(progress…), hand-over at the pay step
   plugin: needs_you … running … done {result} → app data[into], the card edited, long-pollers woken
widget ◀──relay.agent.task.onUpdate / app data (relay:data)── Relay
```

### Why the topic starts with the person's post

Hermes admits a plugin's turn only into a session that already holds a person's message, so the worker cannot start a
new topic session by injection. The plugin therefore creates two posts:

1. the **topic root**, as the bot: the task card (title, start page, what it will do, how payment is handled, a status
   line the plugin edits as the task moves). It has `props.relay_task = {id, app_id, state}`.
2. the **start post**, as the person, a reply in that thread: "▶︎ Buy beans — from my app Coffee ☕" followed by the
   brief (start page, steps, done when, details, payment rule), `props.relay_task_start = {id}`.

The person tapped the button, so the start post is theirs in substance: it says exactly what they asked the agent to
do, in their topic, visible and quotable. Hermes's Mattermost adapter files a reply under its thread's session in any
reply mode, so the task runs in its own session even for a bot that answers flat (the dev bot); a bot in thread mode
also answers in the topic. On Relay, a bot's top-level post with replies is a topic (bot topics), titled by the plugin.

A plugin can create posts as any user (`CreatePost` with the person's id); Mattermost delivers them over the WebSocket
as any post, and the adapter skips only typed posts and the bot's own.

## The page API

```
relay.agent.task(spec)                    → {id, state, confirm, root_id, title, …}     starts a task
relay.agent.task.status(id, {since, wait}) → the task's view (wait ≤ 20 s for a version after since)
relay.agent.task.list()                   → this app's tasks, newest first (at most 20)
relay.agent.task.cancel(id)               → the view (state cancelled)
relay.agent.task.open(id)                 → opens the task's topic in Relay (true), false if it cannot
relay.agent.task.onUpdate(id, fn)          → unsubscribe(); fn(view) on every change (long-poll in the page)
relay.agent.task.onDone(id, fn)            → unsubscribe(); fn(view) once, at done / failed / cancelled
relay.agent.task.policy()                 → {auto_confirm: true|false|null}   the person's choice for this app
```

`spec`:

| Field | | |
| --- | --- | --- |
| `title` | required, ≤ 60 | the topic's title and the card's heading: "🛒 Buying coffee beans" |
| `url` | required | http(s) start page |
| `instructions` | required, ≤ 4000 | the clear predefined steps |
| `success` | required, ≤ 1000 | how to judge completion and what to extract ("an order confirmation page with an order number; return order_id, total, delivery_date") |
| `data` | optional JSON, ≤ 4 KB | parameters: product, quantity, address hints |
| `confirm` | `before_payment` (default) or `none` | the purchase policy (below) |
| `into` | optional data key | on done, `{…result, task_id, done_at}` is written to the app's data under it |
| `status_key` | optional data key | on every change, `{id, state, progress, updated_at}` is written there (relevance rules can read a running task) |
| `name` | optional, ≤ 40 | the job's stable name in the app ("buy-beans"; default: the title as a slug) |
| `once` | optional bool, default true | a running task with the same `name` is returned instead of starting another (a compare-and-set lock on the name) |
| `result_keys` | optional, ≤ 12 data keys | what `done`'s result must hold (`order_id`, `total`, …); `done` without them is refused |

A task starts only after a tap: the bridge sends `navigator.userActivation` (`isActive || hasBeenActive`, so an
`await` between the tap and the call is fine) and a page nobody tapped gets `needs_tap`; a widget never buys on load.

Errors throw `RelayAgentError` with `code`: `needs_tap`, `agent_unavailable` (no worker of the bot polls), `confirm_declined` (the
person kept "ask before paying" when the app asked for `none`: the task does not start; the app can start it again
with `before_payment`), `unsupported` (the server plugin is older), `bad_args`, `rate_limited`, `network`, `snapshot`
(a snapshot page never starts or cancels a task; `status`, `list`, `policy` work there).

The view: `{id, name, title, state, progress, confirm, confirm_requested, root_id, channel_id, bot_user_id, url,
result?, error?, handover?, asked? (the hand-over's request while needs_you), page_task?, into_written?, created_at,
updated_at, ended_at?, version, steps: [{at, text}]}`. States: `queued` (posted, the bot has not begun),
`running`, `needs_you` (a hand-over is up: the person is needed on the page), `done`, `failed`, `cancelled`.

`onUpdate` is a loop in the page: `status(id, {since: version, wait: 20})` while the task runs and a listener is
registered; it stops at a terminal state and when the page goes away (WebKit / WebView abort the request). The final
result also arrives as app data (`relay:data`), so a pooled widget that was not alive at the end still shows it.
`open(id)`: while the task needs the person and its page is known, Relay shows that page (the request card on it);
otherwise the topic.

## Lifecycle events (for the relevance engine)

Aligned with the relevance design (`~/prototypes/relay-relevance/design.md`, "Agent tasks as events"; the navigation
workstream builds the engine and reads these). Every task has a stable `name` (the kind of job: `buy-beans`; default
the title as a slug) and may name an `into` data key for its result. The plugin appends each lifecycle step to the
**app's event log** (`appevents:<app>`, append-only, the design's record `{id, t, type, props, device}`, a ring of
500 within 90 days, `device: "server"`) and tells the person's devices `app_changed kind=events`:

| Event | When | Props |
| --- | --- | --- |
| `<name>.started` | the task starts (queued), or runs again after it needed the person (Done, an answer in the topic) | `{task_id, title, stale_after: 900000}` |
| `<name>.progress` | a heartbeat while the bot works (its commands or progress lines), at most every 5 minutes | `{task_id, title, progress}` |
| `<name>.needs_you` | a hand-over or Take over in its topic, or the bot ended a turn waiting on an answer | `{task_id, title, what}` |
| `<name>.done` | the bot reported done | `{task_id, title, …result}` (the result is also in `data[into]`) |
| `<name>.failed` | the bot reported failed, the person stopped the agent while it worked, or the liveness rule | `{task_id, title, error}` |
| `<name>.cancelled` | the person cancelled it, or stopped the agent while the page was handed to them (server plugin 0.23.1) | `{task_id, title}` |

Each event's id is `<task id>:<record version>` (`<task id>:p:<ms>` for progress; a repeat is never appended twice),
every event gets the log's next `seq`, and the same lifecycle event is never appended twice in a row for one task.
`GET /v2/app-tasks/events?app_id=&after=<seq>` (the person or the app's bot) returns the log oldest first; read by
`seq`, not time (a late offline event carries an older time). `task("buy-beans").state` in the engine is the latest of
these (`started` reads as `running`; `progress` keeps it running). Server events may carry props larger than the 256 B
cap on device and bot posts (a `done` carries the result).

**One log, one liveness.** The navigation workstream's event log is a superset of this one (same key `appevents:<app>`,
same record plus `widget`, the same 500-event / 90-day ring, dedupe by id, `GET/POST /v1/apps/{id}/events?after=`):
at the new-era merge (`relay/newera`) the `appEvent` / `appendAppEvent` copies and `handleAppEvents` gave way to it
(`/v2/app-tasks/events` now serves relevance.go's reader by `after=<seq>`; `since` is gone) and `recordTaskEvent` is
unchanged. Staleness:
the plugin fails a running task after 15 minutes without a command or update from its bot (`<name>.failed`, "The agent
stopped reporting"), queued after 2 minutes, needs_you after a day; the engine's own rule (30 minutes without a
`<name>.*` event) therefore never fires first for a live task, since a working bot emits `progress` every 5 minutes at
most and a silent one is failed at 15; `stale_after` (ms) on `started` says so to the engine.

## The confirm policy

- `before_payment` (default): the agent does everything up to the step that commits money (Pay, Place order, Buy now,
  Confirm purchase), does not tap it, and hands the page over with the button ringed and a message ("Check the order
  and tap Pay; I'll take it from there"). The task shows `needs_you`; the existing glow, chip, notification and request
  card show on the phone. The person taps Pay on the page, then Done; the agent reads the confirmation and finishes.
- `none` (fully automatic) only when **both**: the app asks for it in the spec (the app's author, the bot, set it so)
  **and** the person enabled automatic purchases for that app. The plugin keeps the person's choice per app
  (`taskpolicy:<app>`; only the person writes it).
  - First `none` start with no choice stored: the plugin answers 409 `confirm_needed`; Relay asks natively, once per
    app: "Let Coffee ☕ buy without asking? Coffee's tasks will pay at the last step without stopping for you. You can
    turn this off in the app's menu." **Allow Automatic Purchases** / **Ask Before Paying**. The answer is stored on
    the server, and the start is sent again with it.
  - Stored "ask": a `none` start runs as `before_payment` (the view says `confirm: before_payment,
    confirm_requested: none`), so the app works either way.
  - Visible: the app's menu (the icon's and the app screen's ⋯) shows **Automatic Purchases** with a check once the
    app has asked; the card in the topic says "Payment: I stop before paying and hand you the page" or "Payment:
    automatic (you allowed it for Coffee ☕)"; the widget gets `confirm` in every view.
- The plugin, not the app, decides the effective policy and puts it in the brief; Hermes enforces it in the guidance
  and in `relay_task_update` (a `none` task never needs the person for payment; a `before_payment` task reaching
  `done` without having been `needs_you` is accepted, since a shop may have no pay step, e.g. a saved card with a
  confirm page the person already saw: the result's `note` should say so).

## The server plugin (0.14.0, `infra/relay-browser/server/apptasks.go`)

```
device POST /v2/app-tasks {id, app_id, title, url, instructions, success, data?, confirm?, into?, status_key?, name?, once?}
         200 view    (same id again: the same task, "duplicate": true; once + a running task of that name: it, "existing": true)
         409 {error: confirm_needed}    503 {error: agent_unavailable}    429 {error: rate_limited}
device GET  /v2/app-tasks/{id}?since=<version>&wait=20      the view, at once if version > since, else after a change or wait
device GET  /v2/app-tasks?app_id=                           this app's tasks (newest first, 20)
device POST /v2/app-tasks/{id}/cancel                       → cancelled (a terminal task: unchanged); the bot is told
device GET  /v2/app-tasks/policy?app_id=  /  PUT {app_id, auto_confirm: true|false}     the person's choice
device GET  /v2/app-tasks/events?app_id=&after=<seq>       the app's event log (the person or the app's bot) → {app, app_id, seq, events, reset}
bot    GET  /v2/app-tasks?root_id=<post>                    the task whose topic this is (the bot of its app only)
bot    GET  /v2/app-tasks/{id}                              the view plus the brief
bot    POST /v2/app-tasks/{id}/update {state?, progress?, result?, error?, handover_id?}
plugin → WS custom_org.relaychat.browser_app_task {id, app_id, state, version}   to the person (devices may refresh)
```

- Record `atask:<id>` (CAS like app calls), kept 7 days after its end; index `ataskidx:<app>` (newest 20), root map
  `ataskroot:<root post>` → id. `version` grows on every change; waiters wake through the plugin's per-id channel and
  re-read every second (as app calls do).
- Start: the app must be the actor's; the bot's worker must be polling (`agent_unavailable` otherwise: a post the
  gateway never sees would leave a dead topic); 10 starts per app and minute. The plugin creates the root (as the bot),
  stores the title (topics store, broadcast as today), then the start post (as the person). A failed start post deletes
  the root.
- **Automatic states (from the bot's own commands; no Hermes state needed).** Every command a bot sends carries the
  conversation's `root_id`; when that root is a task's topic (`ataskroot:`), the plugin: moves `queued → running` on
  the first command and records the task's page id (`page_task`, for `open`); names the site as progress on `open` /
  `navigate` ("On shop.example"); keeps the hand_over's message (`asked`). A hand-over stored from a result in that
  topic makes it `needs_you` (the request as progress); its end makes it `running` again ("You gave the page back"),
  or `failed` when the person stopped the agent (`cancelled` in their name when they stopped it while the page was
  theirs, e.g. at the payment step: server plugin 0.23.1, vitalik review 2026-12-21). A task whose title and steps are
  Russian has its card, start message and outcome notes in Russian. A command from an **ended** task's topic is refused (409
  `task_ended`; `close`, `status`, `page_text` pass), so a cancel holds even when the bot forgot it.
- **Liveness (settled when read, as app calls are):** `queued` for 2 minutes → `failed` ("The agent did not start"),
  `running` with no command or update for 15 minutes → `failed` ("The agent stopped reporting"), `needs_you` for a
  day → `failed`. A stuck task never holds its name (and the button) for long.
- Update (the app's bot only): transitions `queued → running → needs_you ⇄ running → done | failed`; `cancelled` and
  the terminal states accept nothing (409 `task_ended`, which the tool tells the model). `progress` ≤ 200 characters
  (the last 20 kept as `steps`); `result` a JSON object ≤ 16 KB, holding every `result_keys`; on `done` with `into` it
  is written to the app's data (the same path as `PUT /v1/apps/{id}/data/{key}`, so `relay:data` reaches the app's
  pages and widgets) before the record says done. `status_key` is written on **state** changes only (a data write
  reloads widgets that read data without a listener, so progress lines never write it). The root's card is edited on
  every state change (at most once per 2 s for progress-only updates); `done` and `failed` also post one line in the
  topic as the bot ("✅ Done: order_id A-1042 · …"), so a bot that answers flat still leaves the outcome in the topic.
  A `before_payment` task that finished without ever needing the person says so on its card.
- Cancel (the person): the record ends `cancelled`, the card says so, a one-line note "Carol cancelled the task" is
  posted in the topic as the bot, and an app call of the new kind `task_cancel` (no worker needed, kept 24 h, like a
  tell) tells the bot's worker.
- `features` in `/v2/config` gains `app_tasks`.

## Hermes (`relay_browser` 0.22.0, `app_tasks.py`)

- **Which session is a task.** A session whose thread (`HERMES_SESSION_THREAD_ID`) is a task's root:
  `GET /v2/app-tasks?root_id=`. A thread that is no task is remembered for the process (every thread session of the
  bot asks once); a task is read again on each turn's hooks (within 3 s the cached view), so a cancel is seen at once.
- **The brief** (`pre_llm_call`): on the session's first turn a fenced `<relay_task>` block (id, title, start page,
  steps, done when, result keys, details, the payment rule) and the rules (drive the person's browser with
  `client_browser_*`, follow the steps, report with `relay_task_update`, hand over at the pay step or pay); on later
  turns one state line (or "this task has ended: do not use the browser"). The steps are also the person's start post
  in the topic. In a task topic the browsing-context note and the thread backfill are skipped (the DM's last page is
  another conversation's; the topic's posts are the card and the start message).
- **Turn ends** (`post_llm_call`): a turn that ends with the task still `running` (the bot asked something in the
  chat, or stopped without reporting) marks it `needs_you` ("Waiting for your answer in the topic"); the next turn
  that starts while no hand-over is up marks it `running` ("Back on it"). So the widget always says when the person
  is needed.
- **Tool `relay_task_update(state?, progress?, result?, error?)`** (toolset `relay_browser`): only in a task session
  (`not_in_task` otherwise). `done` needs `result` (with the `result_keys`); `failed` needs `error` (one sentence the
  person reads). Hand-overs need no call: the plugin sets `needs_you` itself.
- **The page** of a task session is its own (the task id comes from the session key, as for every conversation) and
  titled with the task's title unless the model names one.
- **Cancel.** The worker claims `task_cancel` calls: it closes the task's page on the phone (a `close` command for its
  `page_task` in the topic) and injects one line into the task's session ("[relay_task] The person cancelled this app
  task. Stop…"). Any later browser command from that topic is refused by the plugin (`task_ended`).
- Older server plugin (no `app_tasks` feature): the tool answers `unsupported`; nothing else changes.

## Relay (iOS and Android)

- The bridge: `relay.agent.task(…)` and its functions (above), in `RelayAppPage.bridgeScript` (iOS) and
  `app-bridge.js` (Android); the ops go through `/__relay/agent` (`task`, `task_status`, `task_list`, `task_cancel`,
  `task_open`, `task_policy`) to `RelayAppAgent` / `AgentCalls`, which forward them to the plugin with the account's
  session. A snapshot page may run `task_status`, `task_list`, `task_policy` only.
- `confirm_needed`: the native question (above), then the start again with the answer; the decline answers
  `confirm_declined`.
- `task_open`: Relay opens the bot's DM at the task's topic (iOS `mattermostOpenThread` with the root's local id; the
  DM itself when the root is not stored yet; Android the same through its thread opener).
- The app's menu (tile and app screen): **Automatic Purchases** (on/off) once the app has a stored choice.
- Nothing else: the hand-over card, the chip, the glow and the notification are the agent browser's own, on the task's
  page (its title is the task's).

## Skill guidance (`relay` 0.5.0, §3 "Task buttons")

How a bot builds a "buy" widget: keep the job's config (URL, instructions, success, data, confirm) in the app's data
(`relay_app_data_put`, key `task.<name>`) and show it in the app (a Settings section the person can read and edit);
the widget's button reads the config and calls `relay.agent.task({...config, data, into, status_key})`; the widget
shows the state from `onUpdate` (running with the last progress line, needs you, done with the result, failed with
the error), and a tap on a running task calls `relay.agent.task.open(id)`. Instructions are numbered, concrete steps
with the shop's own words; success names the page and the fields to extract; `confirm: before_payment` unless the
person asked for automatic purchases. The relevance engine (navigation bundle) can hide the buy widget from the result
(`into`) or the state (`status_key`).

## Testing

- Go: `apptasks_test.go` (start, duplicate, once, agent offline, confirm needed / stored / downgraded, posts created,
  updates and transitions, into and status_key written, long-poll by version, cancel → task_cancel call, root lookup,
  policy only by the person, other users refused).
- Python: `tests/test_app_tasks.py` (task lookup by thread, the brief, the tool's checks, hand-over → needs_you, the
  watcher's end → running, cancel → refusal + close + injection).
- The fake shop `tools/relay-fake-shop/shop.py` (Bean & Co.) on 127.0.0.1:8931: product pages, a cart, sign-in
  (carol@example.com / beans123), checkout, a pay step ("Pay €28.80"), a confirmation with an order number (A-1042…);
  orders in `/api/orders` and a JSONL log; no real money. The emulator reaches it through `adb reverse tcp:8931
  tcp:8931`.
- The Coffee app `tools/relay-widget-tasks-demo/coffee` (relay.json, an interactive widget with "Buy beans", its
  state, Open / Cancel; an app page with the last order, recent purchases and the editable task config).
- On devices (iOS simulator 50C89706 as carol, Android emulator-5554 as bob, mmdev, the relaybrowser dev bot): the
  widget's button → the task starts → the agent browses → stops before payment → the hand-over → the person pays → the
  order number lands in the app's data → the widget updates; and the `confirm: none` path.

## Review (Fable 5.2, 2026-12-05) and what changed

Fable read the design against the code (no run): the two-post start works in both reply modes (the adapter drops only
the bot's own and typed posts; a reply's `root_id` keys the thread's session; the start post is a committed human
turn, so later injections into that session are admitted; the plugin already posts as a person for widget taps; an
own reply never teaches Relay's thread follow "flat"; a bot root with a reply is promoted to a topic). Adopted:

- **States on the server, not in Hermes memory**: running on the first command, needs_you / running from the
  hand-over records, failed on Stop (cancelled when the page was the person's, 0.23.1), the page id from the commands; Hermes keeps the brief, one tool and the turn-end
  rule. A reload or a restart of Hermes loses nothing.
- **Liveness**: queued 2 min, running 15 min without a word, needs_you 1 day → failed; settled when read.
- **Cancel holds without Hermes**: commands from an ended task's topic are refused by the plugin.
- **Flat bots**: done / failed post their outcome line in the topic (the dev bot answers flat, outside the topic).
- **No browsing note and no thread backfill** in a task topic.
- **Lookup cost**: a thread that is no task is asked once per process; a task is re-read each turn.
- **A tap is required** to start (`needs_tap`); the name defaults to the title and is locked by compare-and-set.
- **`status_key` on state changes only**; progress travels through the long poll.
- **`needs_you` opens the page**, not the topic (`page_task`).
- **`result_keys`**; the card says when a `before_payment` task finished without a payment stop (the policy is
  guidance for the model plus the person's own tap on the page; the plugin cannot see a pay button).
- **Brief on the first turn**, one state line after.

Not adopted (for now): one standing topic per (app, name) or deleting ended task topics (each purchase keeps its
topic, which is its receipt; the person can hide topics in Relay); a WebSocket-driven `onUpdate` (the long poll is
one request per task per page while it runs, rare enough; the `app_task` event is published for a later native
listener); whether the bot's root post badges the DM (to be seen on the device run).

## Device runs (2026-12-05)

mmdev with the combined dev plugin (0.14.1-dev: navigation + apps-layout + this branch), the relaybrowser dev bot on
this branch's Hermes plugin (merged with apps-layout), the real model, the fake shop on :8931. iOS simulator 50C89706
(carol, debug build of this branch), Android emulator-5554 (bob, debug APK of `relay-widget-tasks`). GIFs and screenshots:
`http://michaels-mac-mini.tail32baae.ts.net:8954/` (`~/prototypes/relay-widget-tasks`).

| Run | Result |
| --- | --- |
| iOS before_payment | Buy beans → queued → running ("On 127.0.0.1:8931", the bot's progress lines) → needs_you with the request → Open shows the task's page with the hand-over card (Pay ringed) → Pay + Done → running → done, `last_order` = A-1045 (total, delivery date), widget "Ordered", outcome line in the topic. ~1 min of agent time. |
| iOS confirm: none | The native question once → Allow Automatic Purchases (stored on the server) → the agent paid itself → A-1046; the app menu shows Automatic Purchases ✓. |
| Android before_payment | The same → A-1043. |
| Android confirm: none | The same → A-1044; the menu shows "Automatic Purchases: On". |
| Cancel (Android) | Widget Cancel → cancelled; the worker closed the page and told the session; the topic says "Bob cancelled the task". |
| Failure (both) | A browser permission left unanswered: the open timed out twice; the bot reported failed with the reason; the widget showed Failed and its text; Topic opened the thread. |

Found on the device and fixed: the widget showed the old hand-over request while the bot waited for an answer in the
topic (`asked` now only while a hand-over is up, a8be932bac; the demo widget prefers it only then). Open: once on
Android the first purchase question answered nothing (the start ended `confirm_declined`, "nobody could be asked")
when Buy beans was tapped seconds after the app's config changed; the second tap asked and worked. Not reproduced
since. The dev bot answers flat, so its own messages land outside the topic (the plugin's outcome line is in it); a
bot in thread mode answers in the topic.
