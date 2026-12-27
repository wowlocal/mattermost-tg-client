# Agent progress: the current step in plain words, expandable to the whole history (plan, 2026-12-08)

Status: **plan, draft 2** (after the Fable design review: "Review and decisions" at the end; where the two differ, that section wins). Branches: iOS `relay/agent-progress` (worktree
`~/Developer/relay-calls-integration/ios-progress`, from `54f9680e39`), Android `relay-agent-progress` (worktree
`~/Developer/relay-android-wt/progress`, from `bf7cdd074`). Versions: Hermes plugin 0.25.1 → **0.25.2**, skill 0.9.1 →
**0.9.2**; the server plugin (0.16.6) is not touched.

## Current mobile presentation

Relay renders the existing progress post as a compact, expandable timeline. The header shows the run state,
step count and duration. Expand it to see elapsed timestamps, step names and optional secondary detail.
Failure markers remain visible in text as well as color. The change is local to Relay progress messages.
Ordinary quotes, existing visibility preferences and the server payload keep their previous behavior.

## The ask

Owner: "we want to show current reasoning/tool step that is human readable without technical background. only current
step, without full log. and we want to be able to expand it to all reasoning/tool history if we want. just like in
popular llm apps." Later: "A collapsible block in Relay is a good idea, with the summary «✓ 14 шагов · 2 мин»." That
collapsed summary is the default after the answer; removing the steps is a setting, not the default.

## Today

- Hermes (`display.tool_progress: all`, grouping `accumulate`) keeps one editable post per turn segment and appends a
  line per tool start: `🌐 client_browser_open...`, `🧪 client_browser_eval: "const hits = [...document.query..."`,
  `🧾 relay_task_update... (×2)`. Code: `gateway/run_turn_progress.py` (Hermes `3e33ec2a9d`):
  - `GatewayTurnProgressMixin.progress_callback` :200 receives every agent event (`tool.started` with the tool's
    args and preview, `tool.completed` with `duration`, `is_error`, `result`; `reasoning.available` with up to 500
    characters of reasoning, from `agent/turn_response_intake.py:165`), and queues the rendered line.
  - `send_progress_messages` :941 drains the queue; a new post goes out through `_send_progress_text` :704
    (`adapter.send`), later lines through `_edit_progress_message` :668 (`adapter.edit_message`), at most every
    1.5 s. A content bubble (an interim assistant message) resets the bubble: the next tool starts a new post
    (`_reset_progress_bubble` :808); text over ~3,900 characters rolls into a further post (:758).
  - The sender task is cancelled in the turn's `finally` (`gateway/run_turn.py:2142` →
    `_run_agent_cleanup_turn_tasks` :1807, which awaits it), *before* the final answer is delivered.
- Mattermost adapter (`plugins/platforms/mattermost/adapter.py`, with an uncommitted local change we must not touch):
  `send` → `_post_message` → `_api("POST", "posts", payload)`; `edit_message` → `_api("PUT", "posts/<id>/patch",
  {"message", "props": {"disable_mentions": true}})`. Every request goes through `MattermostAdapter._api(method, path,
  payload)` :153.
- The heartbeat: `GatewayRunner._run_agent_notify_long_running` (`gateway/run_turn.py:1967`) posts and edits
  "⏳ Working — N min — iteration X/150, <tool>" every 180 s, gated by
  `GatewayShutdownMixin._should_emit_long_running_notification` (`gateway/run_shutdown.py:1183`) before each send.
- Relay classifies the progress post only by its text, for thread follow and "working" state
  (`AgentProgressText.kind`: iOS `MattermostSyncCore/Agents/AgentProgressText.swift:93`, Android
  `relay-mattermost/.../agents/AgentProgressText.java`), and otherwise shows it as is.
- `relay_task_update` (plugin `app_tasks.py`) works only in an app task's topic (`not_in_task` elsewhere).

## Design

### 1. The data: `props.relay_progress` on the progress post

```json
{
  "v": 1,
  "id": "3f2a…",                  // the turn (all its posts share it)
  "seg": 1,                        // which post of the turn (a reset or overflow starts the next)
  "state": "running",              // running | done | failed | stopped
  "lang": "ru",                    // the language the person wrote in (ru | en)
  "after": "collapse",             // the bot's default for after the answer: collapse | remove
  "started": 1765212000000,        // ms; this post's first step
  "finished": 1765212131000,       // ms, once the turn ended
  "summary": "✓ 14 шагов · 2 мин", // once finished, in lang
  "current": {"icon": "👆", "text": "Нажимаю «В корзину»"},
  "steps": [
    {"icon": "🌐", "text": "Открываю dns-shop.ru", "detail": "client_browser_open: dns-shop.ru/search?q=…",
     "kind": "tool", "t": 0.4, "dur": 3.1},
    {"icon": "💬", "text": "Ищу iPhone 18 Pro в каталоге DNS", "kind": "note", "t": 5.0},
    {"icon": "👀", "text": "Смотрю на страницу", "detail": "client_browser_snapshot", "kind": "tool", "quiet": true,
     "t": 6.2, "dur": 1.0, "err": true}
  ],
  "reasoning": [{"t": 4.8, "text": "The search results list…"}],  // only when the bot sends it
  "dropped": 12                    // steps cut from the front (more than 120)
}
```

