# Relex and the relevance engine: the normative specification (IR version 1)

This folder is shared by every implementation of the relevance engine:

| File | What |
|---|---|
| `library.json` | names, functions (arity, argument and result kinds), operators, limits, bands, task states |
| `catalog.json` | the 24 catalog scenarios (design §1) as runnable cases: source spec, inputs, run, expectations; plus `hub_day` |
| `vectors/scenarios.json` | 482 verdict vectors: every transition of every scenario, the millisecond before it, each expectation |
| `vectors/operators.json` | 195 expression vectors (every operator and function, the pinned semantics below) and 25 verdict vectors |
| `relex.go` | the Go IR validator (package `relevance`; the server plugin refuses what a device could not run) |

The Python reference is `tools/hermes-relay-browser/relay_browser/relex/` (parser, checker, evaluator, simulator,
recipes). The vectors are generated from it (`python3 -m relay_browser.relex.vectors --write`, run from
`tools/hermes-relay-browser`) and a Hermes test fails when they are not current. Device teams (iOS
`RelayAppsCore/Relevance`, Android `relay-agent` `relevance`) read these files, copied with a hash check; never the
design study's scratch folder. Design: `~/prototypes/relay-relevance/design.md` §2–§4.

## 1. Values

- **null, boolean, number, string, list, map.** One number type: an IEEE-754 double. Numbers are always finite: an
  arithmetic result that is not finite (overflow, NaN) is **null**. JSON numbers are decoded from their text
  (`Double(String)`, `Double.parseDouble`), never through a decimal type.
- **Absent equals null.** A missing member, a missing function argument and an unknown name are null; there is no
  third "undefined" state.
- **Only `true` is true.** `&&`, `||`, `!`, `?:` and a rule's `when` treat anything but `true` as false. `!null` is
  true. Booleans are not numbers: `true + 1` is null, `true == 1` is false, `1 < true` is false.
- **Equality (`==`, `!=`, `in` over a list) is structural** on lists and maps (key order does not matter), numbers by
  value, strings by Unicode scalar values (no canonical equivalence: `"é" != "é"`).
- **Orderings (`<`, `<=`, `>`, `>=`)** compare two numbers or two strings (by Unicode scalar value, not UTF-16 code
  units). Anything else (null, mixed types, booleans) is false.
- **Names are plain keys.** `data.constructor` on `{}` is null; a `let` or track may be called `constructor`.

## 2. The IR

A scalar is a literal. An array is a node; its first element is a string:

| Node | Meaning |
|---|---|
| `["var", name]` | a built-in name (`library.json` `names`) or a `let` |
| `["get", obj, key]` | a member. A map: `key` a string, or an integral number as its decimal digits. A list: `key` an integral number `0 <= k < len`. Anything else: null |
| `["list", …items]`, `["map", k1, v1, …]` | literals (map keys are strings) |
| `[op, …args]` | an operator (`library.json` `operators`) |
| `[function, …args]` | a function call (`library.json` `functions`, with `min`/`max` arity) |

Operators: `&& || ! ?: ?? neg + - * / % == != < <= > >= in`. `+` adds numbers or joins two strings. `/` by zero
is null. `%` is the floored remainder (sign of the divisor): `-7 % 3 == 2`; by zero null. `a ?? b` is `b` when `a`
is null. `x in y`: y a list → any element `== x`; y a string and x a string → substring; y a map → x (a key) present.

Limits per expression: 200 nodes, depth 16 (checked by the checker and by the Go validator).

## 3. Evaluation: values, slopes, horizons

Every value carries a **slope** (ms per ms: 1 for `now`, `since()`, `age()`, `since_used()`, `task(x).since`;
the negative consumption rate per ms for `stock()`; -1 for a draining `runout_in()`; `-1/1d` for `days_until()`;
`1/1m` for `minutes`; 0 otherwise) and a **horizon** `h`: the earliest instant at which it can change for a reason
other than moving along its slope (∞: never).

- **Literals:** slope 0, h ∞. An integer too large for a double is null.
- **A crossing** of a moving value with a level is the first whole millisecond after it meets it: `floor(t) + 1` when
  `t > now`, `now + 1` when `t == now`, never when `t < now` (the same rule as comparisons).
- `+`/`-`: slopes add/subtract; `*`: `l.s*r.v + r.s*l.v` unless both move (then slope 0, `h = now + tick`);
  `/` by a constant: `l.s/r.v`; a moving divisor: slope 0, `h = now + tick`; `%` of a moving value: `h = now + tick`.
  `h` of a result is the minimum of its operands' unless stated.
- **Comparisons of two numbers** with slope difference `ds = l.s - r.s ≠ 0` solve for the crossing
  `cross = now - (l.v - r.v)/ds`: if `cross > now`, `h = min(h, floor(cross) + 1)`; if `cross == now`,
  `h = min(h, now + 1)`. (The first whole millisecond after the crossing, for every comparison operator.)
- `&&`: left not true → `(false, h_left)`; else `(right is true, min)`. `||` symmetric. `!`: `h` of its operand.
  `?:`: the condition's `h` and the taken branch's. `??`: the left value when not null (with its slope), else the right
  with `min(h)`.
