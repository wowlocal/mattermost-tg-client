# Relevance: when your widgets show, and how high they rank

A widget that is useful only some of the time gets a **relevance spec**: ordered rules that decide, on each of the
person's devices and without you, whether it shows, how high it ranks, at what size, and the one line that says why.
The devices evaluate it themselves (offline too) and recheck exactly when the answer can change. **A widget with no
spec is always shown**: write one only when the widget is useful some of the time.

## The loop

1. Write the spec in the app folder's `relevance.json`: `{"widgets": {"<widget id>": spec}, "icon": spec?}` (or
   `relay_relevance(action: "set", app, widget, spec | recipe + params)`, which writes, checks and pushes).
2. `relay_relevance(action: "check", app)` until clean. Its messages say exactly what to change; nothing is sent.
3. `relay_relevance(action: "simulate", app, widget, days, events, data, expect)` until every expectation passes.
   It starts from the app's real data, state and log (`empty: true` for none), and answers the transitions:
   `Sat 05 Dec 09:13  hide  50  ordered  Ordered: arriving Tue`. A spec can pass the checker and still do the wrong
   thing; only a run with expectations catches that.
4. `relay_app_push`: it compiles `relevance.json` into `relevance.lock.json` (refused on errors).
5. Later, `relay_relevance(action: "get")`: each device's live verdict, and what the person pinned ("Always Show"),
   snoozed or asked to see less of. A pin means they want it there; "show less" means back off; `flapping` means
   your conditions need a margin. `explain` (target, at?) shows why a widget is shown or hidden, rule by rule.

## A spec

```json
{
  "let":   { "days_left": "runout_in('beans') / 1d" },
  "track": { "beans": { "kind": "stock", "add": { "on": "buy-beans.done", "amount": "grams", "default": 1000 },
                        "rate": { "per_day": 36, "learn": true } } },
  "rules": [
    { "id": "stocked", "when": "days_left > 4", "do": "hide", "reason": "About {ago(runout_in('beans'))} of beans left" },
    { "id": "low", "when": "days_left <= 4", "priority": "scale(days_left, 4, 0, 60, 90)",
      "reason": "Beans run out in about {ago(runout_in('beans'))}" }
  ],
  "otherwise": { "do": "show", "reason": "No purchase on record yet" }
}
```

- **Rules run top to bottom; the first whose `when` is true wins** and gives the whole outcome. None: `otherwise`
  (default: shown, priority 50).
- `do`: `show` (default) or `hide`. A hidden widget is listed under "Hidden for now" with its `reason`: **say when it
  comes back** ("Back on Monday at 07:00", "About 19 days of beans left").
- `priority` (a number or an expression): **50 normal, 70+ promoted** (the front of the Apps tab, first in the Hub),
  **30 or less last**, **90+ only for something that needs the person now** (a task waiting for their OK). Every bot
  shares this scale; `score({urgency, value, habit, freshness})` puts several factors on it.
- `size`: `s`, `m` or `l`, among the widget's declared sizes. `face`: the name the widget's page gets
  (`relay.widget.relevance.face`, default the rule's id) so it can draw differently per state ("Buy" / "Ordering…" /
  "Arriving Tue"). `reason`: one short line with `{expressions}`, read out of context (a menu title, the Hub hint):
  clear on its own, no sensitive figures. `recheck`: rarely needed ("15m").
- `let` names an expression used in several places. `group` `{id, pick: "first" | "best", max, order}` shows only
  `max` of a bot's widgets that share the id (an onboarding chain: `pick: "first"`).
- **The person comes first**: their pin, "Hide for Now" (a snooze) and "Show Less Like This" beat your rules. You do
  not write rules for them. A failed rule never hides a widget.

## Expressions (Relex)

C-like: `|| && !`, `== != < <= > >=`, `+ - * / %`, `a ? b : c`, `a ?? b` (b when a is null), `x in [a, b]`,
`data.order.id`, `data.list[0]`. Strings in single or double quotes. No statements, no assignments, no loops.

- **Time is milliseconds: write durations with a unit**: `90m`, `6h`, `3d`, `2w`, `30s`. `since('x') > 3` is 3 ms.
- **A missing value is null, never an error.** Arithmetic with null is null; `<`, `>` with null is false; `!null` is
  true. Default with `??`: `(since('drank') ?? 99d) > 90m`. `has(x)`: not null.
- Comparisons do not chain: `a <= x && x <= b`, or `between(x, a, b)`. Only `true` is true (no truthy numbers).

### What an expression can read

