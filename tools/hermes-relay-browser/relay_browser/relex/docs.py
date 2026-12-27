"""The skill reference skills/relay/references/relevance.md, generated from library.json, the recipes and the
catalog so it cannot drift from the code (python3 -m relay_browser.relex.docs --write; a test checks it)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

from . import library as L
from .recipes import RECIPES

HERE = Path(__file__).resolve()
CATALOG = HERE.parents[4] / "infra" / "relay-browser" / "relevance" / "catalog.json"
TARGET = HERE.parents[2] / "skills" / "relay" / "references" / "relevance.md"

INTRO = """# Relevance: when your widgets show, and how high they rank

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
"""

OUTRO = """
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
"""


def _names():
    rows = ["| Name | Value | Changes at |", "|---|---|---|"]
    for name, n in L.NAMES.items():
        rows.append("| `%s` | %s | %s |" % (name, n.get("doc", ""), n.get("changes", "")))
    return "\n".join(rows)


def _functions():
    groups = {}
    for name, f in L.FUNCS.items():
        groups.setdefault(f.get("group", "Other"), []).append((name, f))
    rows = ["| Group | Function | Meaning | Example |", "|---|---|---|---|"]
    for group, items in groups.items():
        for i, (name, f) in enumerate(items):
            args = ", ".join(f.get("args") or [])
            rows.append("| %s | `%s(%s)` | %s | `%s` |" % (group if i == 0 else "", name, args, f.get("doc", "").replace("|", "\\|"),
                                                         (f.get("example") or "").replace("|", "\\|")))
    return "\n".join(rows)


def _recipes():
    rows = ["| Recipe | Parameters |", "|---|---|"]
    for name, (_fn, params) in RECIPES.items():
        rows.append("| `%s` | %s |" % (name, params))
    return "\n".join(rows)


def _examples(catalog):
    out = []
    for s in catalog["scenarios"]:
        spec = json.dumps(s["spec"], ensure_ascii=False, indent=1)
        out.append("### %s\n\n%s\n\n```json\n%s\n```\n" % (s["title"], s["behaviour"], spec))
    return "\n".join(out)


def reference() -> str:
    catalog = json.loads(CATALOG.read_text(encoding="utf-8"))
    parts = [INTRO,
             "### What an expression can read\n\n" + _names() + "\n",
             "### Functions\n\n" + _functions() + "\n\n`day()` and `ago()` make words for reasons only. There is no `pow`. "
             "Weekdays are `" + "`, `".join(L.WEEKDAYS) + "`; dayparts `night` 0–6, `morning` 6–12, `afternoon` 12–18, `evening` 18–24.\n",
             "## Recipes\n\nA recipe is a preset the checker expands into rules: `{\"recipe\": \"cooldown\", \"after\": \"drank\", \"for\": \"90m\"}`. "
             "`check` shows the expansion. To change one, write the rules instead (the recipe is a starting point, not a "
             "second format).\n\n" + _recipes() + "\n",
             OUTRO,
             "## Worked examples (the catalog; each runs in the tests)\n\n" + _examples(catalog)]
    return "\n".join(parts).rstrip() + "\n"


def main(argv) -> int:
    text = reference()
    if "--write" in argv:
        TARGET.write_text(text, encoding="utf-8")
        print("wrote", TARGET, len(text) // 1024, "KB")
        return 0
    if not TARGET.exists() or TARGET.read_text(encoding="utf-8") != text:
        print("out of date (run with --write):", TARGET)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
