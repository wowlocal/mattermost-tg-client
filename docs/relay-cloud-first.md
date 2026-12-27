# Relay cloud-first agent browser (design delta over relay-cloud-handoff.md)

Owner (2026-12-19), verbatim: «думаю имеет смысл начинать все браузер сессии в облаке дефолтно. сейчас ощутил сильный
нагрев телефона во время browser use через relay. нужно чтобы виталик переносил на relay вебвью состояние сессии с
куками только когда от человека что-то нужно, и забирал ее обратно когда человек завершил необходимое действие. когда
сделаешь хорошенько протестируй механику».

Status: design, **revised after an independent Opus review** (section "Review" at the end: 2 blockers, 11 majors, 4
minors; all decided). Branches: iOS `relay/cloud-first` (from `relay/rc-3` 31281c97be), Android
`relay-cloud-first` (from `relay-rc-3` 645c9e7d5). Versions: server plugin 0.21.0 → **0.22.0**, Hermes `relay_browser`
0.29.0 → **0.30.0**, skill `relay` 0.12.0 → **0.13.0**, the cloud service (no version of its own; its wire gains the
calls below).

`docs/relay-cloud-handoff.md` (phone-first: pages run on the phone and move to the cloud on hide) stays the base. This
file says only what changes. Everything not named here (routes with epochs and CAS, held commands, re-targeting,
the per-site lease, the shadow, the three-way merge, the mailbox, checkpoints and restart give-back, the import filter,
public-address rule, passkey hand-back, Stop) is kept as it is.

Scope line (owner): no fingerprint or TLS impersonation, no anti-detection, no bot-wall evasion. A site that refuses
the cloud runs on the phone.

## What stays in the same tab (plugin 0.27.4)

Starting in the cloud keeps one browser document alive through phone backgrounding and foregrounding.
The first permission prompt and a structured choice can now stay on the phone while the site remains
in that tab. A full hand-over to a native WebView still reloads the URL. The new document, request
headers and browser capabilities can be visible to the site even when the session and form survive.
[The local site check](../tools/relay-cloud-handoff/site_continuity.md) measures these outcomes separately.

- A new task's first `open` can advertise `cloud_consent_start`. After the usual permission prompt the device
  yields the unexecuted command. The service installs the sign-in seed on a blank tab and the original
  command navigates once. Denial and cancellation leave the URL unopened. A temporary grant expires on
  the last close, including when that page existed only in the cloud.
- A `hand_over` with `confirm.kind = "choose"` can ask for a decision on the phone without moving the page.
  The phone shows the agent, site, title, rows and effect. The agent waits for the person's answer.
  Its own withdrawal counts as a decline. A new owner invalidates the question. The only possible user
  input is the one-step decision. Passwords, codes, passkeys, ordinary hand-overs and Bring back keep
  the existing native path.
- The engine preference affects the next start. Requests for an existing site's mailbox, seed and frames
  follow its holder. A second live tab of the same bot on that site starts with the latest live cookie
  jar, including deletions. Each tab keeps its own session storage.

## In one paragraph