| Name | Value | Changes at |
|---|---|---|
| `now` | ms since the epoch | continuously |
| `hour` | the local hour, 0 to 23 | the hour |
| `minute` | the local minute, 0 to 59 | the minute |
| `minutes` | minutes since local midnight (moves with time) | continuously |
| `weekday` | "mon" … "sun" | local midnight |
| `is_weekend` | Saturday or Sunday | local midnight |
| `daypart` | "night" 0–6, "morning" 6–12, "afternoon" 12–18, "evening" 18–24 | 0, 6, 12, 18 |
| `today` | the local date, "2026-12-05" | local midnight |
| `month` | 1 to 12 | local midnight |
| `day_of_month` | 1 to 31 | local midnight |
| `data` | the app's pushed data, by key (a Hub widget: its data) | a push |
| `state` | the app's synced state | a write |
| `device` | {form: phone|tablet, platform: ios|android, id, size_class} | never, or rotation |
| `surface` | "apps" or "hub": where this evaluation is for | per evaluation |
| `place` | the saved place the device is at, or null | a place change |
| `online` | the device has a connection | connectivity |
| `tasks` | {running, needs_you, failed}: counts over this app's tasks | a task event |
| `self` | {size, pinned, shown_at} of this widget | — |

### Functions

| Group | Function | Meaning | Example |
|---|---|---|---|
| Time | `time_between(clock, clock)` | the local clock is in the window [from, to); may wrap midnight | `time_between('07:00', '09:30')` |
|  | `date_between(date, date)` | a month-day window (wraps the year) or two ISO dates, inclusive | `date_between('12-01', '03-31')` |
|  | `days_until(date)` | days until that local date (moves with time), negative after | `days_until('2026-12-20')` |
| Events | `since(event)` | ms since the last such event; null if never | `since('bought') > 3d` |
|  | `happened(event, duration)` | the event happened ever, or within the window | `happened('report_opened', 7d)` |
|  | `count(event, duration)` | how many such events, ever or within the window | `count('drank', 1d)` |
|  | `sum(event, string, duration)` | the sum of a numeric prop over such events, ever or within the window | `sum('spent', 'amount', 30d)` |
|  | `last(event)` | the last such event's props, plus .t; null if never | `last('counted').grams` |
| Engagement | `seen_count(duration)` | times this widget was on screen, ever or within the window | `seen_count(7d)` |
|  | `used_count(duration)` | taps, opens and actions on this widget | `used_count(14d)` |
|  | `ignored_count()` | times seen since it was last used | `ignored_count() >= 8` |
|  | `since_used()` | ms since the last use; null if never | `(since_used() ?? 365d) > 30d` |
|  | `dismissed(duration)` | the person dismissed this widget, ever or within the window | `dismissed(7d)` |
|  | `snoozed()` | a snooze ("remind me later") is active | `snoozed()` |
| Stock | `stock(track)` | the estimated level of a tracked stock now | `stock('beans') <= 0` |
|  | `rate(track)` | units used per day | `rate('beans')` |
|  | `runout_in(track)` | ms until the stock is empty | `runout_in('beans') < 4d` |
|  | `runout_at(track)` | the instant the stock is empty | `day(runout_at('beans'))` |
| Freshness | `age(datakey)` | ms since the data key was pushed; null if never | `age('metrics') > 6h` |
|  | `stale(datakey, duration)` | the data key is older than the duration (or was never pushed) | `stale('metrics', 6h)` |
|  | `fresh(datakey, duration)` | the data key was pushed within the duration | `fresh('digest', 4h)` |
| Other | `has(any)` | the value exists and is not null | `has(data.order.delivery_at)` |
| Tasks | `task(task)` | {state, since, at, result}; state is running, needs_you, done, failed, cancelled or null; since moves with time | `task('buy-beans').state == 'needs_you'` |
|  | `task_active(task)` | the task is running or needs the person | `task_active('research')` |
| Other widgets | `visible(widget)` | another widget of the app (or "app/widget" of the same bot) is shown now | `!visible('start')` |
| Place | `at(place)` | the device is at that saved place | `at('shop')` |
| Numbers | `between(number, number, number)` | lo <= x <= hi | `between(now, data.flight.dep - 24h, data.flight.arr)` |
|  | `min(number)` | the smallest; null if any is not a number | `min(a, b)` |
|  | `max(number)` | the largest | `max(a, b)` |
|  | `abs(number)` | the absolute value | `abs(x)` |
|  | `round(number, number)` | half up toward +infinity, to digits decimals (an integer from -15 to 15, default 0) | `round(used * 100)` |
|  | `floor(number)` | rounded down | `floor(left)` |
|  | `ceil(number)` | rounded up | `ceil(to_trip)` |
|  | `clamp(number, number, number)` | x limited to [lo, hi] | `clamp(x, 0, 1)` |
|  | `scale(number, number, number, number, number)` | a linear map from [from_lo, from_hi] to [to_lo, to_hi], clamped | `scale(days_left, 4, 0, 60, 90)` |
| Lists | `avg(list)` | the mean of the numbers in a list (at most 500 items) | `avg(data.spend.history)` |
|  | `stddev(list)` | the sample standard deviation; null under two numbers | `stddev(data.spend.history)` |
|  | `zscore(number, list)` | (x - mean) / stddev of the list | `zscore(data.spend.today, data.spend.history) > 2` |
|  | `pct_change(number, number)` | (now - before) / \|before\| × 100 | `pct_change(data.price.now, data.price.week_ago) < -10` |
|  | `len(any)` | items in a list, keys in a map, Unicode scalars in a string | `len(data.list.items) > 0` |
| Rank | `score(map)` | {urgency, value, habit, freshness}, each 0..1, weights 40/25/20/15 over the parts given → 0..100 | `score({urgency: scale(days, 14, 0, 0, 1), value: 0.5})` |
| Wording | `day(instant)` | "today", "tomorrow", "Tue" (reasons only; localised by the device) | `Arriving {day(data.order.delivery_at)}` |
|  | `ago(duration)` | "3 days", "2 hours", "5 min" (reasons only; localised by the device) | `Done {ago(since('review_done'))} ago` |