- A `list` or `map` literal holding a moving value: `h = min(h, now + tick)`; `in` with a moving left side the same.
- `tick` is **5 minutes** while evaluating rules' `when` and `let`s first used there, and **30 minutes** (the rank tick)
  while evaluating the matched rule's `priority` and `reason`. (`let` values are cached per verdict at first use.)
- Functions: `h` is at least the minimum of the arguments' `h`, plus what each function says below.

### Calendar (the device's zone)

The zone is `ctx.tz` (an IANA name) or, when absent or unknown, `ctx.tzOffsetMin` (minutes east of UTC, default 0).
Let `off = offset(now)`, `local = now + off`, `days = floor(local / 1d)`, `dayStart = days*1d - off` (the UTC instant
of local midnight **with today's offset**), `ms = local - days*1d`.

| Name / function | Value | h |
|---|---|---|
| `hour` | `floor(ms/1h)` | `dayStart + (hour+1)·1h` |
| `minute` | `floor((ms mod 1h)/1m)` | `now - (local mod 1m) + 1m` |
| `minutes` | `ms/1m`, slope `1/1m` | `dayStart + 1d` |
| `weekday`, `is_weekend`, `today` (`YYYY-MM-DD`), `month`, `day_of_month` | from the local civil date | `dayStart + 1d` |
| `daypart` | night [0,6) morning [6,12) afternoon [12,18) evening [18,24) | the next boundary from `dayStart` |
| `time_between(a, b)` (`H:MM` or `HH:MM`, hours ≤ 24) | `a <= ms < b`, or when `a > b` `ms >= a \|\| ms < b` | the earlier of the two edges ahead (`dayStart + edge`, `+1d` when the edge is not after `ms`) |
| `date_between(a, b)` | two `MM-DD`: `a <= md <= b` (wrapping the year when `a > b`); two `YYYY-MM-DD`: `a <= today <= b` | `dayStart + 1d` |
| `days_until(d)` | `(localMidnight(d) - off - now)/1d`, slope `-1/1d` | the argument's; and a daylight-saving change before `dayStart + 1d` (where `offset` differs from today's) |
| `day(t)` | "today", "tomorrow", "yesterday", a weekday name ("Tue") within a week, else "Tue 15.12"; computed with `offset(t)` for t | `dayStart + 1d` |

**Daylight saving.** Every calendar horizon above is computed with `offset(now)` and then capped at the first
instant in `(now, h]` at which `offset` differs from `offset(now)`, found to the millisecond (the reference binary
searches `offset(t)`). At that instant the next evaluation uses the new offset. A fixed `tzOffsetMin` has no
transitions. Malformed times or dates give null.

### Events

`ctx.events` is the app's log: `{id?, t, type, widget?, props?}`. Events with a non-numeric `t` or a non-string `type`
are ignored. The log is ordered by `(t, id)` (a missing id sorts as ""), a stable sort; **"last" means greatest in
that order**. Only events with `t <= now` count anywhere, except a stock's future delivery (below).

| Function | Value | h |
|---|---|---|
| `since(e)` | `now - last(e).t`, slope 1; null if none | — |
| `happened(e, w?)`, `count(e, w?)`, `sum(e, prop, w?)` | over all such events, or those with `t > now - w` | the earliest `t + w` of the events counted |
| `last(e)` | its `props` (a map) with `t` added; null if none | — |
| `seen_count(w?)` | events `shown`; `used_count(w?)`: `tap`, `open`, `action`; `dismissed(w?)`: `dismiss` | as `count` |
| `ignored_count()` | `shown` events after the last use | — |
| `since_used()` | `now - last use`, slope 1 | — |
| `snoozed()` | the last `snooze` event's `props.until > now`, or `ctx.person.snoozed_until > now` | the later `until` |

The engagement events (`shown tap open action dismiss snooze`) are **widget-scoped**: an event counts for the widget
being evaluated (`ctx.widget`) when its `widget` is absent, `ctx.widget` is absent, or they are equal. A device builds
them from its impressions and the synced aggregates (§7).

### Tasks

`task(name)` reads the events `name.started|needs_you|done|failed|cancelled` (exactly that prefix: `tt.done` is not
task `t`). The latest such event gives `{state, since, at, result}`: `state` is the suffix with `started` read as
`running`, `at` its `t`, `since = now - at` **with slope 1**, `result` its props (a map). No event: all four null.

**Liveness:** a `running` task whose latest event of any type starting with `name.` (e.g. `name.progress`) is at
`live`, with `limit = props.stale_after` of the started event (a positive number of ms) or 30 minutes, reads as
`{state: "failed", at: live + limit, since: now - at, result: {error: "stale"}}` once `now > live + limit`; while
running, `task()` has `h = live + limit + 1`. `task_active(name)` is running or needs_you. `tasks` counts
`{running, needs_you, failed}` over every task name in the log (h: the earliest liveness flip).

### Stocks (`track`)

`{kind: "stock", add?: {on, amount, default?, at?}, set?: {on, amount}, use?: {on, amount}, rate?: {per_day?, learn?}}`.
`amount` is a number or the name of an event prop (then `default`, else 0, when the prop is not a number). Moves:
`set` events (at `t`), `add` events (at `props[at]` when `at` names a numeric prop, else `t`), `use` events (at `t`),
sorted by time (stable). Moves after `now` are ignored except that the earliest one is a horizon.