- `message` (what stock Mattermost apps and older Relay builds show) is a plain-language fallback: while running the
  last six non-quiet steps (`…` first when more), the last one ending in `…`; once finished only the summary line.
- One post carries its own segment's steps. The summary counts tool steps (`kind: tool`), not narration.
- Limits: 120 steps per turn (oldest dropped, `dropped` counts them), 24 reasoning entries of at most 600 characters,
  step text 90, detail 140.

### 2. Interception in Hermes, without editing Hermes

A new module `relay_browser/progress.py`, registered from `register()`. Same mechanism as `topic_sessions.py`: at
plugin load, wrappers replace these attributes on the classes, and a registry in `sys.modules["_relay_browser_
progress_state_v1"]` (frozen layout: `lock`, `entries`, `originals`, `api` ContextVar, `classes`) serves every profile
of the multiplexed gateway; each plugin copy adds an entry for its profile on load and removes it on unload; the last
one out restores the originals. Wrapped:

| Attribute | Why |
| --- | --- |
| `TurnRunner.progress_callback` (`run_turn_progress.py:200`) | feed the turn's step list: `tool.started` (name, args, preview), `tool.completed` (duration, error, result: page labels), `reasoning.available` |
| `TurnRunner._send_progress_text` (:704) | set the `api` ContextVar for the duration of the call: the adapter's `POST posts` gets `props.relay_progress` + the fallback `message`; record the new post id; a new post closes the previous one (one more patch: segment done) |
| `TurnRunner._edit_progress_message` (:668) | same for `PUT posts/<id>/patch` |
| `TurnRunner.send_progress_messages` (:941) | after it returns (the turn ended): state `done` / `failed` / `stopped` (from `ctx.result_holder[0]`), `finished`, `summary`; one last patch, scheduled as its own task so the final answer is not delayed |
| `GatewayRunner._should_emit_long_running_notification` (`run_shutdown.py:1183`) | the heartbeat fold: `False` while this session's turn has a progress post up |
| `MattermostAdapter._api` (:153, wrapped on first use, on `type(adapter)`) | applies the active override (ContextVar set) to the one request; a pass-through otherwise |

- The wrappers are tiny and frozen: they find the entry that claims the turn (`entry.claims(runner)`: the turn's
  delivery adapter is Mattermost and belongs to the entry's profile, via `topic_sessions.adapter_profile`; cached on
  the `TurnContext`), call it with the original function, and fall back to the original on any exception. Other
  profiles (Vitalik's when the dev bot loads 0.25.2) pass straight through.
- Turn state lives on the `TurnContext` (`ctx._relay_progress_turn`, a plain dataclass), the session's language and
  the last page's labels in the entry (bounded LRU).
- Why not the adapter alone: the adapter cannot tell a progress post from an answer; `_progress_metadata` is `None` for
  Mattermost. Why not a second request after Hermes' own: one PATCH per edit instead of two, and no flicker from the
  technical text to the plain one.

### 3. Wording: what the current step says

Sources, best first:

1. **The agent's own narration**: `relay_task_update(progress: "…")`. The skill asks for one short sentence, in the
   person's language, at each main step (every 3–5 tool calls, not every call). The plugin reads it from the
   `tool.started` args, so the tool needs no network outside a task: outside a task's topic it now answers
   `{"ok": true, "noted": true}` instead of `not_in_task`. A narration stays the headline until more than two
   non-quiet tool steps follow it.
2. **The phrase map** (`progress.phrase(tool, args, lang, labels, title)`): one template per tool and language,
   argument-aware, with no tool names, selectors, code or paths:
   - browser: `Открываю dns-shop.ru` (host only), `Нажимаю «В корзину»` (the label of `[index]` from the latest
     observation: `page_labels` parses `[12]<button>В корзину</button>` lines of the previous client_browser result),
     `Ввожу «iPhone 18 Pro»` (never for a field whose label says password/code/card, and never over 60 characters),
     `Выбираю «256 ГБ»`, `Читаю «<page title>»`, `Передаю страницу вам: <the hand-over message>`,
     `Проверяю: <eval purpose>` (purpose is a required human line already);
   - apps, widgets, Hub, relevance: `Обновляю приложение «Кофе»`, `Собираю таблицу`, `Рисую график`;
   - Hermes built-ins: `Ищу в интернете: «…»`, `Читаю habr.com`, `Читаю файл «report.pdf»` (base name only),
     terminal by shape (`curl https://x` → `Загружаю данные с x`, git → `Работаю с репозиторием`, otherwise
     `Выполняю команду на компьютере`), `Поручаю подзадачу: <goal>`, GitHub MCP by verb;
   - unknown tools: `⚙️ Выполняю шаг`; the technical line keeps the real name.
   - Quiet steps (snapshot, screenshot, scroll, skill reads, memory, todo, topic title): in the history, never the
     headline while a better step exists.
3. **A summarizer model: not built.** Evaluated: a call per step to a small model (Haiku-class) costs ~400 input +
   20 output tokens ≈ $0.0005 per step, ~$0.01 per 20-step turn, and 0.5–1.5 s latency, so the line would lag the
   step it names and need its own throttling and failure path; the map plus the agent's narration covers the tools
   the bots use (every `client_browser_*`, `relay_*` and Hermes built-in). Left as a later option for the generic
   fallback only.

Language: `detect_lang(ctx.message)` (Cyrillic vs Latin letters, ignoring URLs, code and `<relay_…>` notes); a
synthetic turn (`[relay_browser] …` hand-over back, wakes, widget taps) keeps the session's last language;
`RELAY_BROWSER_PROGRESS_LANG=ru|en` forces one.

Detail line (expanded view only): `tool: preview`, Hermes' own preview (≤40 characters of the main argument),
capped at 140.

### 4. Relay: a collapsed quote, one line high

Telegram's expandable blockquote (`MessageTextEntityType.BlockQuote(isCollapsed: true)` /
`TL_messageEntityBlockquote.collapsed`) is the native component: a tinted quote, a chevron at the bottom right, tap to
expand and collapse, with animation. Both clients collapse it to **3** lines; we make that a per-quote number and use
**1** for progress, so the collapsed quote is exactly the header line.