`day()` and `ago()` make words for reasons only. There is no `pow`. Weekdays are `mon`, `tue`, `wed`, `thu`, `fri`, `sat`, `sun`; dayparts `night` 0–6, `morning` 6–12, `afternoon` 12–18, `evening` 18–24.

## Recipes

A recipe is a preset the checker expands into rules: `{"recipe": "cooldown", "after": "drank", "for": "90m"}`. `check` shows the expansion. To change one, write the rules instead (the recipe is a starting point, not a second format).

| Recipe | Parameters |
|---|---|
| `restock` | stock (a track), lead=4d, task?, eta_key? (a data path with the arrival time; the stock then counts purchases from their arrival) |
| `time_window` | from, to, weekdays? ("weekdays" | "weekend" | ["mon", …]), dates?, else=hide|normal, priority=75 |
| `cooldown` | after (event), for (duration), active? (["09:00", "21:00"]) |
| `dismissable` | for=7d, done_event? |
| `until_event` | from (event or data.<key>), until (event), linger? |
| `threshold` | value (expression), above | below, clear? + latch?, else=hide|normal |
| `fresh_only` | key, stale_after=6h, hide_after? |
| `new_until_seen` | key, max=4h |
| `chain` | group, order, done (event), after? (event) |
| `exclusive` | state_key, when_value=true |
| `fade_ignored` | after=8, rest=14d |
| `habit` | window=14d, dormant_after=30d |
| `deadline` | at (data.<path> or a date), window=14d, value? |
| `per_device` | form (phone | tablet), surface?, size? |
| `task_bound` | task, result_for=12h, failed_for=1d |
| `at_place` | place, else=hide|normal |
| `hub_only_around` | start, end (data paths), lead=30m |


## Events and tasks

The log is per app and synced to all the person's devices (500 events, 90 days).

- The app's page writes one: `relay.event("bought", {grams: 1000})` (props at most 256 bytes); the checker reads
  your code for these names.