- **Rate.** With `use`: the uses in the last 14 days; with three or more, `per_day = Σ amount / 14` (summed left to
  right) and each counted use's `t + 14d` is a horizon; else `rate.per_day` (may be null). Without `use`: `rate.per_day`;
  with `learn: true` and two or more adds, the implied rates `amount_i / ((t_{i+1} - t_i)/1d)` for consecutive adds at
  least a day apart, the last three, sorted, and the median (the lower middle of an even count) replaces it.
- **Level.** Fold the past moves from the first: `level = max(0, level - perMs·(t - at))`, then `set` replaces, `add`
  adds, `use` subtracts (floored at 0). `perMs = per_day / 1d` without `use`, else 0 (a step function). No `set`/`add`
  yet: the level is null. Now: `max(0, level - perMs·(now - at))`.
- `stock(x)`: the level, slope `-perMs` while above 0, h = the earliest future move and, while draining, the instant
  it reaches 0 (`now + level/perMs`). `rate(x)`: `per_day`. `runout_in(x)`: `level / (per_day/1d)`, slope -1 while
  draining; null without a level or a rate. `runout_at(x)`: `now + runout_in`, slope `1 + runout_in's slope` (fixed while draining by rate; moving with now under `use`).

### Numbers and lists

| Function | Rule |
|---|---|
| `round(x, d?)` | **half up toward +∞, exact**: `f = floor(y); y - f >= 0.5 ? f+1 : f` (0.49999999999999994 → 0, -0.5 → 0). `d` an integer in [-15, 15] (else null): `d >= 0` rounds `x·10^d` and divides; `d < 0` rounds `x/10^-d` and multiplies. `10^d` by repeated multiplication. A moving x: h at its next step (the reference's `stepped`) |
| `floor`, `ceil` | as usual; moving x: h at the next integer crossing |
| `min`, `max` (2–8 args) | null unless all numbers; the chosen argument keeps its slope; h includes each comparison's crossing |
| `abs` | moving x: h at its zero crossing; at 0 the slope is `|x.s|` |
| `clamp(x, lo, hi)`, `scale(x, a, b, c, d)` | `c + (clamp(x, min(a,b), max(a,b)) - a)·(d-c)/(b-a)`; null when `a == b` or any is not a number; inside the range, or on an edge moving inward, the slope is `x.s·k` and h is the crossing of the edge it moves toward; outside, the crossing into the range |
| `between(x, lo, hi)` | `x >= lo && x <= hi` with both comparisons' horizons |
| `avg`, `stddev` (sample, n-1), `zscore(x, list)`, `pct_change(a, b)` | over the numbers of a list (other items skipped); a list over 500 items is null; sums fold left to right from 0; `stddev` null under two numbers; `zscore` null when the deviation is 0; `pct_change = (a-b)/|b|·100`, null when b is 0. With a moving argument: h = now + tick |
| `len(x)` | list items, map keys, string **Unicode scalars**; else null |
| `score({urgency, value, habit, freshness})` | each part clamped to [0,1]; `sm = Σ w·part` and `ws = Σ w` over the parts given, each summed **in that order** (weights 40, 25, 20, 15) from 0; the result is `roundHalfUp(100·sm / ws)` (in that order of operations); null with no part |
| `has(x)` | x is not null |
| `age(k)` | `now - ctx.dataUpdated[k]`, slope 1; `stale(k, d)`: `now - u > d` (true when never pushed), h `u + d + 1` while fresh; `fresh` its negation |
| `visible(w)` | `ctx.verdicts["<app>/<w>"].show` (or `w` as given when it has a "/"), true when unknown |
| `at(p)` | `ctx.place == p` |
| `ago(ms)` | `|ms|` as "N days" (≥ 2d, N rounded), "1 day", "N hours" (≥ 2h), "1 hour", "N min" (at least 1); h at its next wording step |

There is no `pow` and no transcendental function. An unknown function is an error (the rule is skipped).

## 4. A spec and its verdict

The compiled spec (what `relevance.lock.json` and a Hub record carry):

```json
{ "v": 1,
  "track": { "<name>": {stock config} },
  "lets": { "<name>": IR },
  "rules": [ { "id": "low", "when": IR, "do": "show" | "hide", "priority": number | IR, "size": "s"|"m"|"l",
               "reason": ["text", {"ir": IR}, "…"], "face": "name", "recheck": ms } ],
  "otherwise": { "id": "otherwise", "do": "show", … },
  "group": null | { "id": "setup", "pick": "first" | "best", "max": 1, "order": 2 } }
```

`evaluate(spec, ctx)`:

1. Rules top to bottom. A `when` that raises an error (step budget, a let cycle, an unknown function) is **skipped**;
   its partial horizon is not used. Each evaluated `when` contributes its `h`; the first whose value is `true` wins.
   None: `otherwise` (absent: `{do: show}`).
2. The winner's `recheck` (ms, when positive) caps `h` at `now + max(1m, recheck)`. Every event in `ctx.events` with
   `t > now` (a device clock a little ahead) is a horizon at its `t`.
3. Priority (rank tick): a number, or an IR whose numeric value is used (non-numeric: 50); its `h` joins; a moving
   priority adds `h = now + max(1m, |5 / slope|)`. Then rounded half up and clamped to [0, 100]. Default 50.
4. Reason (rank tick): parts concatenated; an expression part prints as: null → `?`, `true`/`false`, a number with
   **at most one decimal**: `n = roundHalfUp(x·10)`, the decimal digits of `|n| div 10`, then `.` and `|n| mod 10` when
   that is not 0, with a `-` only when `n < 0` (so `-0.04` → `0`, `2.25` → `2.3`, `1e20` → `100000000000000000000`);
   a string as is; anything else `?`; an error `?`. Its own horizon `reason_until` (a moving part adds `now + 1m`)
   never schedules work.
5. The person (`ctx.person`): `less` (1–3, larger is 3) multiplies the priority by 0.6 per level, left to right,
   then rounds half up. Then the first that applies: `pinned: true` → `show: true, by: "pin"` (the rule's reason
   stays); `hidden: true` → `show: false, by: "person"`, reason "You hid it"; an active snooze (§3) →
   `show: false, by: "snooze"`, `h = min(h, until)`, reason "You asked to be reminded later".
6. `until = ceil(h)` (whole ms, rounded up; null for ∞), `reason_until` likewise.

Verdict: `{show, by, priority, size, rule, face (default: the rule id), reason, until, reason_until}`.

**Fail open.** No spec: `{show: true, by: "none", priority: 50}`. A spec whose `v` is not the integer 1, or that is not a
compiled spec: `{show: true, by: "error", priority: 50}` and the device reports why. A device never hides a widget
because of an error.

**Step budget:** 2,000 nodes per verdict (every array node evaluated counts one; literals and cached lets do not),
shared by the rules, the priority and the reason. Over it: the expression raises `budget`.

**Group** (`group`) and **scenes** are composition (per device, after verdicts): among a bot's visible widgets with
the same group id only `max` (a whole number, 1–20) stay, lowest `order` (pick first) or highest priority (pick best); the others are hidden
with `by: "group"`, reason "After: <the winner's name>".

### Hub composition: back-fill (Smart Hub on)

The Hub panel flows tiles in order: two `s` share a row, any other size (`m`, `l`, wide) takes a row of its own. An `s`
that starts a row and is followed by a wider tile leaves a half-row hole. After the budget is filled (pins first, then
candidates by rounded priority, stickiness, position, scene slots), the shown tiles are back-filled in one pass from the
top:

1. At each `s` that starts a row and is followed by a non-`s` tile, the **first `s` after it that may move** is moved
   up into the hole, right after that `s`; the two share the row. No `s` that may move: the hole stays.
2. **Pins:** an unpinned tile never moves above any pinned tile, so a hole in the pinned section fills only from a
   pinned `s` (the first after the hole, which keeps the pins' `s` tiles in their order; it may pass a pinned `m`).
3. **Only `s` moves.** Every other size counts as a full row and keeps its place.
4. **Once, one hole:** a tile moves at most once, only into that one hole, so it never passes a higher-priority tile
   by more than that hole; the tiles after it keep their order.
5. **Smart Hub off:** no back-fill; the person's exact order (hidden widgets still left out, below).

Units, the budget and "N more" do not change (the pass only reorders the shown tiles); "N more" stays after the last
tile. `vectors/compose-hub.json` holds the shared cases, among them catalog `hub_day` at 11:00 (`notes s` pinned,
then `meeting m`, `weather m`, `pills s` by priority → `notes s, pills s, meeting m, weather m`, 6 of 6 units,
`water` behind "1 more").

### Hub composition: Smart Hub off, and what a hide means everywhere

A hide verdict (`show: false`) takes the widget off **every Hub surface, with Smart Hub on or off**: the chat list's
band, the Hub panel, and their "Hidden for now". The bot's own rule (`do: "hide"`, `otherwise: {do: "hide"}`, a data
condition such as "only while it rains") is the bot's content decision, not ranking; the person's own Hide for Now is
theirs. The person's Smart Hub switch governs only ranking:

| | Smart Hub on | Smart Hub off |
|---|---|---|
| A rule's hide, a group's "After: …", the person's Hide for Now | hidden | **hidden** |
| Priority order, budget and "N more", the rule's size, back-fill | yes | no: the person's order and sizes |
| Scenes (`by: "scene"`), new-card placement, stickiness | yes | no |

A verdict that changes while a surface shows applies at once to that surface: a shown card whose verdict turns to
hide leaves it (it goes to "Hidden for now"), the same as a removed, muted or expired one. A card that becomes
visible joins an open chat-list band at its end (nothing already there moves); the open panel takes it at its next
appearance. A surface composes with the
verdicts of the widgets as they are now: the engine takes a new or changed Hub widget (its spec, data, a live card's
local value) before any surface composes on that change, so a new card whose rules hide it never flashes as "no
spec". Owner report 2026-12-21 (rc-3): a rain card with `otherwise: hide` and `data.now = 0` stayed on the chat
list's band. Cases in `vectors/compose-hub.json`.

The answer to the bot's post or update (`relay_hub_post`, `relay_hub_update`) says whether the card shows now: the
Hermes tool evaluates the compiled spec against the stored data at the server's clock (`visible: false` and
`relevance: {show, rule, reason}` when a rule hides it). Device inputs (place, events, the person's choices) can still
differ: `relay_relevance` / `GET /v1/relevance?user_id=` has each device's own verdict.

### Hub composition: new cards (Smart Hub on)

A card is **new** to the person when the bot created it (a new `created_at`) or changed its content (`html_rev`,
`data_rev`; for a live card only a re-post or a new template: its own checks are not news) since the person last saw
it on this device. It counts as seen after about a second on screen with the Hub open whole. A device's first list is
not news (everything in it starts seen).

A new card that is shown (its verdict says show) is placed right after the pins, before every other candidate,
whatever its priority, and even past the budget, at its smallest declared size; the other candidates then fill what
is left, the rest behind "N more". Several new cards keep the usual order among themselves. A hide verdict (the
person's snooze, a rule, a scene) still hides it. Once seen, the card is ranked as usual. Owner decision
2026-12-14: a card the bot just made never starts behind "1 more". Cases in `vectors/compose-hub.json`.

### Hub scenes (target `hub`, one per bot)

```json
{ "v": 1, "lets": {}, "scenes": [ { "id": "morning", "name": "Morning", "when": IR, "priority": 72 | IR,
    "slots": [ { "widget": "<slug>", "size": "m", "priority": 80 } ] } ],
  "otherwise": { "slots": "all" | [ … ] } }
```

The first scene whose `when` is true is active (its `h` and those before it are the scene's horizon). `data` in a
scene is `{<slug>: that Hub widget's data}` for the bot's widgets. In the composition its slots are the bot's
candidates in that order, at those sizes, with the scene's priority as their base (a slot may set its own); the bot's
other Hub widgets are hidden (`by: "scene"`, "Not part of <name>") unless their own verdict hides them anyway or gives
them priority 90 or more.

## 5. Inputs (`ctx`)

| Key | What |
|---|---|
| `now` | ms since the epoch (an integer) |
| `tz` / `tzOffsetMin` | the device's IANA zone / a fixed offset |
| `surface` | `"apps"` (default) or `"hub"` |
| `device` | `{form: "phone"\|"tablet", platform, id, size_class}` |
| `place` | a saved place name or null |
| `online` | false when offline (default true) |
| `data`, `dataUpdated` | the app's data by key and each key's `updated_at` (a Hub html widget: its data, each top-level key with the widget's `data_at`) |
| `state` | the app's synced state (§7) |
| `events` | the app's log (§7) plus this device's engagement events for the widget |
| `app`, `widget` | the target's app id and widget id (engagement scoping, `visible()`) |
| `verdicts` | `{"<app>/<widget>": {show}}` already computed this pass (dependency order) |
| `self` | `{size, pinned, shown_at}` |
| `person` | `{pinned, hidden, less, snoozed_until}` for this target |
| `maxSteps` | tests only |

### When a hidden tile returns ("back …", the person's view)

A hidden row (Apps "Hidden for now", the Hub's hidden list) may say when the tile comes back. A verdict's `until` is
only when it is next re-checked, so it is never shown as is:

1. **backAt(until, now):** none when `until` is null or not after `now`. Else `t = until`; at most 12 times and only
   while `t ≤ now + 30 days`: evaluate the whole surface at `t` (groups, scenes, the person's snoozes and Show Now as
   at `t`, today's inputs; nothing written). The tile shows at `t`: that is the return. Else its `until` is null or not
   after `t`: none. Else `t` = that `until`. Out of steps or past 30 days: none.
2. **No text when the reason already names a time.** Case-insensitive, any match:
   `\b\d{1,2}[:.]\d{2}\b`, `\b\d{1,2}\s?(am|pm|a\.m\.|p\.m\.)`,
   `\b(today|tonight|tomorrow|monday|…|sunday|weekday|weekend|midnight|noon)\b`,
   `\b(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2}\b`,
   `\bin\s+\d+\s*(min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|week|weeks)\b`; and, case-sensitive,
   `\b(Mon|Tue|Tues|Wed|Thu|Thur|Thurs|Fri|Sat|Sun)\b`.
3. **Format**, by local calendar days from today to the return in the device's zone: 0 → `back at 09:00`; 1–6 →
   `back Tue 09:00`; 7 or more → `back Dec 10`. English names (the UI is English); the time `HH:mm` on a 24-hour
   device, `h:mm AM` on a 12-hour one. Lowercase `back`; the row joins it to the reason with ` · `.

`vectors/returns.json` holds the cases (formats, reasons, the re-check walk as a verdict timeline); iOS
(`RelevanceReturn`, `RelevanceEngine.returnLabel`) and Android test against it.

## 6. Pinned semantics (design §3.7), and where they are tested

| # | Rule | Vectors (`operators.json` group) |
|---|---|---|
| 1 | Rounding half up toward +∞, exact at 0.49999999999999994 | `rounding` |
| 2 | Numbers in reasons: at most one decimal, no exponent, -0 as 0 | spec `reason-numbers` |
| 3 | Booleans are not numbers | `types` |
| 4 | Absent equals null, missing arguments too | `types` |
| 5 | Event order (t, id); last = greatest | `events` |
| 6 | Horizons are whole milliseconds, rounded up | `horizons`, spec `until-is-whole-ms` |
| 7 | Strings compare by Unicode scalar value; length counts scalars | `strings` |
| 8 | No `pow`; sums fold left to right | `lists`, `errors` |
| 9 | A `let` may share a function's name; only built-in variable names are refused | `names` |
| 10 | One step budget per verdict | `errors`, spec `error-rule-skipped` |
| 11 | JSON numbers from their text | `arithmetic` `float-sum` |
| 12 | Structural equality | `equality` |
| 13 | `score()` adds its parts in a fixed order | `rank` |
| 14 | Names are plain keys | `names` |
| — | Non-finite results are null | `arithmetic` `overflow` |
| — | Daylight saving caps calendar horizons | `zones` |
| — | Task liveness (30 min, `stale_after`), `task().since` moves | `tasks` |

**Changes from the design study's reference (relex.js):** horizons are `ceil`ed (36 meds-refill vectors moved by
under a millisecond); `task()` has the liveness rule and a moving `since` (the coffee and task-progress vectors; the
catalog's research task now sends `stale_after: 2h`, a bot's long job); `decay()` is gone; a `let` may be named like a
function; maps compare structurally; strings compare by scalar value; `round(x, d)` is exact half-up; `tz` (IANA)
with daylight-saving caps; `task()` gives `at` (not `t`); non-finite numbers are null; `get` on a list takes only an
integral index (no `.length`).

## 7. Sync: the server plugin (0.13.1) and the files

All routes are under `/plugins/org.relaychat.browser`. Target keys everywhere: `widget:<app>/<widget>`,
`app:<app>`, `hub:<bot user id>.<slug>` (a bot sees its own Hub targets as `hub:<slug>`).

**Where a spec lives.** An app's `relevance.lock.json` (in each version, beside `relay.json` and the source
`relevance.json`; the version's info in `GET /v1/apps` carries `relevance: {source_sha256, compiler, widgets: [ids],
icon?}`):

```json
{ "v": 1, "ir": 1, "compiler": "relex-py/1.0.0", "source_sha256": "<sha256 of relevance.json's bytes>",
  "widgets": { "<widget id>": { "hash": "<16 hex>", "spec": {compiled spec, §4} } },
  "icon": { "hash": "…", "spec": {…} } }
```

The push is refused (`400 bad_relevance`) for a lock that is not valid, not compiled from the pushed
`relevance.json`, names a widget `relay.json` does not declare, or a `relevance.json` without a lock. A Hub widget's
`relevance` (≤ 8 KB) is a compiled spec (validated when it has `v` or `rules`; other objects are 0.13.0's opaque
hints and devices treat them as no spec). A bot's scenes: `PUT /v1/hub/scenes {user_id, channel_id, scenes: compiled
| null}`; `GET /v1/hub` (person) carries `scenes: {<bot>: compiled}`, the bot's `GET /v1/hub?user_id=` its own
`scenes`; the event is `hub_changed {bot, kind: "scenes", rev}`.

**The event log** (KV `appevents:<app>`, shared with the task lifecycle events of `relay/widget-tasks`):

```
POST /v1/apps/{id}/events  {device: "<device id>", events: [{id, t, type, widget?, props?}]}   (≤ 50)
  → {ok, seq, accepted: [ids], duplicates: [ids], rejected: [{id, error: bad_id|bad_type|bad_widget|bad_props|too_old, detail}]}
GET  /v1/apps/{id}/events?after=<seq>  → {app, seq, events: [{id, t, type, widget?, props?, device, seq}], reset, server_time}
```

Ids `[A-Za-z0-9_.:-]{1,80}` (a device mints `<device>:<uuid>`; idempotent: a known id is a duplicate); `type`
`[A-Za-z0-9_.:-]{1,64}`; `props` an object ≤ 256 bytes; `t` the device's ms (absent: the server's), clamped to the
server's time when more than 5 minutes ahead, refused when older than 90 days. The log keeps 500 events within 90
days; `seq` is the server's arrival order. `reset: true`: the device's `after` is not in the log any more; it replaces
its copy. The person (their device id; `"bot"` and `"server"` are reserved) or the app's bot (recorded as device
`"bot"`) may post and read; the plugin's own events (task lifecycle) are device `"server"`. `shown`, `tap`, `open`,
`action` are refused (engagement travels as counters), and a bot may not post `snooze` or `dismiss`. Events the
plugin appends itself (task lifecycle) may carry props larger than 256 bytes. Then `WS app_changed {app, kind: "events", seq}`.

Devices write these types themselves: `relay.event` types from the page; `snooze` (`widget`, `props.until`) and
`dismiss` (`widget`) for the person's choices about an app widget; never `shown`/`tap`/`open`/`action` (engagement
travels as counters).

**State** (KV `appstate:<app>`, 32 KB, 4 KB per value):

```
GET    /v1/apps/{id}/state              → {etag, items: {key: {value, t, device}}}
PUT    /v1/apps/{id}/state/{key}  {value, t?, device}  → {ok, applied, key, etag, item}
DELETE /v1/apps/{id}/state/{key}?t=&device=            (a tombstone: value null)
```

Last write wins per key by `(t, device)` (a tie goes to the larger device id); `applied: false` returns the item that
won. A deleted key stays as a null for a week, then goes. `WS app_changed {app, kind: "state", state_etag, key}`. `ctx.state` is `{key: value}` without the nulls.

**The person's synced choices** (KV `relp:<user>`):

```
PUT /v1/relevance/person {device (required), targets: {"<target>": {snoozed_until?: ms|null, show_less?: 0..3, t}}}
  → {ok, person: {rev, targets: {"<target>": {snoozed_until?, show_less?, t, device}}}}
```

Merged per target, the later `t` wins (fields absent from a write keep their value, `null` clears one); a cleared
target keeps its `t` for 30 days so a delayed older write cannot bring it back; reads leave out ended snoozes and
cleared targets. `WS relevance_changed {kind: "person", rev}`. Pins and "show now" are per device
(only reported). The device feeds `ctx.person = {pinned, hidden, less: show_less, snoozed_until}`.

**A device's report** (debounced 5 s; KV `relrep:<user>` for eight devices, `relc:<user>:<device>` for 30 days of
counters):

```json
PUT /v1/relevance/device
{ "device": {"id": "…", "name": "iPhone 18 Pro", "form": "phone", "platform": "ios", "tz": "Europe/Moscow"},
  "engine": {"ir": 1, "version": "1.0"},
  "verdicts": {"<target>": {"show", "by", "rule", "priority", "size", "reason", "until", "error"}},
  "pins": ["<target>"], "shown_now": {"<target>": until}, "flapping": ["<target>"],
  "counters": {"<target>": {"days": {"2026-12-05": {"seen": 3, "used": 1}}, "last_seen": ms, "last_used": ms}} }
→ {ok, server_time, rejected: [{target, error}]}
```

A bad target (not a target key, a verdict that is not `{show: boolean, …}`) is left out and named in `rejected`; the
rest is kept (`ok: false` then). Numbers are clamped: `priority` to 0–100, instants (`until`, `shown_now`,
`last_seen`, `last_used`) to whole ms in [0, 2^53], counts to [0, 10^6]; floats are accepted. Days are the device's
local dates. A changed counter set sends `WS relevance_changed {kind: "counters", device}`.
`GET /v1/relevance` (the person) → `{apps: {<app>: {events_seq, state_etag}}, person, devices: [{device, reported_at,
pins, counters}], server_time}`: a device compares `events_seq` / `state_etag` with its own to pull, and adds the
other devices' counters to its own impressions (as `shown`/`tap` events at each day's last instant) for
`seen_count()` and the rest. `GET /v1/relevance?user_id=` (a bot) → `{targets: [{target, devices: [{device, name,
form, show, by, rule, priority, size, reason, until, pinned, shown_now_until?, flapping?, error?, reported_at}],
person: {show_less, snoozed_until}, engagement_14d: {seen, used}}], devices: [{device (id), name, form, platform, tz,
engine, reported_at}]}` with only that bot's targets; a bot with no app and no Hub widget for the person gets empty
lists. A layout revision (`PUT /v1/layout`) that hides a pinned tile answers a warning; the device
keeps it shown.

## 8. Verification commands (plugin 0.13.1, design §6.5)

Two v2 commands (`POST /v2/commands`, the same records, ack, result and claim rules as `widget_snapshot`), and a
`face` argument for `widget_snapshot`. Each command needs a device feature of the same name in the ack
(`relevance_explain`, `relevance_snapshot`; `face` needs `widget_snapshot_face`): a device without it is refused the
claim, and with no device that has it the command ends `unsupported`. Both commands are **bot-only and about the bot's
own targets**: the plugin checks that before sending, rewrites a Hub target to the person-side key and adds `bot` (the
bot's user id) to `args`. Nothing either command does is written to the real log, state, counters or report, and
nothing on the screen changes: hypothetical inputs are evaluated in memory and thrown away. Times are ms (Hermes turns
"+2d" or ISO text into ms before sending).

### `with`: hypothetical inputs (both commands)

```json
"with": { "events": [ {"app": "coffee", "type": "buy-beans.done", "widget": null, "props": {"grams": 1000}, "at": 1796451180000} ],
          "data":   [ {"app": "coffee", "key": "order", "value": {"id": "A1"}, "at": 1796451180000},
                      {"hub": "weather", "value": {"rain": 0.7}} ],
          "state":  [ {"app": "coffee", "key": "list_count", "value": 6} ] }
```

Each list at most 50 items. `app` must be one of the bot's apps for the person, `hub` one of its Hub widgets (its
data is replaced whole). `at` defaults to the command's `at`. Events are appended to that app's log (with ids the device
makes up), data keys and state keys replaced; an item for another bot's app or widget is refused by the plugin.

### `relevance_explain`

```
args (from the bot)   {target: "widget:<app>/<widget>" | "app:<app>" | "hub:<slug>", at?, surface?, with?}
args (to the device)  {target: "widget:<app>/<widget>" | "app:<app>" | "hub:<bot>.<slug>", at?, surface?, with?, bot}
```

Refused by the plugin: `400 bad_args` (no target, a surface other than apps/hub, `at` not a number, a bad `with`),
`404 unknown_target` (not one of the bot's apps or Hub widgets for this person, also inside `with`).

The device evaluates the target as it would at `at` (default now; `surface` default `hub` for a Hub target, else
`apps`) with its real inputs plus `with`, the person's choices and its own pins, and answers (no picture):

```json
{ "ok": true, "target": "widget:coffee/buy", "at": 1796450400000, "surface": "apps",
  "device": {"id": "…", "name": "iPhone 18 Pro", "form": "phone", "platform": "ios", "tz": "Europe/Moscow"},
  "engine": {"ir": 1, "version": "1.0"},
  "spec": "9c1f0a2b3c4d5e6f" | "none" | "fails open: <why>",
  "verdict": {"show": false, "by": "rule", "rule": "stocked", "face": "stocked", "priority": 50, "size": null,
              "reason": "About 19 days of beans left", "until": 1798900800000, "reason_until": null, "error": null},
  "lets":  {"days_left": {"value": 19.3, "until": null}, "broken": {"error": "…", "code": "budget"}},
  "rules": [ {"rule": "confirm", "do": "show", "matched": false, "value": false, "until": null},
             {"rule": "stocked", "do": "hide", "matched": true, "value": true, "until": 1798900800000},
             {"rule": "boom", "do": "show", "error": "the expression is too expensive (step budget)", "code": "budget"} ],
  "person": {"pinned": false, "hidden": false, "less": 0, "snoozed_until": null, "shown_now_until": null},
  "inputs": {"events_seq": 41, "events": 37, "last_events": [{"t": 1796451180000, "type": "buy-beans.done"}],
             "data_keys": ["order"], "data_etag": "d…", "state": {"list_count": 6}, "state_etag": "s…", "tz": "Europe/Moscow"},
  "composition": {"surface": "apps", "section": "promoted" | "normal" | "demoted" | "pinned" | "smart" | "more", "position": 3} }
```

`spec` is the target's compiled spec hash (the lock's `hash`), `"none"` without a spec, or why it fails open. `rules`
is the evaluation trace (SPEC §4 step 1: every rule looked at, up to the one that matched); `lets` the lets evaluated
on the way. `last_events` at most the last 10. `composition` is where the target sits on that surface (position from 0
among the visible tiles; absent when hidden). Device errors: `{ok: false, error: "not_found" | "bad_args", detail}`.

### `relevance_snapshot`

```
args (from the bot)   {surface: "apps" | "hub", at?, theme?: "light" | "dark", with?}
args (to the device)  the same, plus bot
```

Refused by the plugin: `400 bad_args`, `404 unknown_target` (inside `with`), `404 no_targets` (the bot has no app and no
Hub widget for this person).

The device composes the surface offscreen **as it would be at `at`** (default now) with its real inputs plus `with`,
its pins and the person's choices, at its own size, and renders it: the Apps grid, or the Hub panel as it opens. The
bot's widgets are drawn with their face at `at`. **Only the bot's own tiles are drawn**: every other tile (another
bot's, the Browser, an app of the person) is a grey placeholder of its size, so the picture shows positions without
anyone else's content. Answer:

```json
{ "ok": true, "rendered_on": "phone" | "tablet", "image_base64": "…", "image_mime": "image/png",
  "surface": "hub", "at": 1796450400000, "theme": "light", "device": {…as above…},
  "tiles": [ {"target": "hub:<bot>.weather", "mine": true, "position": 0, "size": "m", "section": "smart",
              "priority": 84, "reason": "Rain is likely within three hours", "promoted": true, "pinned": false},
             {"target": null, "mine": false, "position": 1, "size": "s"} ],
  "more": [ {"target": "hub:<bot>.commute", "priority": 55, "size": "s"} ],
  "hidden": [ {"target": "hub:<bot>.meeting", "by": "scene", "reason": "Not part of Morning", "until": 1798900800000} ],
  "verdicts": {"hub:<bot>.weather": {…verdict…}},
  "scene": {"id": "morning", "name": "Morning"},
  "units": {"used": 5, "capacity": 6}, "total_ms": 812 }
```

`tiles` in display order (Apps: `section` promoted | normal | demoted | pinned; Hub: pinned | smart). A placeholder
for the Browser or an app icon of the person's has `size: "icon"`. `more`, `scene`
and `units` are the Hub's. `more`, `hidden` and `verdicts` list only the bot's targets; `target` is the person-side
key. Device errors: `{ok: false, error: "render_failed" | "bad_args", detail}`.

### `widget_snapshot` with `face`

`widget_snapshot {app, widget, face: "<name>", …}` renders the widget with `relay.widget.relevance = {show: true, rule,
face, priority, size, reason, by: "face"}` from the rule whose `face` (or id) is that name, its priority, size and
reason evaluated now. The report echoes `face`; a spec with no such face answers `bad_args`. Needs the device feature
`widget_snapshot_face` (the plugin routes it to such a device only).

Hermes (`relay_relevance(action: "explain", device: true)`, `relay_relevance(action: "snapshot")` /
`relay_widget_snapshot(relevance_at, surface)`) falls back when no device answers: explain runs the Python reference
on the server's inputs; snapshot answers the composed line-up of the bot's own tiles as text (no Mac picture).