The message Relay builds from a `relay_progress` post (bot posts only):

```
┃ 👆 Нажимаю «В корзину»                       ⌄      ← collapsed: only this line
┃ 🌐 Открываю dns-shop.ru                              ← expanded: every step
┃    client_browser_open: dns-shop.ru/search?q=…       ← detail, secondary (smaller, dim/italic)
┃ 💬 Ищу iPhone 18 Pro в каталоге DNS
┃ …
┃ 🧠 The search results list…                          ← reasoning (only with "Show reasoning")
```

After the answer the header is the summary, «✓ 14 шагов · 2 мин»; failed: «⚠️ Ошибка · 6 шагов · 40 с», stopped:
«■ Остановлено · …». Running: `<icon> <current text>…`.

**iOS** (paths under `submodules/`):
- Parse: `MattermostSyncCore/Mapping/RelayProgressProps.swift` (like `RelayWidgetProps`), and the pure renderer
  `MattermostSyncCore/Agents/AgentProgressBlock.swift`: props + settings → text + entities (one
  `.blockQuote(collapsed: true)`, a `MattermostCustomEntity.collapsedLines(1)` marker, secondary style for detail
  lines). Unit-tested with `swift test` (suite `mmsynccore`).
- Map: `MattermostSync/Sources/Converters/PostConverter.swift` next to the `relay_widget` branch (:244): for a bot's
  post with valid `relay_progress`, the text and entities come from the renderer; append
  `RelayProgressMessageAttribute` (`TelegramCore/Sources/Mattermost/`, registered in `AccountManager.swift:109`)
  holding `state`, `updateAt`, `hidden`; no "edited" mark on it; `richContentVersion` 6 → 7 so stored progress posts
  re-render once.
- 1-line collapse: `TextNodeBlockQuoteData.collapsedLineCount` (Display `TextNode.swift:85`, default 3, in
  `isEqual`), the five hard-coded 3s in `InteractiveTextComponent.swift` (:1743, :1764, :1909, :1918, :2045) read
  it, and TextFormat sets it from the custom entity (`mattermostApplyQuoteCollapse` beside
  `mattermostApplyQuoteColors`, `StringWithAppliedEntities.swift:531`). Check the chevron and the 36 pt fade mask
  (`generateBlockMaskImage`) on a one-line block; a one-line block gets a narrower mask that never dims the text.
- Thread follow: `AgentProgressText`/`AgentTurns` treat a post with `relay_progress` as `.progress`, whatever its text
  (else "✓ 14 шагов" would read as the answer and end "working" early).