With the cloud browser available to the person (on by default now), every new agent task page opens in the cloud. The
phone holds no page for it: the chip, the row and the strip show the task with the cloud glyph, and Watch shows the
cloud's frames while it is on screen. When the agent needs the person (a sign-in, 2FA, a captcha, consent, payment, a
file), it hands over as today: the plugin posts the request in the DM (push), the cloud writes the site's state to the
mailbox and gives the site back, and the phone opens the page with the request card. When the person taps «Готово»
(or the page reaches the agent's `done_url`, or the agent calls take-back), the phone commits the site straight back to
the cloud (no 10 s wait, no hide), the three-way merge carries what changed on the phone, the phone's page closes, and
the agent's next result says the page runs in the cloud and must be read again. «Взять управление» on a cloud task is
the same round trip started by the person.

## What the person sees

- **Settings › Облачный браузер** is on by default. Copy (RU / EN):
  > **Облачный браузер.** Агенты открывают страницы в облачном браузере, а не на телефоне: телефон не греется и не
  > тратит заряд. Страница переходит на телефон, только когда нужны вы (вход, код, подтверждение), и возвращается в
  > облако, когда вы нажмёте «Готово». Ваши входы на этих сайтах копируются в облачный браузер, пока он держит
  > страницу.
  >
  > **Cloud browser.** Agents open pages in a cloud browser instead of on your phone, so the phone stays cool and keeps
  > its charge. A page comes to your phone only when you are needed (a sign-in, a code, a confirmation) and goes back
  > to the cloud when you tap Done. Your sign-ins for those sites are copied to the cloud browser while it holds the
  > page.

  The switch, Engine, "Sites kept on the phone" and the status line are as before. "Turned on by your administrator"
  is shown only for the explicit auto-on list; on-by-default reads "On by default".
- **A task in the cloud:** the chip/strip «Виталик · dns-shop.ru · в облаке» with the cloud glyph. Menu: «Смотреть»,
  «Взять управление», «Оставлять на телефоне», «Стоп».
- **Watch:** read-only frames (1 per second, the cloud's CSS-pixel JPEG at quality 60, no overlapping fetches, nothing
  fetched while Relay is not active or the sheet is gone). Buttons: «Взять управление», «Стоп», «Закрыть».
- **The agent needs you:** a DM from the bot «Виталик просит вас на dns-shop.ru: войдите в аккаунт. Откройте Relay.»
  (English in an English chat). Opening Relay puts the page on the phone with the request card (Telegram-style
  bottom card: the reason, «Готово», «Не могу»).
- **«Готово»:** the card goes; a Telegram toast (UndoOverlay, as the agent-control toasts) «Виталик продолжает в
  облаке»; the page closes on the phone within seconds and the chip shows the cloud glyph again.
- **Fallbacks, in the row's second line:** «облако недоступно · на телефоне» (unreachable or full at start or at
  return), «сайт не работает в облаке · на телефоне» (refused, remembered 24 h for that site), «оставлено на телефоне»
  (the person's Keep on phone).

## The default (finding: who gets it)

- Plugin config, zero value = the new behaviour, so production needs no config edit:
  - `CloudOffByDefault` (bool, default false): when false, a person the allowlist admits has the cloud browser **on**
    until they turn it off (`enabled = adminOn || !CloudOffByDefault` unless `set_by_person`). The auto-on list
    `CloudAutoOnUsers` still works and still shows "Turned on by your administrator".
  - `CloudPhoneFirst` (bool, default false): when false the plugin runs **cloud-first** (below); true restores
    relay-cloud-handoff.md's phone-first model exactly.
- `/v2/config.cloud` gains `cloud_first` and `default_on`; `/v2/cloud/settings` gains `default_on`, `cloud_first`.
- A person who turned the setting off keeps it off.

## Which pages start in the cloud

A command starts its task in the cloud (a **start commit**) when all hold:

1. the person's cloud browser is active and the plugin is cloud-first;
2. the command opens a page (`open`/`navigate` with an http(s) URL) or names a task whose site the plugin knows
   (a later command of a task whose cloud page was closed: reopened at its last URL);
3. the task's page is not on a phone (`cloudtask.OnPhone` false) and the site's route is `phone` (no holder);
4. the site is not kept on the phone, did not refuse the cloud in the last 24 hours (`route.refused_at`), and no
   other task of the person has its page on a phone on that site (`route.phone_tasks`, entries younger than 10 min:
   the lease stays one holder per site);
5. the bot may run there: `allowed_bots` or `continue_tasks` (the phone's consent, mirrored);
6. the person's tier answers `/health`.

If rule 5 fails, the phone gets `cloud_first: true` and asks the person. A fresh open uses the consent flow above
when supported. Older combinations open on the phone and return the page to the cloud. If rule 6 fails the command goes to the phone with
`cloud_fallback: "cloud_unavailable"` in its event (the row note). Not 4 (kept, refused, or another task's page on
the phone): the phone, as today, with the matching `cloud_fallback` code.

The person's own browser pages, widget pages, `relay.browse`/`relay.fetch`, `relayapp://` bot apps and `cloudPhoneOnly`
actions never start in the cloud (unchanged).

**The start commit** (plugin `startCommit`, beside `awayCommit`): the route goes `phone → committed` with
`cloud_first: true`, `reason: "start"`, `device: ""`, `hide_at = now − 10 s` (the service's 10 s rule is for hides, not
starts), the task as its only route task (with the bot's stored eval grant, as the away commit), and
`/v1/committed {…, need: true, cloud_first: true, seed_wait_ms}`. The command is held and forwarded when the route
reaches `cloud` (unchanged machinery). `seed_wait_ms` is 2500 when a device of the person is present
(`cloudPresence`), else 0.

**Initial state from the phone.** A device receiving a committed `cloud_first` route with `seed: true` sends the site's
cookies from the agent pages' store to `POST {service}/v1/seed/{site}`. The ticketed request contains
`{epoch, cookies, applied_gen, deviceProfile?}`. A foreground phone can obtain the usual presentation settings
from an empty WebView without touching the task URL. Android limits this read to 650 ms. iOS starts the read
in parallel with the cookies and ticket, allowing it up to 1.8 seconds from the start of the seed operation.
Clients reuse the result for at most 60 seconds. A slow or older client can still send just the cookies.

The first seed for an epoch supplies the browser language preferences, timezone, screen size, scale and Relay
browser user agent. The service validates these settings before creating the first context. A phone page's actual
CSS viewport takes precedence on subsequent transfers. A late or absent seed can reuse the same person's recent
settings on that site for up to 15 minutes. An active tab's encrypted checkpoint also carries its display settings
with their original expiry. The service removes the checkpoint after a successful recovery. The persistent site
jar and phone mailbox omit the display settings. An offline start can still use the cloud jar. The native
browser keeps its own engine, page history, security indicators and HTTP stack. Returning a real page to WebView
creates a document. Storage bootstrap documents are replaced during navigation so that Back does not visit them.

For a new Standard tab, the worker can restore localStorage, IndexedDB and Cache Storage in a temporary
document in the same browser context. The first navigation still belongs to the original open command.
The saved origin must belong to this user and agent, match the exact scheme, host and port, and retain
the same site cookies. Records with no provenance or incomplete data cannot populate a new tab. Drafts,
history and sessionStorage stay with the original tab. A failed navigation leaves login status unknown.
On a held site, sibling tabs of the same agent use the latest observed shared storage for that exact
origin. Closing an older tab must not restore the account another tab signed out of. If the accounts
diverge, the worker discards the obsolete draft and tab storage to avoid applying them to a new login.

**The jar rule (rotation safety).** The service's jar records the generation of the give-back that wrote it.
The phone keeps the generation of the last mailbox it applied for each site (`applied_gen`).
- A phone that applied the latest nonzero generation supplies the current cookies. An empty set can mean
  logout. A changed set invalidates the previous origin data, including on a later worker restart.
- `applied_gen < jar.gen` (the phone never applied the last give-back): the jar wins; the phone fills only
  keys the jar lacks unless they were deleted. A rotated refresh token keeps its newer value.

## While the agent works in the cloud

- The phone holds no WKWebView/WebView for the task, runs no page script and takes no snapshots. Frames are fetched
  only by Watch while it is on screen and Relay is active. The remote task record (relay-cloud-handoff.md, finding 6)
  is the task.
- **No lazy return.** `CloudFence.returnAction` for a `cloud_first` route: `committed` and `moving` → `.stay` (never
  un-fenced by the phone while active: before, an away commit of a present phone was un-fenced at once); `cloud` →
  `.stay`, except a task's `handover` (`.bringBack(.handover)`, kept for safety: the service gives such a site back
  itself). The 180 s idle bring-back is off for cloud-first routes.
- **Idle in the cloud.** A cloud-first site with no command for 300 s (the phone's own idle close) is closed by the
  service: each page's state is exported, the pages are marked `ended`, and the site is given back with reason
  `idle_end`. The plugin keeps `pending_takeback` but empties the route's tasks, so the phone writes the cookies and
  storage into its store **without opening a page** (`applyWithoutPage`, existing). The task's next command starts it
  in the cloud again at its last URL (start commit, rule 2).
- **Agent control.** Стоп: `/v2/cloud/stop` (unchanged). The busy check and the toasts count remote tasks as before.
  «Взять управление» on a remote task: Bring back (`reason: person`), then the restored page opens in **Take over**
  (the person has the page; the bot's commands are refused `person_in_control`); «Вернуть»/«Готово» returns it.

## Hand-over to the person (agent-initiated)

Unchanged in the plugin and the service up to the give-back: `hand_over {reason}` in the cloud answers `ok` with
`handover_id`; the plugin stores the hand-over, sets it on the route's task and posts the DM (now localized by the
conversation's language, from the command's `lang`); the service writes the mailbox and gives the site back with
reason `handover`; the route goes `phone` with `pending_takeback` and the task's hand-over; the first device to see it
while active takes the site back with the card (existing).

New:
- `hand_over` gains an optional `done_url` (a URL prefix, or a `*` glob, of the page the person should end on). The
  device watches the page's main-frame URL during that hand-over; on a match it ends the hand-over `done` with
  `auto: "done_url"` and returns the page. The bot's watcher text then says the page reached that address. (The agent
  "detects completion itself" this way: it cannot read the page while the person has it.)
- **Pending:** while the task's hand-over is active and its page is not on any device yet (the route is `phone` with
  `pending_takeback` and the task's `handover`), the task's commands are answered at once
  `needs_person` with `handover_id`, `handover_pending: true` and "the person has not opened your request yet; a
  message comes in this chat when they are done". They are never published, never held, and never trigger
  `cloudMissedAck`'s away commit (that would pull the page back to the cloud under the person). Hermes says: end your
  turn, the watcher tells you. No hot loop: the watcher is the only poller (20 s long polls), and its own limit
  (`HAND_OVER_WATCH_S`) ends with "they did not finish".

## Return to the cloud (the take-back)

With browser plugin 0.27.5, «Продолжить в облаке» means the person keeps control until the worker
verifies this task in the cloud. The same rule applies to an agent request, a voluntary Take Over and an
agreed completion URL. Stop and a local-only site keep their usual behavior.

1. The phone retains its original WebView and the person wait while it blocks new requests and sends the
   final changes. A successful previous sync alone cannot confirm the last edit.
2. The device sends POST /v2/cloud/commit with immediate, require_cloud and return_wait. The server
   protects that wait before checking worker health or removing the moving pages from the phone report.
   All of the site's offered tasks must have consent. A different device cannot settle this wait.
3. The worker reopens the page in Linux WebKit. It checks the device snapshot and sign-in signals.
   When a late account menu is the only missing sign, it checks the same document again. It never submits
   the login form a second time. A new WebView creates a new document and observable engine differences.
4. Only a cloud route with the matching wait and task confirms the return. The client closes its local
   copy after verification. A successful return clears the site's recent refusal. When an answer is
   missing, the device waits for a valid routes response before releasing its local fence.
5. On rejection the person keeps the page. Retry sends the current state again. «Разрешить здесь»
   permits the agent to resume on this device for that task. Leaving the question open keeps the agent
   paused, including when a device stops reporting its pages. A declined action stays declined.
6. Initial opens, permission setup, ordinary background moves and older clients retain their original
   routing behavior. A cloud-first start that never reaches a worker releases its reservation.
   The plugin can repeat a missed delivery of an unclaimed website command at 2 and 5 seconds with
   the same ID and unchanged expiry. A device must still win the original claim before acting.

**`take_back` (the agent):** `POST /v2/cloud/takeback {user_id, channel_id, task}` (the bot). The plugin publishes
`cloud_take_back {bot, task}` to the person's devices and waits up to 20 s for the task's route to leave `phone`. The
device that has the task's page ends its hand-over or Take over (`done`, `auto: "agent"`, toast «Виталик забрал
страницу в облако») and returns it. Answer: `{ok, runs_on, state}`; `runs_on: "phone"` with `error: "not_moved"`
when no device moved it (Relay closed: the page stays until the person ends the hand-over, or the hide commit moves it).

## Acceptance flows (rc-4, added by the rc-4 QA coordinator 2026-12-21)

rc-4 ships with the plugin's `CloudPhoneFirst=true` (phone-first, relay-cloud-handoff.md), so these flows are not live
for people in rc-4; they are declared so the cloud-first scenarios have a spec to prove and the gate can say what is
not proven. The standard invariants apply (create adds exactly one; close removes exactly that one; cancel/back
changes nothing; survives a relaunch).

**CF-F1.** the bot starts a new task on a site while the person's cloud browser is on (cloud-first plugin) → the strip
and the task's row show it «в облаке» with the cloud glyph; tapping the strip opens Watch (view only) with «Взять
управление», «Стоп», «Закрыть» → still true: the phone holds no page of the task; «Закрыть» changes nothing (the task
keeps running in the cloud, one task, one row). Scenario `cloud-first/start-in-cloud`.

**CF-F2.** the agent hands the page over (`hand_over`, a sign-in) → the page comes to the phone with the request card
(the reason, «Готово», «Не могу»); the person taps «Готово» → the card goes, the toast «… продолжает в облаке» shows,
the page closes on the phone → still true: the bot's next command runs in the cloud (`runs_on: cloud`) with the
person's note; the phone holds no page of the task; exactly one hand-over ended. Scenario
`cloud-first/handover-done-returns`.

**CF-F3.** the person taps «Взять управление» on a task in the cloud → the page opens on the phone in Take over (the
bot's commands are refused `person_in_control`); «Продолжить» → the page goes back to the cloud → still true: only that
task moved; its next command runs in the cloud; the strip shows the cloud glyph again. Scenario
`cloud-first/take-over-cloud-task`.

## Edge cases

| Case | What happens |
| --- | --- |
| Cloud unreachable at start | Phone, `cloud_fallback: cloud_unavailable`, row note. The next new task tries the cloud again. |
| Cloud full at start (`cloud_full`) | The takeover fails; held commands are published to the phone with the note. |
| Person ignores the hand-over | Commands answer `needs_person` + `handover_pending` at once; the watcher ends after `HAND_OVER_WATCH_S` with "they did not finish"; the hand-over record lives a day. |
| Phone backgrounded mid-hand-over | The page is the person's: not committable, stays (as today). Coming back, «Готово» returns it. |
| Phone killed mid-hand-over | Relaunch ends the hand-over `app_lost` (existing). The plugin clears the task's `OnPhone` on `app_lost`/`browser_closed` for a cloud-first person, so the next command starts in the cloud from the jar (the seed adds the phone's cookies). |
| Person navigates elsewhere during the hand-over | The return commits the site the page is on now (the page's URL decides, existing); a page on a non-http URL or a `relayapp://` page is not returned. |
| Two tasks on one site | One holder per site: a task starts in the cloud only when no other task's page is on a phone on that site; returning commits every live task of the site together (existing `commitBySite`). |
| Token rotation (Keycloak, no reuse) | The return's final delta comes before the commit (existing order); the take-back merge; the jar rule at the next start. Tested phone → cloud → phone → cloud. |
| Passkey / WebAuthn | In the cloud: `needs_person` with a passkey hand-over (existing); the page goes to the phone; after «Готово» it returns. |
| Downloads / uploads | The cloud cannot reach the person's files: the agent hands over for an upload ("choose the file"); a download the person needs is a hand-over too. Skill text says so. |
| Mattermost WebSocket drops | `hello` refreshes the routes (existing); a missed `cloud_take_back` is not replayed: take_back answers `not_moved` and the agent may ask the person to tap «Готово». |
| A cloud page stops answering | The command answers `page_frozen` and the page is closed, with its processes. Its state after the last command is kept for that task (`Hold.lost`), never mixed with another bot's. Only an `open` or `navigate` brings the page back, with that bot's cookies and storage, so it stays signed in (except where its storage could not be read in full: the page then starts signed out, and the kept login still goes back to the phone); other commands answer `page_frozen` again. A return or a Stop waits at most 15 s for a stuck page, then uses the kept state. Silent looped videos play once in the cloud: every loop is a seek, and WPE's media engine can deadlock on one. |
| Cloud service restart | The plugin returns checkpointed state to the phone (`cloud_restarted`). Only a pending hand-over reopens a page there. Otherwise the next command reopens the task in the cloud. A matching task can restore its draft for up to 15 minutes on the very next commit, provided the exact URL and site cookies match. A fresh open, redirect, different task or changed login skips the draft. |
| Agent step running at «Готово» | During a hand-over the bot's commands are refused, so none runs; after Take over a command that ran on is interrupted (existing `taken_over`). The return takes the queue (released in the commit, re-targeted to the cloud) and gives a running one the commit's grace (existing). |

## Wire additions (all additive)

- A command with `cloud_only` ignores `refused_at` after one minute: it has no phone to fall back to, and the person
  asked again. A login screen in the cloud is `login_required`, never `refused`, so it leaves no memory. A close of a
  task with no page anywhere answers `no_browser` and starts nothing. A page opened while the person's cloud browser
  was off keeps its site in the task record, so `take_back` finds it after they turn it on.
- Route: `cloud_first` (bool), `refused_at` (ms), `phone_tasks` (`[{bot, task, at}]`), `seed` (bool, committed only).
- `POST /v2/cloud/commit`: `immediate` (bool); task `note` (string, ≤ 500).
- Command event: `cloud_first` (bool), `cloud_fallback` (string).
- `POST /v2/cloud/takeback` (bot) → WS `cloud_take_back {bot, task}`.
- `GET /v2/handovers/{id}`: `runs_on` once ended (`cloud` when the task's route is held).
- `POST /v2/handovers/{id}/end`: `auto` (`done_url` | `agent`).
- `hand_over` args: `done_url`.
- Service: `/v1/committed` `cloud_first`, `seed_wait_ms`; `POST /v1/seed/{site}` (ticket); give-back reason
  `idle_end`; the jar keeps `epoch`; the mailbox already has it.

## Hermes and the skill

- `relay_browser` 0.30.0: `where` for `runs_on: cloud` says "This page runs in the person's cloud browser (the
  default; their phone stays cool)"; `needs_person` + `handover_pending` guidance; `cloud_restarted` and
  `cloud_full` guidance for cloud-first ("your next command reopens the page in the cloud" / "it runs on their phone
  now"); `client_browser_hand_over` gains `done_url` and says it is how to say "I need the person" (one-line reason);
  new tool `client_browser_take_back {task?}`; the hand-over watcher's text says where the page runs after the end.
- Skill `relay` 0.13.0: "Pages open in the person's cloud browser by default. Hand over only when you need the person
  (sign-in, code, captcha, consent, payment, a file), with a one-line reason and, when you know it, `done_url`. After
  they finish the page returns to the cloud by itself; read it again. Use take_back if you see they are done but the
  page is still with them." `skill_guard check` passes.

## Tests

- Go (plugin, on Mojo): settings default and the two switches; start commit (each of rules 1–6, the fallbacks and
  their event codes); seed flag; immediate commit; failed cloud-first takeover publishes; refused memory; phone_tasks
  lease; hand-over pending refusal and no missed-ack away commit; `app_lost` clears OnPhone; take_back event and
  wait; idle_end empties tasks; handover `runs_on`; the randomized never-twice/never-lost test with start and return
  commits added.
- Python (service): seed merge under the jar rule, seed wait, start takeover with no shadow, idle_end, jar epoch.
- Hermes: the new guidance, `take_back`, `done_url` passthrough, the watcher text; `skill_guard check`.
- Swift (`RelayCloudHandoff`, host): returnAction for cloud-first routes, the jar/applied-epoch bookkeeping, the
  done_url matcher. Android JVM: the same.
- Integrated (iOS first, then Android; simulators on Mojo; mmdev user dave; the dev bot): each round trip is cloud →
  hand-over → «Готово» → cloud continues, then the agent acts as the signed-in user. Beds: Gitea, WordPress (cookie
  login), Keycloak OIDC with rotation, Juice Shop (localStorage), the Firebase emulator (IndexedDB), a multi-step
  form; a handful of public sites (functional only); the edge cases above.
- **Heat proxy:** the same agent task phone-run vs cloud-run on the simulator, the app process's CPU time and
  Instruments' energy (or `top` samples) over the run.
- `qa.py` scenarios for the main flows; bugs under `CLOUD-`.

## Open questions for the owner

None blocking. Decided here (say if you want otherwise): cloud-first is the plugin default without a config edit;
«Не могу» also returns the page to the cloud; an idle cloud page closes after 5 min and reopens in the cloud on the
next command; the hand-over's site state moves to the phone when the agent asks (not when the person opens the
request), so the cloud holds no page while waiting.

## Review (fresh Opus subagent, 2026-12-19) and decisions

Where a decision changes a section above, this table wins.

| # | Finding (severity) | Decision |
| --- | --- | --- |
| 1 | A failed cloud-first takeover publishes to the phone; no ack → `cloudMissedAck` away-commits → fails again: an endless loop (blocker) | **Accepted.** A command published as a fallback carries `Fallback` (stored): `cloudMissedAck` never away-commits it, and its deadline is not restarted again. `refused_at` and a 60 s `full_at` back-off are checked by start commits and `cloudMissedAck`. |
| 2 | `OnPhone` set by every route → phone change, never cleared: tasks never get back to the cloud (blocker) | **Accepted.** The phone **reports its pages** (below) and the report is the truth for cloud-first: a task is on a phone only while a device lists its page. `OnPhone` stays for phone-first. A phone `no_browser`/`task_closed` result clears it too. |
| 3 | A pending take-back (`phone` + `pending_takeback`) is overwritten by another task's start, away or missed-ack commit (major) | **Accepted.** A pending take-back that carries a hand-over keeps the site the phone's: other tasks' starts fall back to the phone (`site_on_phone`), and away / missed-ack commits skip it. A state-only one (idle_end, restart) may be committed over: the jar is newer than the mailbox, and the next give-back writes a newer mailbox. |
| 4 | The pending refusal is too narrow: the window before the give-back, the person in another app after adoption, expiry, Stop (major) | **Accepted.** Keyed on the task's **active hand-over record** (`hotask:<person>:<bot>:<task>`, written with `ho:`), whatever the route: every command of the task but `close`, `status` and `take_back` is answered at once (`person_in_control` once a device has the page, else `needs_person` + `handover_pending`), never published, never missed-acked. Stop and close end the hand-over (`stopped` / `browser_closed`). `take_back` on a hand-over no device took yet ends it (`done`, `auto: agent`) and starts the task in the cloud again from the jar. |
| 5 | `useHere`, `waitForSite`, the plugin's `unfence` and old builds still un-fence start commits (major) | **Accepted.** `POST /v2/cloud/unfence` refuses `cloud_first` routes committed by `start`, `return` or `away`; the phone's lease treats a committed cloud-first route as the cloud's; old builds are gated by #10. |
| 6 | The service's own 180 s idle give-back reopens pages on the phone; released commands reach a phone with no page (major) | **Accepted.** Cloud-first holds have no 180 s give-back; `idle_end` after **15 min** without a command (idle in the cloud costs the phone nothing). A held command whose cloud-first route comes back to the phone while its task has no phone page starts the task in the cloud again instead of being published. |
| 7 | Two holders: 10-min phone_tasks age out under a long hand-over, the person's own open tab, `phoneTaskOf`, «Use here» never returns (major) | **Accepted, with one trade-off.** The phone reports `pages` (its task pages with their sites) and `visible_sites` (sites of the person's own browser page on screen) on every change (`PUT /v2/cloud/allowed-bots`, also in each commit); a report stands 2 h or until replaced. A start is refused (`site_on_phone`) while another reported page or a visible own page is on the site. Background own tabs do not block (heat first; the lease still gates their loads). «Use here» on a cloud-first site brings the agent's page back in Take over (the agent waits); «Вернуть» returns it. |
| 8 | The return commit: no-answer may have committed; committability says "you have the page"; no 10 s cushion for the final delta; `runNext` (major) | **Accepted.** The return keeps the page fenced and the hand-over open on no answer until the routes resolve (`unresolvedCommits`); it bypasses the person-held verdict (it runs after the local end, before the plugin end); it waits up to 3 s for the final delta's `synced`; while returning `runNext` does nothing and queued commands go as `released`. The hand-over is ended once the commit is answered (committed or refused); a later takeover failure publishes the held commands to the phone (#1), where the page is un-fenced. |
| 9 | Multi-device: start routes give back to `device ""` so every device restores; consent is last-writer; every device seeds (major) | **Accepted in part.** Devices **adopt before they restore** a give-back that names no device (`POST /v2/cloud/adopted`, CAS), and only the winner restores; the service takes the first seed per epoch. Consent stays the last device's (unchanged, phone-first had it): stated as a limit. |
| 10 | Default-on reaches builds without cloud-first (major) | **Accepted.** Start commits happen only for a person one of whose devices reported `cloud_first` in the last 2 h (the report of #7 carries `features`). Older builds get the phone-first hand-off they know. |
| 11 | Cookies of another registrable domain (IdP, PayPal, 3-D Secure) are dropped at hand-over (major) | **Accepted.** The give-back and the return carry the route's site **plus the main frame's current site** (`extra_sites`); the service's export and the phones' import filter accept both. |
| 12 | The start takeover loads the URL, then the held `open` loads it again (one-time links) (major) | **Accepted.** For a task in the committed body's `fresh` list the service opens `about:blank`, sets the cookies and lets the command navigate. |
| 13 | Seed and jar: shadow provenance, epoch not monotonic, storage-only sign-ins (major) | **Accepted.** The jar and the mailbox carry `gen` (the service's ms clock at the give-back), and the phone keeps the `gen` it applied; the seed merges under that rule into a shadow marked `seeded`. Storage-only sign-ins the person made in their own browser are **not** seeded (limit: such a site's first cloud task lands signed out and hands over). |
| 14 | Consent: hold and push a consent event instead of running the first command on the phone (minor) | **Noted, not taken now**: it needs new consent UI on both platforms. The first command of a bot the person never allowed runs on the phone, then the page returns. Limit. |
| 15 | Committed cloud-first tasks are invisible in the chip and the consent list (minor) | **Accepted.** Committed `cloud_first` routes count as remote tasks ("в облаке", moving glyph) and in `continue_tasks`. |
| 16 | `take_back` during the person's own Take over; `done_url` matching (minor) | **Accepted.** `take_back` during a Take over the person started answers `person_in_control`. `done_url` matches only a finished main-frame navigation after the restore, and a bare `*` is refused. |
| 17 | `seed_wait_ms` on Mattermost status; socket fence on a hand-over page; `cloudReachable` latency (minor) | **Accepted.** The seed wait is given when a device reported in the last 2 h and `/v2/presence` is fresh; a person-held page is never socket-fenced. `cloudReachable` stays (cached 15 s). |

## Review 2 (independent review of the full diff, 2026-12-19) and fixes

| # | Finding | Fix |
|---|---|---|
| 1 | A page being restored for the person was on no report: a held command restarted the task in the cloud under them | Plugin: the route keeps `arriving` (tasks, time) when a hand-over/Bring back gives the site back or a device adopts it; `pageOnPhone` counts it for 60 s unless a report 15 s later leaves it out. Devices report restoring pages from the restore's start |
| 2 | Deferred hand-over ends lived only in memory during the return | They stay in the store (marked ending) until their end is sent; a relaunch ends them `app_lost` |
| 3 | iOS return without a background task | `CloudReturnBackgroundTask` around the return |
| 4 | A return with no answer was treated as failed | Third outcome: the hand-over stays open and the page fenced until the routes settle the commit |
| 5 | A return could commit a site while another task's page there is the person's | `shouldReturn` refuses it |
| 6 | Android: a failed takeover after a landed return left the page fenced with the old card | Android fix (not remembered as away; un-fenced in place) |
| 7 | The applied jar generation was noted before (or regardless of) the write | Noted only after a write without failures |
| 8 | The restart give-back wrote no `gen` and left the jar stale | It stamps `gen` and writes the jar from the checkpoint |
| 9 | A seed before the service heard of the commit was lost | The service keeps a seed of a later epoch until the commit; devices retry for ~2.4 s and mark a seed sent only when taken |
| 10 | Hermes registered no watch for `needs_person` + `handover_pending` | It does |
| 11 | take_back and commands during the return window got the wrong answers | A route the return committed after the hand-over began holds them (take_back answers `runs_on: cloud`); `handover_ended` with its own guidance |
| 12 | `cloud_full` guidance assumed the phone | With `runs_on: cloud`: retry in about a minute |
| 13 | «Взять управление» on a second task of a site | Waits for the site's running Bring back |
| 14 | `restartInCloud` skipped the start checks | It runs `cloudStartRefusal` |
| 15 | The pending refusal hit old builds | Only for a person with a cloud-first device |
| 16 | `done_url` too loose | Plugin and devices refuse wildcard hosts; a prefix ends at a boundary; the hand-over's own page never ends it |
| 17 | Old jars without `gen` let the phone win | The jar's time stands for its generation |
| 18 | `extra_sites` could name a public suffix | The service exports only cookies of the main frame's host; devices drop suffix sites |
| 19 | `idle_end` could race a command acked just before | Re-checked under the hold's lock |
| 20 | The watcher reported the agent's own take_back as the person's end | No injection when `auto: agent` |
| 21 | `cloud_fallback` never reached the bot; row notes stuck | Copied into the phone-run result; row notes clear when the page is back in the cloud and name the refusal |
| 22 | The hand-over index delete was read-then-delete | Compare-and-delete |
| 23 | Confirm hand-overs never returned the page | They return after the answer (iOS; Android has none) |

Edge case not fixed by design: a take_back while the phone with the page is asleep now ends the request and restarts the task in the cloud from its last state (the phone closes its copy when it wakes).

## Before rc-4 (coordinator's list, 2026-12-19)

- **CLOU-001** (oauth-silent 401 after the return): not a tier limit (Reliable failed the same way). The phone uploads the
  cookies of the page's hosts in play (an identity provider the main frame went through), but the service's shadow kept
  only the site's, so the cloud's silent re-auth reached the IdP without its session (`/cb` login_required). The service
  now carries cookies of the hosts in play outside the site (never a bare TLD; the phone's filter already refuses public
  suffixes) into the shadow, the takeover's import, the export and the jar. Lab truth after the fix: the cloud's
  `/api/me` 401 → IdP → `/cb` 302 → 200. The runner also skipped the cases' `goto`/`wait` steps; it now runs them.
- **CLOU-002** (back-new-login probe "no answer"): the skipped `goto` (the runner read the old document). Passes.
- **CLOU-003**: chips and third-party-iframe are refused on Reliable as on Standard (the phone's signed-in signature
  comes from a third-party iframe's cookie, which the import filter never carries); service-worker does not sign in on
  the phone's agent page (both tiers). None is routed to Reliable under Automatic: the per-site refusal memory keeps such
  a site on the phone.
- **CLOU-004**: the agent sheets register their button area with `RelayBottomChrome`; the otter keeps above them.
- **CLOU-006**: see the Android branch.