- An agent task started with `relay.agent.task({name: "buy-beans", into: "order", …})` writes `buy-beans.started`,
  `buy-beans.needs_you`, `buy-beans.done` (props: the task's result, also in `data.order`), `buy-beans.failed` and
  `buy-beans.cancelled`. `task("buy-beans")` is `{state: running | needs_you | done | failed | cancelled | null,
  since, at, result}`; a running task with no event for 30 minutes reads as failed (`result.error: "stale"`).
- Your own long job (research on your Mac, a cron pipeline): post the same events yourself,
  `relay_relevance(action: "event", app, type: "research.started", props: {stale_after: 7200000})` (a job longer than
  30 minutes says how long it may stay silent), then `research.done` with the result.
- An order confirmed by email, a parcel delivered: `relay_relevance(action: "event", app, type, props)`.
- Built in, per widget: `shown`, `tap`, `open`, `action` (engagement), `dismiss` (the ✕), `snooze` (Later).
- `state`: a small synced key-value record the page writes with `relay.state.set(key, value)` (you:
  `relay_relevance(action: "state", app, key, value)`). Prefer events and data to state you keep by hand: a stock is
  derived from purchases; do not push a countdown.

## Stocks (`track`)

```json
"track": { "beans": { "kind": "stock",
  "add": { "on": "buy-beans.done", "amount": "grams", "default": 1000, "at": "delivery_at" },
  "set": { "on": "counted", "amount": "grams" },
  "rate": { "per_day": 36, "learn": true } } }
```

`add`: an event adds `amount` (a number, or the name of a prop, with `default`); `at` names a prop holding when the
goods arrive. **Set `at` whenever a purchase arrives later than it is made** (an order with a delivery date, a task
whose result says `delivery_at`): the stock then counts each bag from its arrival, and `learn` measures the pace from
one arrival to the next. Without it the days in transit count as consumption and the run-out comes early (the checker
warns about a task's `.done` without `at`). `set`: the person counted. Consumption is either `rate` (units per day; `learn: true` learns the pace
from the purchases) or `use` (`{"on": "brewed", "amount": 18}`: each event takes that much). Then
`stock('beans')`, `runout_in('beans') < 4d`, `rate('beans')`. With no purchase yet the stock is null: the rules fall
through to `otherwise`. Use `runout_in` / `runout_at` rather than working a run-out out from `rate()` and the last
purchase: they include what was left of the previous bag and deliveries still to come. `explain`, and every failed
expectation in `simulate`, show each stock's level, learned pace and run-out, and each `let`'s value, at that time.

## The Hub

- A Hub widget takes a spec in `relay_hub_post(…, relevance: spec)` (or `relay_relevance(action: "set", target:
  "hub:<slug>", spec)`). `surface` is `"hub"` there; an app widget's own spec also runs for the Hub with
  `surface == "hub"`, so one spec can hide it in Apps and show it in the Hub.
- The Hub is recomposed each time it opens: pins first, then visible widgets by priority into a few slots, the rest
  behind "more". A widget at priority 90+ also puts its reason in the hint beside "Chats": keep that for a task that
  needs the person.
- **"Show only when …" works**: `rules: [{when: "data.now == 1", do: "show"}], otherwise: {do: "hide"}` hides the card
  on every Hub surface, with the person's Smart Hub on or off (that switch only turns ranking off), and the card
  comes and goes by itself as its data changes (a live card's own checks too). `relay_hub_post` / `relay_hub_update`
  answer `visible: false` with `relevance: {rule, reason}` and `hidden_now` when your rules hide it at that moment:
  then do not tell the person it is on their Hub; say when it will appear.
- **Scenes** arrange your own Hub widgets together, only when they form sets:
  `relay_relevance(action: "set", target: "hub", scenes: [{id: "morning", name: "Morning", when: "daypart == 'morning'
  && !is_weekend", priority: 72, slots: [{widget: "weather", size: "m"}, {widget: "commute"}]}])`. `data.<slug>` in a
  scene is that widget's data. Your other widgets hide while a scene is active (unless their own priority is 90+).

## Guidance

- Write a spec only for a widget that is useful some of the time; leave the rest without one.
- **Rank or visibility.** "Bring it up", "put it on top", "make it prominent", "push it higher" ask for priority:
  keep the widget shown the rest of the time (`otherwise: {"do": "show"}`, perhaps a lower priority) unless the person
  says to hide it. "Only when", "keep it out of", "hide" ask for visibility.
- **Simulate the person's situation, not only the new event.** Offline, and with `empty: true`, a run starts with no
  inputs: give the events and data that already existed (times before the start, `"-1d"`; a data item's `at` is when it
  was pushed, which `age()`, `fresh()` and `stale()` read) and then what happens next. When the person says what they
  saw at a time, reproduce that time first, then change the rules.
- An event type no rule reads changes nothing; `simulate` says so. The widget's own views are `shown` and its uses
  `tap`, `open`, `action`.
- Hide with a reason that says when it returns. Give thresholds a gap (show at 60%, clear at 30%) so a value near
  the line does not flap. Keep a fixed 95 for "the task needs you now".
- Read `get` before changing rules: a pin means the person wants it there; "show less" means back off.
- Reasons are read out of context (a menu title, the Hub hint): one thought, clear without the chat, no sensitive
  figures (a balance, a diagnosis).
- After three failed `set`s in a row, stop and ask the person what they want, or leave the widget always shown.

## Worked examples (the catalog; each runs in the tests)

### Buy coffee beans (the owner's case, with the agent task)

The Buy button launches an agent task. While it runs the tile says "Ordering…"; when it stops before payment the tile is promoted for the confirmation; a failure stays visible for two days. Once ordered, the tile leaves the Apps tab ("Ordered: arriving Tue" under Hidden for now) and the same widget in the Hub shows "Arriving Tue" until the delivery. After the delivery it is hidden everywhere. It comes back when the forecast says four days of beans are left, and climbs as the day gets closer.

```json
{
 "track": {
  "beans": {
   "kind": "stock",
   "unit": "g",
   "add": {
    "on": "buy-beans.done",
    "amount": "grams",
    "default": 1000,
    "at": "delivery_at"
   },
   "rate": {
    "per_day": 36,
    "learn": true
   }
  }
 },
 "let": {
  "days_left": "runout_in('beans') / 1d",
  "order": "task('buy-beans')",
  "on_the_way": "has(data.order.delivery_at) && now < data.order.delivery_at"
 },
 "rules": [
  {
   "id": "confirm",
   "when": "order.state == 'needs_you'",
   "priority": 95,
   "size": "m",
   "reason": "The order is waiting for your OK"
  },
  {
   "id": "ordering",
   "when": "order.state == 'running'",
   "priority": 80,
   "reason": "Ordering beans…"
  },
  {
   "id": "failed",
   "when": "order.state == 'failed' && order.since < 2d",
   "priority": 75,
   "reason": "The order didn't go through"
  },
  {
   "id": "ordered",
   "when": "on_the_way && surface == 'apps'",
   "do": "hide",
   "reason": "Ordered: arriving {day(data.order.delivery_at)}"
  },
  {
   "id": "in_transit",
   "when": "on_the_way",
   "priority": 55,
   "size": "s",
   "reason": "Arriving {day(data.order.delivery_at)}"
  },
  {
   "id": "stocked",
   "when": "days_left > 4",
   "do": "hide",
   "reason": "About {ago(runout_in('beans'))} of beans left"
  },
  {
   "id": "empty",
   "when": "stock('beans') <= 0",
   "priority": 90,
   "reason": "The beans have run out"
  },
  {
   "id": "low",
   "when": "days_left <= 4",
   "priority": "scale(days_left, 4, 0, 60, 90)",
   "reason": "Beans run out in about {ago(runout_in('beans'))}"
  }
 ],
 "otherwise": {
  "do": "show",
  "reason": "No purchase on record yet"
 }
}
```

### Replace the water filter (counted uses)

Hidden while the filter has more than ten brews left; shown, and larger, when ten or fewer remain. Each brew logged from the coffee widget counts one use.

```json
{
 "track": {
  "filter": {
   "kind": "stock",
   "set": {
    "on": "filter_replaced",
    "amount": 60
   },
   "use": {
    "on": "brewed",
    "amount": 1
   }
  }
 },
 "rules": [
  {
   "id": "fine",
   "when": "stock('filter') > 10",
   "do": "hide",
   "reason": "{stock('filter')} brews left on this filter"
  },
  {
   "id": "soon",
   "when": "stock('filter') <= 10",
   "priority": 72,
   "size": "m",
   "reason": "Filter: {stock('filter')} brews left"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No filter on record"
 }
}
```

### Prescription refill, with "remind me later"

Appears in the Hub seven days before the pills run out. "Later" on the tile hides it until the next morning; it then returns with a higher priority, and near the end it is promoted.

```json
{
 "track": {
  "pills": {
   "kind": "stock",
   "add": {
    "on": "refilled",
    "amount": "pills",
    "default": 30
   },
   "rate": {
    "per_day": 1
   }
  }
 },
 "let": {
  "left": "runout_in('pills') / 1d"
 },
 "rules": [
  {
   "id": "plenty",
   "when": "left > 7",
   "do": "hide",
   "reason": "Pills for {floor(left)} more days"
  },
  {
   "id": "refill",
   "when": "left <= 7",
   "priority": "scale(left, 7, 1, 55, 92)",
   "reason": "Pills for {floor(left)} more days: time to refill"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No refill on record"
 }
}
```

### Commute on weekday mornings

Shown on weekdays from 07:00 to 09:30 and hidden the rest of the time. Hidden as soon as the phone is at work.

```json
{
 "rules": [
  {
   "id": "arrived",
   "when": "at('work')",
   "do": "hide",
   "reason": "You are at work"
  },
  {
   "id": "morning",
   "when": "!is_weekend && time_between('07:00', '09:30')",
   "priority": 78,
   "reason": "Weekday morning"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "Back on the next weekday at 07:00"
 }
}
```

### Evening wind-down (a window across midnight)

The sleep widget is promoted from 21:30 to 01:00 and sits at its usual place for the rest of the day.

```json
{
 "rules": [
  {
   "id": "evening",
   "when": "time_between('21:30', '01:00')",
   "priority": 74,
   "size": "m",
   "reason": "Time to wind down"
  }
 ],
 "otherwise": {
  "do": "show"
 }
}
```

### Seasonal: snow report in winter, and a dated deadline

Hidden outside 1 December to 31 March. In season it is shown; in the last ten days before the trip on 20 December it rises steadily to the top.

```json
{
 "let": {
  "to_trip": "days_until('2026-12-20')"
 },
 "rules": [
  {
   "id": "off_season",
   "when": "!date_between('12-01', '03-31')",
   "do": "hide",
   "reason": "Back on 1 December"
  },
  {
   "id": "trip_soon",
   "when": "between(to_trip, 0, 10)",
   "priority": "scale(to_trip, 10, 0, 55, 90)",
   "reason": "The trip is in {ceil(to_trip)} days"
  }
 ],
 "otherwise": {
  "do": "show"
 }
}
```

### Weekly review: due on Sunday evening, quiet for the week once done

Promoted from Sunday 17:00 until the review is done. Once done it hides for five days. If Sunday was missed it stays promoted on Monday.

```json
{
 "rules": [
  {
   "id": "done",
   "when": "since('review_done') < 5d",
   "do": "hide",
   "reason": "Done {ago(since('review_done'))} ago"
  },
  {
   "id": "due",
   "when": "(weekday == 'sun' && hour >= 17) || weekday == 'mon'",
   "priority": 82,
   "reason": "The weekly review is due"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "Due on Sunday at 17:00"
 }
}
```

### Drink water: a cooldown after each glass

Hidden for 90 minutes after a logged glass, and at night. Between 09:00 and 21:00 it returns and its priority grows the longer the last glass was ago.

```json
{
 "rules": [
  {
   "id": "night",
   "when": "!time_between('09:00', '21:00')",
   "do": "hide",
   "reason": "Back at 09:00"
  },
  {
   "id": "just_drank",
   "when": "since('drank') < 90m",
   "do": "hide",
   "reason": "Last glass {ago(since('drank'))} ago"
  },
  {
   "id": "thirsty",
   "when": "true",
   "priority": "scale(since('drank') ?? 4h, 90m, 4h, 45, 80)",
   "reason": "Time for a glass of water"
  }
 ]
}
```

### A suggestion the person dismissed stays away for a week

A "try the new report" tile. Dismissing it hides it for seven days; opening it once hides it for good.

```json
{
 "rules": [
  {
   "id": "seen_it",
   "when": "happened('report_opened')",
   "do": "hide",
   "reason": "You have opened the report"
  },
  {
   "id": "dismissed",
   "when": "dismissed(7d)",
   "do": "hide",
   "reason": "Dismissed; back in a week"
  }
 ],
 "otherwise": {
  "do": "show",
  "priority": 60
 }
}
```

### Parcel tracking: from shipped until a day after delivery

Appears in the Hub when the bot pushes a shipment, is promoted on the delivery day, stays a day after "delivered" and then hides.

```json
{
 "rules": [
  {
   "id": "gone",
   "when": "since('parcel_delivered') > 1d",
   "do": "hide",
   "reason": "Delivered"
  },
  {
   "id": "delivered",
   "when": "happened('parcel_delivered')",
   "do": "show",
   "priority": 40,
   "reason": "Delivered {ago(since('parcel_delivered'))} ago"
  },
  {
   "id": "today",
   "when": "data.parcel.status == 'out_for_delivery'",
   "priority": 85,
   "size": "m",
   "reason": "Out for delivery today"
  },
  {
   "id": "moving",
   "when": "has(data.parcel.status)",
   "priority": 50,
   "reason": "Arriving {day(data.parcel.eta)}"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No parcel on the way"
 }
}
```

### Boarding pass: from a day before departure until two hours after landing

Hidden until 24 hours before departure. Then shown; within three hours of departure it becomes large and takes the top. Two hours after landing it hides.

```json
{
 "rules": [
  {
   "id": "boarding",
   "when": "between(now, data.flight.dep - 3h, data.flight.arr)",
   "priority": 96,
   "size": "l",
   "reason": "Departs {day(data.flight.dep)}"
  },
  {
   "id": "travel_day",
   "when": "between(now, data.flight.dep - 24h, data.flight.arr + 2h)",
   "priority": 70,
   "size": "m",
   "reason": "Flight {day(data.flight.dep)}"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No flight within a day"
 }
}
```

### Spending: quiet unless today is unusual or the budget is nearly gone

Hidden on ordinary days. Shown when today's spending is more than two standard deviations above the last 30 days, or when 85% of the month's budget is used; the fuller the budget, the higher it ranks.

```json
{
 "let": {
  "used": "data.spend.month / data.spend.budget"
 },
 "rules": [
  {
   "id": "over",
   "when": "used >= 0.85",
   "priority": "scale(used, 0.85, 1.1, 65, 95)",
   "reason": "{round(used * 100)}% of the month's budget is used"
  },
  {
   "id": "unusual",
   "when": "zscore(data.spend.today, data.spend.history) > 2",
   "priority": 72,
   "reason": "Today is well above your usual spending"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "Spending is in its usual range"
 }
}
```

### Umbrella: only when rain is likely soon

The weather tile is small and ordinary. When the chance of rain in the next three hours passes 60% it grows and is promoted; under 30% it returns (the gap stops it flapping around one threshold).

```json
{
 "rules": [
  {
   "id": "rain",
   "when": "data.weather.rain_3h >= 0.6 || (state.rain_alert == true && data.weather.rain_3h > 0.3)",
   "priority": 84,
   "size": "m",
   "reason": "Rain is likely within three hours"
  }
 ],
 "otherwise": {
  "do": "show",
  "priority": 45
 }
}
```

### A dashboard that goes stale steps back, then away

Normal while its data is under six hours old. After six hours it drops to the end of the tab with "No update for 7 hours". After two days without data it hides, and returns with the next push.

```json
{
 "rules": [
  {
   "id": "dead",
   "when": "stale('metrics', 2d)",
   "do": "hide",
   "reason": "No data for {ago(age('metrics'))}"
  },
  {
   "id": "stale",
   "when": "stale('metrics', 6h)",
   "priority": 20,
   "reason": "No update for {ago(age('metrics'))}"
  }
 ],
 "otherwise": {
  "do": "show"
 }
}
```

### A new digest is promoted until it is read, at most four hours

When the bot pushes a new digest the tile is promoted. It returns to normal once opened, or after four hours.

```json
{
 "rules": [
  {
   "id": "new",
   "when": "fresh('digest', 4h) && (since_used() ?? 365d) > age('digest')",
   "priority": 80,
   "reason": "New digest, {ago(age('digest'))} ago"
  }
 ],
 "otherwise": {
  "do": "show",
  "priority": 40
 }
}
```

### An onboarding chain: step two appears when step one is done

Three setup tiles in one group that shows one at a time. This is step two: hidden until step one is done, shown until it is done itself, never again after.

```json
{
 "group": {
  "id": "setup",
  "pick": "first",
  "max": 1,
  "order": 2
 },
 "rules": [
  {
   "id": "done",
   "when": "happened('setup_calendar_done')",
   "do": "hide",
   "reason": "Calendar connected"
  },
  {
   "id": "waiting",
   "when": "!happened('setup_account_done')",
   "do": "hide",
   "reason": "After: create the account"
  }
 ],
 "otherwise": {
  "do": "show",
  "priority": 75,
  "reason": "Next step: connect the calendar"
 }
}
```

### Two faces that exclude each other: "Start workout" and "Workout running"

This is the Start tile: hidden while a workout runs (the running tile shows in its place) and for six hours after one ends; otherwise shown. The running tile has the opposite rule on the same state key.

```json
{
 "rules": [
  {
   "id": "running",
   "when": "state.workout.active == true",
   "do": "hide",
   "reason": "A workout is running"
  },
  {
   "id": "rest",
   "when": "has(state.workout.ended_at) && now - state.workout.ended_at < 6h",
   "do": "hide",
   "reason": "You trained {ago(now - state.workout.ended_at)} ago"
  }
 ],
 "otherwise": {
  "do": "show"
 }
}
```

### A tile that is ignored fades away, and gets another chance later

Seen eight times without a tap, the tile hides for two weeks. It then returns once; one more ignored view hides it again. Any use resets the count.

```json
{
 "rules": [
  {
   "id": "ignored",
   "when": "ignored_count() >= 8 && since('shown') < 14d",
   "do": "hide",
   "reason": "You have not used it; back in two weeks"
  }
 ],
 "otherwise": {
  "do": "show"
 }
}
```

### Used often, ranked higher; unused for a month, last

The more the widget was used in the last two weeks, the higher it ranks (up to promoted at ten uses). Not used for 30 days, it goes to the end of the tab. It is never hidden.

```json
{
 "rules": [
  {
   "id": "dormant",
   "when": "(since_used() ?? 365d) > 30d",
   "priority": 15,
   "reason": "Not used for a month"
  },
  {
   "id": "habit",
   "when": "true",
   "priority": "scale(used_count(14d), 0, 10, 40, 80)"
  }
 ]
}
```

### One scale for every bot: score() from urgency, value and freshness

An invoice tile ranks by how close the due date is and how large the amount is, on the shared 0 to 100 scale, so it competes fairly with other bots' widgets for the Hub's slots.

```json
{
 "let": {
  "days": "(data.invoice.due - now) / 1d"
 },
 "rules": [
  {
   "id": "paid",
   "when": "happened('invoice_paid')",
   "do": "hide",
   "reason": "Paid"
  },
  {
   "id": "due",
   "when": "days <= 14",
   "priority": "score({urgency: scale(days, 14, 0, 0, 1), value: scale(data.invoice.amount, 0, 50000, 0.2, 1)})",
   "reason": "Due {day(data.invoice.due)}"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "Not due for two weeks"
 }
}
```

### Large on the iPad, small on the phone, absent from the phone's Hub

The team dashboard is large and promoted on a tablet during work hours, a small tile on the phone, and never in the phone's Hub.

```json
{
 "rules": [
  {
   "id": "phone_hub",
   "when": "device.form == 'phone' && surface == 'hub'",
   "do": "hide",
   "reason": "On the iPad and in Apps"
  },
  {
   "id": "desk",
   "when": "device.form == 'tablet' && !is_weekend && time_between('09:00', '19:00')",
   "priority": 76,
   "size": "l",
   "reason": "Work hours"
  },
  {
   "id": "phone",
   "when": "device.form == 'phone'",
   "size": "s"
  }
 ],
 "otherwise": {
  "do": "show",
  "size": "m"
 }
}
```

### A research task: progress while it runs, the result for half a day

Appears when the task starts. "Needs you" takes the top of the Hub; a failure stays a day; the finished result is promoted until opened, at most twelve hours. Then the tile hides.

```json
{
 "let": {
  "t": "task('research')"
 },
 "rules": [
  {
   "id": "needs_you",
   "when": "t.state == 'needs_you'",
   "priority": 97,
   "size": "m",
   "reason": "The research needs your answer"
  },
  {
   "id": "running",
   "when": "t.state == 'running'",
   "priority": 66,
   "reason": "Researching, {ago(t.since)} so far"
  },
  {
   "id": "failed",
   "when": "t.state == 'failed' && t.since < 1d",
   "priority": 70,
   "reason": "The research stopped"
  },
  {
   "id": "ready",
   "when": "t.state == 'done' && t.since < 12h && (since_used() ?? 365d) > t.since",
   "priority": 82,
   "reason": "The report is ready"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No research running"
 }
}
```

### The shopping list at the shop

With items on the list, the tile is promoted and large while the phone is at a saved shop; elsewhere it is an ordinary small tile. With an empty list it hides.

```json
{
 "rules": [
  {
   "id": "empty",
   "when": "(state.list_count ?? 0) == 0",
   "do": "hide",
   "reason": "The list is empty"
  },
  {
   "id": "at_shop",
   "when": "at('shop')",
   "priority": 90,
   "size": "m",
   "reason": "You are at the shop: {state.list_count} items"
  }
 ],
 "otherwise": {
  "do": "show",
  "priority": 50,
  "size": "s"
 }
}
```

### Next meeting: in the Hub only around the meeting

Enters the Hub 30 minutes before a meeting, takes the top five minutes before, leaves when it ends. Between meetings the Hub does not carry it; in Apps the agenda widget is always there.

```json
{
 "rules": [
  {
   "id": "apps",
   "when": "surface != 'hub'",
   "do": "show"
  },
  {
   "id": "now",
   "when": "between(now, data.next.start - 5m, data.next.end)",
   "priority": 93,
   "size": "m",
   "reason": "{data.next.title}"
  },
  {
   "id": "soon",
   "when": "between(now, data.next.start - 30m, data.next.start)",
   "priority": 74,
   "reason": "{data.next.title} in {ago(data.next.start - now)}"
  }
 ],
 "otherwise": {
  "do": "hide",
  "reason": "No meeting within half an hour"
 }
}
```