- Ordering: a catch-up page that is older than the stored message's `updateAt` must not roll `done` back to
  `running` (the widget's `existingWidget` pattern).

**Android**:
- Pure renderer `relay-mattermost/.../agents/AgentProgressBlock.java` (Gson props → `FormattedText`), tests beside
  `AgentProgressTextTest`; `TextEntity.blockquote(offset, len, collapsed)`; `RelayConvert.message` (:182) uses it for
  a bot's `relay_progress` post (the `widgetMedia` bot check, :286) and sets `entity.collapsed` (:631).
- 1-line collapse: `MessageObject` :9229 and :9262 use a per-message line count (1 when the message carries a
  collapsed quote and comes from a Relay progress post: `RelayConfig.ENABLED` + the collapsed entity, which only
  progress posts produce); `ChatMessageCell` skips/shrinks the 24 dp fade for one line (:14255).
- Keep the expanded state across edits: `ChatActivity.replaceMessageObjects` copies `old.expandedQuotes` (:27637),
  else every edit of a running post snaps it shut.
- Thread follow: `AgentTurns.botPosted/botEdited` take "has `relay_progress`" as progress.

### 5. Settings

- **Per person (Relay)**: "Show reasoning" (default off) and "Keep steps after the answer" (default on = the collapsed
  summary; off = the post is hidden once finished). Not set → the bot's `after`.
  - iOS: Postbox preference `applicationSpecificPreferencesKey(1003)` (Codable `RelayAgentProgressSettings`), two
    `ItemListSwitchItem` rows in a new "Agent progress" section of the Cloud browser screen's sibling list (Relay
    section of Settings); read at conversion (`PostConversionContext.progress`, filled in `conversionContext()`); a
    change re-renders recent posts (`rerenderRichContent`). Hidden posts: `ChatHistoryEntriesForView` skips messages
    whose `RelayProgressMessageAttribute.hidden` is set (next to `pendingRemovedMessages`, :153).
  - Android: `SharedPreferences "relay_global"` behind `RelayAgentProgressPrefs` (the `RelayBotBanners` pattern), two
    check rows in Chat Settings (`ThemeActivity`); `RelayConvert` reads them at mapping time; a hidden finished post
    is skipped when mapped and, when an edit makes it hidden, deleted locally like a `post_deleted`.
- **Bot defaults (plugin, profile .env)**: `RELAY_BROWSER_PROGRESS` on|off (on), `RELAY_BROWSER_PROGRESS_REASONING`
  on|off (on: sent in props, shown only if the person turns it on), `RELAY_BROWSER_PROGRESS_AFTER` collapse|remove
  (collapse), `RELAY_BROWSER_PROGRESS_HEARTBEAT` fold|keep (fold), `RELAY_BROWSER_PROGRESS_LANG` auto|ru|en (auto).

### 6. The heartbeat

Folded: while the turn has a progress post, the "⏳ Working" post is not sent (the gate returns `False`, and Hermes'
loop ends for this turn). Its content is already there: the current step, and the duration in the summary. A turn
that has posted nothing for 180 s (a long first tool before any progress post) still gets the heartbeat. Iteration
counts are dropped (technical).

### 7. The skill (0.9.2)

In "Driving their browser" (and a line in the general part): "Narrate: every few steps (3–5 tool calls, at a change
of phase: searching, comparing, filling the form, checking out), call `relay_task_update(progress: …)` with one short
sentence in the person's language saying what you are doing for them («Ищу iPhone 18 Pro в каталоге DNS»), no tool
names or selectors. It shows on their progress line; it is free outside an app task."
`skill_baseline.json` regenerated; plugin.yaml 0.25.2.

## Tests

- **Hermes plugin** (`tests/test_progress.py`, `mbp-test hermes`): phrase map per tool and language, no tool names in
  any phrase; labels from a real observation; language detection; headline rule (narration hold, quiet steps);
  props shape, limits, segments, summary plurals («1 шаг», «2 шага», «5 шагов», «21 шаг»); fallback text; wrappers on
  fake TurnRunner/adapter classes: send/edit get props in the same request, other profiles untouched, an entry that
  raises leaves the call as Hermes made it, finish patches once with `done`, the heartbeat gate, install/uninstall
  restores the classes; `relay_task_update` outside a task. Real-Hermes test (skipped without a Hermes checkout):
  the wrappers install on the real `TurnRunner`/`GatewayRunner`.
- **iOS**: `mmsynccore` tests for `RelayProgressProps` + `AgentProgressBlock` (entities, collapsed marker, detail
  lines, reasoning on/off, hidden), `AgentProgressText` with props; sim build; Release compile check
  (`mbp-build-ios-appstore` is blocked on signing on mbp-128 → `release_arm64` compile via the appstore wrapper
  stops at signing, so compile check = `Make.py build --configuration=release_arm64` through `mbp-run`).
- **Android**: `relay-mattermost` tests for `AgentProgressBlock`/`TextEntity`; debug APK.
- **Smoke, real model**: dev bot `relaybrowser` on mmdev (plugin symlink → this worktree, restored afterwards;
  `config.yaml` sha1 `3b8e667d…` before/after; no gateway restart: `hermes -p relaybrowser plugins disable/enable`),
  sims `Relay-iPhone-17-Pro-Max` (and `Relay-BgTabs` if busy) on mbp-128, AVD `relay-nav-api35`; a multi-step
  browser task (search a shop, open a product, add to cart) in Russian: screenshots of the line updating, expanded,
  collapsed, the final summary, a stock-style fallback (raw post via API).

## Risks

1. **Wrapping Hermes internals** (`TurnRunner` private methods, `MattermostAdapter._api`): a Hermes update can rename
   them. Install checks they exist and logs; the wrappers fall back to the original on any error; nothing breaks,
   the feature just switches off. The real-Hermes test pins the names.
2. **One gateway, many profiles**: the dev bot's copy installs the wrappers for Vitalik's turns too. They only call
   entries, and Vitalik has none until his plugin is 0.25.2; a bug in the frozen wrapper code would hit him. Keep
   them minimal, tested, and every path guarded.
3. **PATCH replaces props**: Hermes already sends `props: {disable_mentions}` on every edit, so whatever Mattermost
   drops today it drops already; ours are merged into that dict.
4. **Edits in Relay**: each edit re-runs the converter; expanded state must survive (iOS: same node keeps
   `expandedBlockIds`; Android: copy `expandedQuotes`). Ordering guard for catch-up pages.
5. **Thread follow** reads text: fixed by the props check, else "working" ends early.
6. **Push notifications** for progress posts are unchanged (an open question already).
7. **Privacy of the detail line**: the same text Hermes shows today; typed text is shown only for non-secret fields.

## Review and decisions (Fable, high effort, 2026-12-08)

Fable checked the plan and the draft `progress.py` against Hermes `3e33ec2a9d`, the plugin and both clients. It
confirmed the main path: `adapter.send`/`edit_message` await `_api` inline (the ContextVar reaches exactly the one
request), the last patch is ordered after Hermes' cancel-time flush, `TurnContext` takes attributes. Findings and what
was done:

| # | Finding | Decision |
| --- | --- | --- |
| 1 | The plain-language `message` breaks every text classifier of progress posts: the plugin's own `thread_context.is_status_post` would feed the steps to the bot as its answers; older Relay builds would end "working" at the first tool | **Accepted, changed the design:** while the turn runs the post keeps **Hermes' own text**; only a closed segment or an ended turn gets the summary line as `message`. `thread_context` treats a post with `relay_progress` as a status post. Decoration follows `RELAY_BROWSER_RELAY_CLIENTS` (relay_client.py), like topic sessions. Both clients treat a `relay_progress` post as progress whatever its text. |
| 2 | A post can stay `running`: segments only closed at the next post; one unretried last patch through the adapter pinned at send time | **Accepted:** `_reset_progress_bubble` is wrapped too (a content bubble closes the segment at once, with its own last patch); the last patch is retried (0, 1, 3, 8 s) and resolves the adapter at each try. The client-side staleness rule (newest bot post, recent update) is **not** built in v1: the plugin side covers the cases we can see; a gateway killed mid-turn leaves a running line, as Hermes' own bubble does today. |
| 3 | Frozen wrappers: fixed arity, ownership by a copied mark attribute, `__qualname__` restore logic, unguarded `_payload` | **Accepted, all:** wrappers take `*args, **kwargs`; the registry keeps `wrappers` and uninstall compares identity (a later third-party wrapper stays); `owned` is recorded at install; decorating a request is guarded (payload unchanged on error). Tested with two plugin copies on one registry and a third-party wrapper. |
| 4 | Typed text fails open on unlabelled fields; details never masked | **Accepted:** typed text only for a known, non-secret label; a `type` step's detail is `client_browser_type: [index]` (never the text); details go through Hermes' `redact_sensitive_text`. |
| 5 | Reasoning is empty for openai-codex (native reasoning deltas suppress `reasoning.available`) | **Accepted, partly:** `reasoning.available` stays; the plugin also listens to `on_stream_delta` (`kind="reasoning"`) **only when config.yaml has `plugins.stream_reasoning_deltas: true`** (an operator's opt-in; registering it otherwise costs every stream a queue hop). The dev bot's config is not changed in this work, so the smoke shows no reasoning; the toggle stays. |
| 6 | Narration via `relay_task_update` costs an extra model round trip | **Accepted:** every `client_browser_*` tool takes an optional `say` (one sentence in the person's language; stripped before the command goes to the phone); it becomes that step's text and the headline. `relay_task_update(progress)` stays for non-browser work. Skill 0.9.2 asks for `say` at each new phase. |
| 7 | Wording: English `purpose` in Russian lines, clipped labels, `{server}: {what}` is a tool name in disguise, "Выполняю шаг" for unmapped tools | **Accepted:** MCP tools read «Работаю с Notion»; quote marks are stripped from labels (48 characters); a test checks every tool in plugin.yaml has its own phrase. `say` covers the English-purpose case. |
| 8 | Folding the heartbeat ends it for the turn (Hermes' loop breaks); a line held by Hermes' 1.5 s throttle waits for the next event | **Accepted:** a side task patches the open post's props (not its text) 2.5 s after a new step at the earliest and every 45 s while nothing changes, so the line is current and the post shows the bot is alive; the heartbeat fold is safe with it. |
| 9 | Segments: interim messages split a turn into several summaries; an overflow roll creates an empty post | **Decided:** each segment keeps its own summary (honest: the steps it shows); an overflow roll's new post holds at least the newest step. |
| 10 | Size: full props on every edit, and Mattermost keeps a copy per edit | **Accepted:** 80 steps; edits carry the light form (no details, no reasoning, ~100 B a step); the full form only in a post's last patch. |
| 11 | Draft bugs (trim not shifting `shown`/reasoning, `seg` of a new post, uncached negative claims, untracked tasks, chunked sends, reload) | **Fixed** (tests for each but reload: an in-flight turn of a reloaded copy is not adopted; its next Hermes edit drops the props and the post shows Hermes' text for the rest of that turn). |
| 12 | Client: hide the quote glyph on a one-line block; previews show every step; Android collapsed height is `textSize*1.4*3`, not line metrics; carry `expandedQuotes` over edits | **Accepted** the glyph, the Android line metrics and `expandedQuotes`. **Rejected for v1** rendering at layout time from the attribute (the translation precedent): the stored text starts with the headline, so the chat list shows the current step or the summary, which is what we want; copy and search include the steps. |
| 13 | Per-person settings bake at conversion and need a re-render; Android hides by local delete; suggests bot-level remove only | **Partly:** the owner asked for per-person settings, so they stay (a change re-renders the newest messages, as rich content settings do). The bot-level `RELAY_BROWSER_PROGRESS_AFTER=remove` now **deletes** the turn's progress posts after the answer (works in every app). Android's per-person "remove" is a local delete: turning the setting back on does not bring removed posts back (documented in Settings' footer). |
| 14 | Tests drive fakes only | **Partly:** fakes now cover reset, side task, delete, two copies, third-party wrapper, failing entry, relay-client gating, thread context, every tool phrased. The real `send_progress_messages` is exercised by the real-model smoke on the dev bot (mbp-128 has no Hermes checkout for a unit test). |

Nice-to-haves taken: consecutive identical steps merge into one counted line (`n`). Not taken: folding `done` into
Hermes' cancel-time flush (one PATCH saved; the extra one is off the answer's path).

### What changed in the data

- `message`: Hermes' text while running; the summary once the segment or the turn ended.
- New keys: `updated` (ms of this write; the client shows elapsed minutes on a running line), `n` on a step (repeats),
  `said` on a step whose words came from the agent's `say`. `detail` and `reasoning` only in a post's last patch.
- `after: remove` is honoured by the plugin (delete); clients only use the person's own "keep steps" switch.

## Code review (Opus, light) and fixes

Must-fix and plugin findings, all fixed: numbers from props are finite and clamped before they become integers (iOS
trapped on `"nan"`/`1e300`); Android's catch-up loop deletes a progress post that finished hidden while the app was
away; a split send registers the decorated first post and closes it; Hermes' own edits no longer wait behind ours
(our patches only lock against each other, side patches skip a tick when a last patch is in flight, 5 s timeout);
the session-id registry is filled only while a progress sender runs; turn creation is locked (parallel tool calls);
reinstalling while a third party wraps ours does not wrap twice; no decoration when Hermes cannot edit
(`can_edit=False`, grouping `separate`). Android parity: repeats (×n) and the minutes on a running line. Not done:
Android has no ordering guard for an older catch-up page (iOS has one), and an Android settings change applies to posts
mapped after it.

## Deploy

1. Clients first (older Relay builds show Hermes' text while running and the summary line at the end, which is fine,
   but only new builds draw the collapsible line): iOS `relay/agent-progress`, Android `relay-agent-progress`.
2. Vitalik's Hermes plugin 0.25.1 → 0.25.2 and skill 0.9.1 → 0.9.2 (skill sync, three-way merge as before). The new
   wrappers install when the plugin loads (`hermes plugins disable/enable relay_browser`); no gateway restart, no
   config change. Optional `.env`: `RELAY_BROWSER_PROGRESS=off` turns it off; `RELAY_BROWSER_PROGRESS_AFTER=remove`
   deletes progress posts after the answer; reasoning for openai-codex needs `plugins.stream_reasoning_deltas: true`.
3. The server plugin (0.16.6) is unchanged.

## 0.25.3: no generic steps

«Выполняю шаг» came from tools the phrase map did not know (`tool_search`/`tool_describe` and Hermes' own
`browser_exec` in the recorded dev-bot turns; `computer_use` in the bots' last 30 days of tool calls). Every Hermes
built-in now has a phrase (terminal reads, previews, X search, video, connections, UI tips, Feishu and other services by
name); `tool_call` reads as the tool it calls; `relay_task_update` without words says done or failed. A tool the map
still does not know is folded into the step before it (counted in the summary as `m`; the first step of a turn reads
«Начинаю работу»), so no line says nothing. `tests/fixtures/progress_devbot_turns.json` replays the three recorded
dev-bot turns and asserts no generic line.

## 0.25.4: live summary and per-person options (plan, draft 2)

Owner: an opt-in short live summary of what the agent is doing and thinking, refreshed every 5–10 s ("jev with
fallback to llm": rules first, the model when the rules are unsure), and every progress choice switchable per person
from Relay at runtime, for a playtest.

### Per-person options and how the plugin learns them

Relay › Settings › Agent progress (experimental), on iOS and Android, kept on the device:

| Option | Values | Read by |
| --- | --- | --- |
| Live summary | Off (default) · Rules only · Rules + LLM fallback | plugin |
| Summary cadence | 5 s · 10 s (default 10 s) | plugin |
| Reasoning | Hidden (default) · Short · Full | plugin (what it sends) and client (what it shows) |
| After the answer | Collapse to «✓ N шагов · M мин» (default) · Remove | client |
| Technical details in the expanded view | On (default) · Off | client |

Transport: **`props.relay_progress_prefs` on every post the person sends in a bot's DM** from Relay,
`{"v":1,"summary":"off|rules|llm","cadence":5|10,"reasoning":"hidden|short|full"}`, next to `relay_context`
(`OwnPosts.swift`, `RelayWrite.java`). The plugin's `pre_gateway_dispatch` hook stores the newest value per person
(the post's `user_id`) in memory and in `<profile>/relay_browser/progress_prefs.json`; a turn takes its person's
options when it starts. A change applies from the person's next message (a turn the plugin starts itself, a hand-over
coming back or a widget tap, uses the last known options). Rejected: a Mattermost preference (the bot gets 403 on
`/users/{id}/preferences`, it is no admin) and the server plugin's KV (a Go change and a production deploy for
three values). Consequence: the options are per device that last wrote, not synced between devices.

Bot side (`.env`), the caps and kill switches: `RELAY_BROWSER_PROGRESS_SUMMARY` off|rules|llm (default **rules**: a
model call per summary is something the operator allows; `off` means never, whatever the person chose), `RELAY_BROWSER_PROGRESS_REASONING`
off|short|full (`on` = full; default full), `RELAY_BROWSER_PROGRESS_SUMMARY_CADENCE` minimum seconds (default 5).
Effective = the lower of the person's choice and the cap.

### The summarizer

Runs in the plugin's side task (`_keep_current`, every second), never in the agent's thread:

- **When:** live summary on; the turn running with a progress post; at least `cadence` seconds since the last
  summary; new tool activity or reasoning since then; no narration (`say`, `relay_task_update`) newer than 5 s.
- **Window:** the last 4 steps (tool, plain text; typed text replaced by «Ввожу текст») and the reasoning since the
  last summary (last 800 characters), through Hermes' `redact_sensitive_text`. Never details, URLs' query strings,
  typed values or page text.
- **Tier 1, rules (`RulesClassifier`, swappable behind `classify(window) -> Verdict(key, confidence)`):** keyword and
  regex features over tool names, tool arguments (labels, keys, template names) and the reasoning text, scored per
  category; the best category wins when its score passes a threshold and beats the runner-up by a margin, else
  `other`. Categories and their strings (ru/en): «Ищу на сайте», «Ищу в интернете», «Читаю страницу», «Жду, пока
  загрузится страница», «Сравниваю варианты», «Проверяю цену», «Заполняю форму», «Добавляю в корзину», «Перехожу на
  нужную страницу», «Считаю данные», «Составляю ответ», «Проверяю результат», «Исправляю ошибку».
- **Tier 2, the model (only "Rules + LLM" and `other`):** `ctx.llm.acomplete` on a plugin auxiliary task
  `relay_browser_progress_summary` (unconfigured, it is Hermes' main model, as the owner asked; an operator can point it
  at a cheaper one), `max_tokens` 30, `timeout` 3 s inside `asyncio.wait_for(3.5)`, one call in flight per turn; on a
  timeout or an unusable answer (empty, over 8 words after trimming, tool-like tokens) the line stays as it was. Prompt:
  "Say in at most 8 plain words, in <language>, what the assistant is doing for the person right now. No technical
  terms, tool names or quotes." with the window as JSON data.
- **Output:** a `summaries` lane in props, `[{t, text, src: rules|llm, why: tools|reasoning}]` (last 30). While a
  summary is fresher than the newest narration and younger than 2 × cadence + 2 s it is the line's `current`, with
  «💭» when reasoning led to it; the steps stay the history; the expanded view shows the summaries interleaved (dim).
- **Short reasoning:** the first sentence of each reasoning piece (≤ 120 characters), no model; Full sends the raw
  text as before; Hidden sends none (reasoning is still read for the summary when the live summary is on).

### Metrics (per turn, `relay_browser: progress turn …` at INFO)

Options in effect (summary, cadence, reasoning, caps), summaries made, rules hits and misses (`other`), LLM calls,
successes, timeouts and failures, latency (mean, max), the LLM's tokens when Hermes returns usage.

### Tests

Classifier unit tests over the recorded dev-bot turns (each step window gets a category or `other`; no category
string contains a tool name), cadence and freshness rules with a fake clock, the LLM tier with a fake `ctx.llm`
(success, timeout keeps the line, junk rejected, one in flight), prefs from a dispatched post (and the caps), the props
lanes. Live: one dev-bot run with the summary on (Rules + LLM), screenshots when mbp-128 is back; the cost and
latency from the turn's metrics line.

### Review (Fable, short) and decisions

| Finding | Decision |
| --- | --- |
| `ctx.llm.acomplete` routes synchronously before its first await (a Codex OAuth refresh can block the shared event loop) | The sync `ctx.llm.complete` on a helper thread (context copied), awaited ≤ 3 s, abandoned past that; at most 2 live calls (abandoned included), else skipped |
| Cost unbounded; a Codex route ignores `max_tokens` and thinks at its default effort | Task defaults `reasoning_effort: none` (Hermes steps up to `low` where refused), `max_concurrency: 2`, `timeout: 3`; ≤ 20 calls per turn; none after 2 timeouts in a row |
| Cap defaulting to `llm` exposes production to main-model calls | Default cap `rules`; `llm` set in the dev bot's `.env` for the playtest |
| A new summary never reached the post (signature ignored it; age rule expired it before the 45 s keepalive) | The line's head is in the signature; a summary stays until replaced or until an attempt comes back unsure (rules-only `other`), which falls back to the step |
| A summary overrode the agent's own words | Narration the headline still holds always wins |
| A second device at defaults would reset the choice | `at` (ms of the change) in the prefs; the store keeps the newest |
| Raw reasoning can quote typed values or page text | The turn's typed values are cut from the window; Hermes' redaction plus a cheap scrub (credential assignments, long tokens, card numbers, e-mails); steps are plain words only |
| Playtest metrics thin; `last_usage` shared across turns | Per-turn `relay_browser/progress.jsonl` (person, turn, options, caps, counts, latency, tokens, the summaries); usage returned per call |
| The dev bot (openai-codex) sends no reasoning without `plugins.stream_reasoning_deltas` | Noted: «💭», Short and Full are testable live only with that config line; unit tests cover them |

### Built (0.25.4)

- Plugin: `relay_browser/progress_summary.py` (the `Classifier`/`Summarizer` interfaces, `RulesClassifier`,
  `NoClassifier`, `ModelSummarizer`, `Metrics`); in `progress.py` the person's options (`parse_prefs`, `PrefsStore`,
  `effective`, `Entry.on_dispatch` on `pre_gateway_dispatch`), the summary state on `Turn` (`summary_due`,
  `summary_window`, `add_summary`, `summary_unsure`, the `summaries` lane, Short reasoning), the side task's
  `_summarize`/`_ask_model`, the per-turn log line and `progress.jsonl`. Env: `RELAY_BROWSER_PROGRESS_SUMMARY`
  (off|rules|llm, default rules), `RELAY_BROWSER_PROGRESS_REASONING` (hidden|short|full, `on` = full),
  `RELAY_BROWSER_PROGRESS_SUMMARY_CADENCE` (minimum seconds, default 5), `RELAY_BROWSER_PROGRESS_SUMMARY_CLASSIFIER`
  (rules|none; none sends every summary to the model, to measure it). Auxiliary task `relay_browser_progress_summary`.
- iOS: Settings › «Ход работы агентов (эксперимент)» / "Agent progress (experimental)" with the five options;
  `RelayAgentProgressPreferences` gains `liveSummary`, `summaryCadence`, `reasoningMode`, `showDetails`, `changedAt`;
  `OwnPosts` adds `props.relay_progress_prefs` to a post to a bot once an option was changed; the renderer shows the
  summaries (when the live summary is on) and the technical lines (when on) in the expanded view.
- Android: the same screen (`RelayAgentProgressActivity`), `RelayAgentProgressPrefs`, `RelayWrite.createPost`, and
  `AgentProgressBlock` (summaries lane, details switch).

### Measured (dev bot, openai-codex, 2026-12-08)

- Rules + LLM, cadence 5 s, a 4-minute price comparison: 6 summaries, 6 rules hits / 0 other, 0 model calls; the line
  went «🧮 Считаю данные» → «⚖️ Сравниваю варианты» → «✅ Проверяю результат», then «✓ 6 шагов · 4 мин».
- Model only (`CLASSIFIER=none`), a 25-second review search: 3 calls, 3 usable, mean 1.53 s, max 1.61 s, 439 tokens in /
  42 out (about 146 / 14 per call): «✨ Ищу обзоры и отзывы о наушниках Sony» → «Изучаю обзоры наушников для вас» →
  «Изучаю обзоры наушников Sony».
- Recorded turns (fixture): the rules decide 19 of 26 windows (73 %); the rest would go to the model.
- Bound: ≤ 20 calls per turn (≈ 3k tokens in, 300 out at most), ≤ 2 live calls per profile.
