"""The conformance vectors, generated from this reference (python3 -m relay_browser.relex.vectors --write).

    relevance/vectors/scenarios.json  every transition of every catalog scenario, the millisecond before it, and each
                                      expectation, per surface: {v, ir, tick_ms, specs, vectors: [{scenario, ctx, want}]}
    relevance/vectors/operators.json  every operator's and function's edge cases (SPEC.md §"Pinned semantics"):
                                      {v, ir, base, cases: [{id, group, src, ir, ctx, spec?, want: {value, until} |
                                      {error}}], specs: [{id, group, compiled, ctx, want: verdict fields}]}

A device evaluator passes when, for every case, its value equals ``want.value`` (structural; a boolean never equals
a number) and its horizon equals ``want.until`` (null: none); for a verdict, every field in ``want``. Vectors with
``"localised": true`` have reasons made with day() / ago(): their English is the canonical form, a device may skip
comparing ``reason`` when it localises. Without ``--write`` it checks that the committed files are current.
"""

from __future__ import annotations

import json
import math
import sys
from pathlib import Path

from .checker import compile_spec
from .evaluator import D, H, M, evaluate, evaluate_expr, jsonable
from .parser import parse
from .simulator import context_at, simulate

ROOT = Path(__file__).resolve().parents[4] / "infra" / "relay-browser" / "relevance"
VERDICT = ("show", "by", "priority", "size", "rule", "reason", "until", "reason_until")
T0 = 1796450400000  # Sat 2026-12-05 09:00 at UTC+3
DUR = {"s": 1000, "m": M, "h": H, "d": D}


def _localised(spec) -> bool:
    text = json.dumps(spec)
    return "day(" in text or "ago(" in text


def scenario_vectors(catalog: dict) -> dict:
    specs, vectors = {}, []
    for s in catalog["scenarios"]:
        res = compile_spec(s["spec"], s["known"])
        if not res["ok"]:
            raise SystemExit("%s does not compile: %s" % (s["id"], res["diagnostics"]))
        compiled = res["compiled"]
        specs[s["id"]] = compiled
        base, run = s["base"], s["run"]
        sim = simulate(compiled, base, run)
        times = {e["at"] for e in s["expect"]}
        for row in sim["timeline"]:
            times.add(row["t"])
            if row["t"] - 1 >= run["from"]:
                times.add(row["t"] - 1)
        surfaces = [base["surface"]] + sorted({e["surface"] for e in s["expect"] if e.get("surface")} - {base["surface"]})
        loc = _localised(s["spec"])
        for surface in surfaces:
            for t in sorted(times):
                ctx = context_at(base, run, t, surface)
                v = evaluate(compiled, ctx)
                vec = {"scenario": s["id"], "ctx": jsonable(ctx), "want": {k: v[k] for k in VERDICT}}
                if loc:
                    vec["localised"] = True
                vectors.append(vec)
    return {"v": 1, "ir": 1, "tick_ms": 5 * M, "generated_by": "relay_browser.relex (Python reference)",
            "specs": jsonable(specs), "vectors": vectors}


# ---------- operator vectors ----------
# Each case: (id, group, src, ctx changes, extra) where extra may hold "lets", "track", "expect" (a value asserted
# by hand: the generator refuses to write when the reference disagrees), "expect_until", "error".

def ev(t, typ, props=None, **kw):
    e = {"t": t, "type": typ}
    if props is not None:
        e["props"] = props
    e.update(kw)
    return e


BERLIN_SPRING = 1806195600000   # 2027-03-28 01:00 UTC: CET 02:00 -> CEST 03:00
BERLIN_AUTUMN = 1792890000000   # 2026-10-25 01:00 UTC: CEST 03:00 -> CET 02:00

CASES = [
    # --- rounding (§3.7 1) ---
    ("round-half-below", "rounding", "round(0.49999999999999994)", {}, {"expect": 0}),
    ("round-half", "rounding", "round(0.5)", {}, {"expect": 1}),
    ("round-neg-half", "rounding", "round(-0.5)", {}, {"expect": 0}),
    ("round-neg-1.5", "rounding", "round(-1.5)", {}, {"expect": -1}),
    ("round-2.5", "rounding", "round(2.5)", {}, {"expect": 3}),
    ("round-digits", "rounding", "round(2.345, 2)", {}, {}),
    ("round-neg-digits", "rounding", "round(1250, -2)", {}, {"expect": 1300}),
    ("round-neg-digits-2", "rounding", "round(1249.9, -2)", {}, {"expect": 1200}),
    ("round-bad-digits", "rounding", "round(2.5, 0.5)", {}, {"expect": None}),
    ("round-null", "rounding", "round(null)", {}, {"expect": None}),
    ("round-moving", "rounding", "round(since('a') / 1h)", {"events": [ev(T0 - 90 * M, "a")]}, {"expect": 2, "expect_until": T0 + 60 * M + 1}),
    ("floor-moving", "rounding", "floor(since('a') / 1h)", {"events": [ev(T0 - 90 * M, "a")]}, {"expect": 1, "expect_until": T0 + 30 * M + 1}),
    ("ceil-neg", "rounding", "ceil(-1.5)", {}, {"expect": -1}),
    ("ceil", "rounding", "ceil(1.2)", {}, {"expect": 2}),
    # --- booleans are not numbers (3), absent is null (4) ---
    ("bool-plus", "types", "true + 1", {}, {"expect": None}),
    ("bool-eq-one", "types", "true == 1", {}, {"expect": False}),
    ("bool-lt", "types", "1 < true", {}, {"expect": False}),
    ("bool-in-list", "types", "true in [1, 0]", {}, {"expect": False}),
    ("bool-not-truthy", "types", "1 && true", {}, {"expect": False}),
    ("not-null", "types", "!null", {}, {"expect": True}),
    ("null-lt", "types", "null < 1", {}, {"expect": False}),
    ("null-eq", "types", "null == null", {}, {"expect": True}),
    ("null-plus", "types", "data.missing + 1", {}, {"expect": None}),
    ("missing-path", "types", "data.a.b.c", {}, {"expect": None}),
    ("missing-eq-null", "types", "data.a == null", {}, {"expect": True}),
    ("has-missing", "types", "has(data.a)", {}, {"expect": False}),
    ("has-false", "types", "has(data.f)", {"data": {"f": False}}, {"expect": True}),
    ("count-no-window", "types", "count('x')", {"events": [ev(T0 - D, "x"), ev(T0 - 2 * D, "x")]}, {"expect": 2}),
    ("mixed-order", "types", "'a' < 1", {}, {"expect": False}),
    ("sum-bool-prop", "types", "sum('pay', 'n')", {"events": [ev(T0 - D, "pay", {"n": True}), ev(T0 - D, "pay", {"n": 2})]}, {"expect": 2}),
    # --- arithmetic ---
    ("div-zero", "arithmetic", "1 / 0", {}, {"expect": None}),
    ("mod-floored", "arithmetic", "-7 % 3", {}, {"expect": 2}),
    ("mod-floored-neg", "arithmetic", "7 % -3", {}, {"expect": -2}),
    ("mod-zero", "arithmetic", "7 % 0", {}, {"expect": None}),
    ("overflow", "arithmetic", "data.big * 10", {"data": {"big": 1e308}}, {"expect": None}),
    ("float-sum", "arithmetic", "data.a + data.b", {"data": {"a": 0.1, "b": 0.2}}, {"expect": 0.30000000000000004}),
    ("str-concat", "arithmetic", "'a' + 'b'", {}, {"expect": "ab"}),
    ("str-plus-num", "arithmetic", "'a' + 1", {}, {"expect": None}),
    ("neg", "arithmetic", "-data.n", {"data": {"n": 3}}, {"expect": -3}),
    ("neg-null", "arithmetic", "-data.n", {}, {"expect": None}),
    ("ternary", "arithmetic", "data.n > 2 ? 'big' : 'small'", {"data": {"n": 3}}, {"expect": "big"}),
    ("ternary-null-cond", "arithmetic", "data.n ? 'yes' : 'no'", {"data": {"n": 1}}, {"expect": "no"}),
    ("coalesce", "arithmetic", "data.n ?? 5", {}, {"expect": 5}),
    ("coalesce-false", "arithmetic", "data.f ?? 5", {"data": {"f": False}}, {"expect": False}),
    ("duration-literals", "arithmetic", "90m + 1h + 2d + 1w + 30s", {}, {"expect": 90 * M + H + 2 * D + 7 * D + 30000}),
    # --- strings by Unicode scalar value (7) ---
    ("str-cmp-scalar", "strings", "'\U0001F600' > 'ﬀ'", {}, {"expect": True}),
    ("str-cmp-latin", "strings", "'é' < 'z'", {}, {"expect": False}),
    ("str-len-scalars", "strings", "len('\U0001F600')", {}, {"expect": 1}),
    ("str-eq-not-canonical", "strings", "'é' == 'é'", {}, {"expect": False}),
    ("str-in", "strings", "'ee' in 'beets'", {}, {"expect": True}),
    # --- structural equality (12) and plain keys (14) ---
    ("eq-map", "equality", "{a: 1, b: [1, 2]} == data.m", {"data": {"m": {"b": [1, 2], "a": 1}}}, {"expect": True}),
    ("eq-map-diff", "equality", "{a: 1} == {a: 1, b: 2}", {}, {"expect": False}),
    ("eq-list-nested", "equality", "[1, [2, 'x']] == data.l", {"data": {"l": [1, [2, "x"]]}}, {"expect": True}),
    ("in-list-map", "equality", "{a: 1} in data.l", {"data": {"l": [{"a": 1}]}}, {"expect": True}),
    ("in-map-key", "equality", "'k' in data.m", {"data": {"m": {"k": None}}}, {"expect": True}),
    ("plain-key-constructor", "names", "data.constructor", {}, {"expect": None}),
    ("plain-key-in", "names", "'toString' in data", {}, {"expect": False}),
    ("plain-key-proto", "names", "data['__proto__'].x", {"data": {"__proto__": {"x": 1}}}, {"expect": 1}),
    ("list-index", "names", "data.l[1]", {"data": {"l": [10, 20]}}, {"expect": 20}),
    ("list-index-float", "names", "data.l[1.5]", {"data": {"l": [10, 20]}}, {"expect": None}),
    ("list-index-neg", "names", "data.l[-1]", {"data": {"l": [10, 20]}}, {"expect": None}),
    ("list-length-is-null", "names", "data.l.length", {"data": {"l": [10, 20]}}, {"expect": None}),
    ("map-number-key", "names", "data.m[3]", {"data": {"m": {"3": "three"}}}, {"expect": "three"}),
    ("let-function-name", "names", "fresh + 1", {}, {"lets": {"fresh": "2"}, "expect": 3}),
    ("let-constructor", "names", "constructor * 2", {}, {"lets": {"constructor": "21"}, "expect": 42}),
    # --- lists, folds (8, 13) ---
    ("avg-fold", "lists", "avg([0.1, 0.2, 0.3])", {}, {"expect": 0.20000000000000004}),
    ("avg-skips-non-numbers", "lists", "avg([1, 'x', null, true, 3])", {}, {"expect": 2}),
    ("avg-empty", "lists", "avg([])", {}, {"expect": None}),
    ("stddev-one", "lists", "stddev([5])", {}, {"expect": None}),
    ("stddev", "lists", "stddev([2, 4, 4, 4, 5, 5, 7, 9])", {}, {}),
    ("zscore", "lists", "zscore(9, [2, 4, 4, 4, 5, 5, 7, 9])", {}, {}),
    ("zscore-flat", "lists", "zscore(3, [3, 3, 3])", {}, {"expect": None}),
    ("pct-change", "lists", "pct_change(90, -100)", {}, {"expect": 190}),
    ("pct-change-zero", "lists", "pct_change(5, 0)", {}, {"expect": None}),
    ("len-map", "lists", "len({a: 1, b: 2})", {}, {"expect": 2}),
    ("len-number", "lists", "len(5)", {}, {"expect": None}),
    ("list-over-limit", "lists", "avg(data.l)", {"data": {"l": list(range(501))}}, {"expect": None}),
    ("score-order", "rank", "score({urgency: 0.1, value: 0.2, habit: 0.3, freshness: 0.7})", {}, {"expect": 26}),
    ("score-partial", "rank", "score({value: 0.5})", {}, {"expect": 50}),
    ("score-clamped", "rank", "score({urgency: 2, value: -1})", {}, {"expect": 62}),
    ("score-empty", "rank", "score({})", {}, {"expect": None}),
    # --- numbers ---
    ("min", "numbers", "min(3, 1, 2)", {}, {"expect": 1}),
    ("min-null", "numbers", "min(3, null)", {}, {"expect": None}),
    ("max-moving", "numbers", "max(since('a'), 2h)", {"events": [ev(T0 - H, "a")]}, {"expect": 2 * H, "expect_until": T0 + H + 1}),
    ("abs-moving", "numbers", "abs(since('a') - 2h)", {"events": [ev(T0 - H, "a")]}, {"expect": H, "expect_until": T0 + H + 1}),
    ("abs-at-zero", "numbers", "abs(since('a') - 2h) > 30m", {"events": [ev(T0 - 2 * H, "a")]}, {"expect": False, "expect_until": T0 + 30 * M + 1}),
    ("abs-at-zero-falling", "numbers", "abs(days_until('2026-12-06') - 0.625) > 0.5", {}, {"expect": False, "expect_until": T0 + 12 * H + 1}),
    ("scale-on-edge-moving-in", "numbers", "scale(since('a'), 1h, 3h, 0, 100) > 50", {"events": [ev(T0 - H, "a")]}, {"expect": False, "expect_until": T0 + H + 1}),
    ("crossing-now", "numbers", "floor(since('a') / 1h) >= 1", {"events": [ev(T0 - H, "a")]}, {"expect": True}),
    ("clamp", "numbers", "clamp(15, 0, 10)", {}, {"expect": 10}),
    ("scale", "numbers", "scale(2, 4, 0, 60, 90)", {}, {"expect": 75}),
    ("scale-clamped", "numbers", "scale(10, 4, 0, 60, 90)", {}, {"expect": 60}),
    ("scale-degenerate", "numbers", "scale(1, 2, 2, 0, 1)", {}, {"expect": None}),
    ("scale-moving", "numbers", "scale(since('a'), 0, 4h, 0, 100)", {"events": [ev(T0 - H, "a")]}, {"expect": 25, "expect_until": T0 + 3 * H + 1}),
    ("between", "numbers", "between(5, 5, 6)", {}, {"expect": True}),
    ("between-moving", "numbers", "between(now, data.s, data.e)", {"data": {"s": T0 - H, "e": T0 + H}}, {"expect": True, "expect_until": T0 + H + 1}),
    # --- time affine comparisons (6) ---
    ("since-cross", "horizons", "since('a') > 3d", {"events": [ev(T0 - D, "a")]}, {"expect": False, "expect_until": T0 + 2 * D + 1}),
    ("since-cross-ge", "horizons", "since('a') >= 3d", {"events": [ev(T0 - D, "a")]}, {"expect": False, "expect_until": T0 + 2 * D + 1}),
    ("since-never", "horizons", "since('a')", {}, {"expect": None}),
    ("now-vs-instant", "horizons", "now < data.at", {"data": {"at": T0 + 90 * M}}, {"expect": True, "expect_until": T0 + 90 * M + 1}),
    ("now-equal-instant", "horizons", "now == data.at", {"data": {"at": T0}}, {"expect": True, "expect_until": T0 + 1}),
    ("product-moving", "horizons", "since('a') * since('a') > 1", {"events": [ev(T0 - H, "a")]}, {"expect": True, "expect_until": T0 + 5 * M}),
    ("product-const", "horizons", "since('a') * 2 > 4h", {"events": [ev(T0 - H, "a")]}, {"expect": False, "expect_until": T0 + H + 1}),
    ("div-moving-divisor", "horizons", "1d / since('a') > 2", {"events": [ev(T0 - H, "a")]}, {"expect": True, "expect_until": T0 + 5 * M}),
    ("map-moving", "horizons", "{x: since('a')}.x > 2h", {"events": [ev(T0 - H, "a")]}, {"expect": False, "expect_until": T0 + 5 * M}),
    ("and-short-circuit", "horizons", "since('a') > 3d && since('b') > 1d", {"events": [ev(T0 - D, "a"), ev(T0 - 5 * H, "b")]}, {"expect": False, "expect_until": T0 + 2 * D + 1}),
    ("or-both", "horizons", "since('a') > 3d || since('b') > 1d", {"events": [ev(T0 - D, "a"), ev(T0 - 5 * H, "b")]}, {"expect": False, "expect_until": T0 + 19 * H + 1}),
    ("days-until", "horizons", "days_until('2026-12-20')", {}, {"expect": 14.625}),
    ("days-until-cross", "horizons", "days_until('2026-12-20') <= 10", {}, {"expect": False, "expect_until": T0 + 4 * D + 15 * H + 1}),
    # --- calendar (fixed offset UTC+3; T0 is Sat 09:00) ---
    ("hour", "calendar", "hour", {}, {"expect": 9, "expect_until": T0 + H}),
    ("minute", "calendar", "minute", {"now": T0 + 90 * 1000}, {"expect": 1, "expect_until": T0 + 2 * M}),
    ("minutes", "calendar", "minutes > 600", {}, {"expect": False, "expect_until": T0 + 60 * M + 1}),
    ("weekday", "calendar", "weekday", {}, {"expect": "sat", "expect_until": T0 + 15 * H}),
    ("is-weekend", "calendar", "is_weekend", {}, {"expect": True}),
    ("daypart", "calendar", "daypart", {}, {"expect": "morning", "expect_until": T0 + 3 * H}),
    ("daypart-night", "calendar", "daypart", {"now": T0 - 8 * H}, {"expect": "night", "expect_until": T0 - 3 * H}),
    ("today", "calendar", "today", {}, {"expect": "2026-12-05"}),
    ("month-dom", "calendar", "[month, day_of_month]", {}, {"expect": [12, 5]}),
    ("time-between-in", "calendar", "time_between('07:00', '09:30')", {}, {"expect": True, "expect_until": T0 + 30 * M}),
    ("time-between-end-excl", "calendar", "time_between('07:00', '09:00')", {}, {"expect": False, "expect_until": T0 + 22 * H}),
    ("time-between-wrap", "calendar", "time_between('21:30', '01:00')", {"now": T0 + 15 * H}, {"expect": True, "expect_until": T0 + 16 * H}),
    ("time-between-bad", "calendar", "time_between('7am', '09:00')", {}, {"expect": None}),
    ("date-between-wrap", "calendar", "date_between('12-01', '03-31')", {}, {"expect": True, "expect_until": T0 + 15 * H}),
    ("date-between-iso", "calendar", "date_between('2026-12-06', '2026-12-31')", {}, {"expect": False}),
    # --- daylight saving (Europe/Berlin): calendar horizons stop at the change ---
    ("dst-spring-hour", "zones", "hour", {"tz": "Europe/Berlin", "now": BERLIN_SPRING - 30 * M}, {"expect": 1, "expect_until": BERLIN_SPRING}),
    ("dst-spring-after", "zones", "hour", {"tz": "Europe/Berlin", "now": BERLIN_SPRING}, {"expect": 3, "expect_until": BERLIN_SPRING + H}),
    ("dst-spring-window", "zones", "time_between('02:30', '03:30')", {"tz": "Europe/Berlin", "now": BERLIN_SPRING - 45 * M}, {"expect": False, "expect_until": BERLIN_SPRING}),
    ("dst-spring-window-after", "zones", "time_between('02:30', '03:30')", {"tz": "Europe/Berlin", "now": BERLIN_SPRING}, {"expect": True, "expect_until": BERLIN_SPRING + 30 * M}),
    ("dst-autumn-hour", "zones", "hour", {"tz": "Europe/Berlin", "now": BERLIN_AUTUMN - 30 * M}, {"expect": 2, "expect_until": BERLIN_AUTUMN}),
    ("dst-autumn-again", "zones", "hour", {"tz": "Europe/Berlin", "now": BERLIN_AUTUMN}, {"expect": 2, "expect_until": BERLIN_AUTUMN + H}),
    ("dst-autumn-weekday", "zones", "weekday", {"tz": "Europe/Berlin", "now": BERLIN_AUTUMN - 2 * H}, {"expect": "sun", "expect_until": BERLIN_AUTUMN}),
    ("dst-days-until", "zones", "days_until('2027-04-02') < 3.9", {"tz": "Europe/Berlin", "now": BERLIN_SPRING - 2 * H}, {"expect": False, "expect_until": BERLIN_SPRING}),
    ("zone-moscow", "zones", "[hour, weekday]", {"tz": "Europe/Moscow", "tzOffsetMin": 0}, {"expect": [9, "sat"]}),
    ("zone-unknown-falls-back", "zones", "hour", {"tz": "Nowhere/Else", "tzOffsetMin": 60}, {"expect": 7}),
    # --- events and order (5) ---
    ("last-by-id", "events", "last('e').n", {"events": [ev(T0 - H, "e", {"n": 2}, id="b"), ev(T0 - H, "e", {"n": 1}, id="a")]}, {"expect": 2}),
    ("last-by-time", "events", "last('e').n", {"events": [ev(T0 - H, "e", {"n": 2}), ev(T0 - 2 * H, "e", {"n": 1})]}, {"expect": 2}),
    ("last-t", "events", "last('e').t", {"events": [ev(T0 - H, "e")]}, {"expect": T0 - H}),
    ("future-event-ignored", "events", "happened('e')", {"events": [ev(T0 + H, "e")]}, {"expect": False}),
    ("happened-window", "events", "happened('e', 2h)", {"events": [ev(T0 - H, "e")]}, {"expect": True, "expect_until": T0 + H}),
    ("count-window", "events", "count('e', 1d)", {"events": [ev(T0 - 2 * H, "e"), ev(T0 - 5 * H, "e"), ev(T0 - 2 * D, "e")]}, {"expect": 2, "expect_until": T0 + 19 * H}),
    ("sum-window", "events", "sum('pay', 'n', 1d)", {"events": [ev(T0 - H, "pay", {"n": 3}), ev(T0 - 2 * D, "pay", {"n": 5})]}, {"expect": 3, "expect_until": T0 + 23 * H}),
    ("event-name-literal", "events", "since(data.name)", {"data": {"name": "e"}, "events": [ev(T0 - H, "e")]}, {"expect": H}),
    # --- engagement ---
    ("seen-count", "engagement", "seen_count(7d)", {"widget": "w", "events": [ev(T0 - D, "shown", widget="w"), ev(T0 - D, "shown", widget="other"), ev(T0 - 8 * D, "shown", widget="w")]}, {"expect": 1, "expect_until": T0 + 6 * D}),
    ("used-count-app-level", "engagement", "used_count()", {"widget": "w", "events": [ev(T0 - D, "open"), ev(T0 - D, "tap", widget="w"), ev(T0 - D, "action", widget="x")]}, {"expect": 2}),
    ("ignored-count", "engagement", "ignored_count()", {"widget": "w", "events": [ev(T0 - 3 * H, "shown"), ev(T0 - 2 * H, "tap"), ev(T0 - H, "shown"), ev(T0 - 30 * M, "shown")]}, {"expect": 2}),
    ("since-used", "engagement", "since_used()", {"events": [ev(T0 - H, "tap")]}, {"expect": H}),
    ("dismissed", "engagement", "dismissed(7d)", {"events": [ev(T0 - D, "dismiss")]}, {"expect": True, "expect_until": T0 + 6 * D}),
    ("snoozed-event", "engagement", "snoozed()", {"events": [ev(T0 - H, "snooze", {"until": T0 + H})]}, {"expect": True, "expect_until": T0 + H}),
    ("snoozed-over", "engagement", "snoozed()", {"events": [ev(T0 - H, "snooze", {"until": T0 - 1})]}, {"expect": False}),
    ("snoozed-person", "engagement", "snoozed()", {"person": {"snoozed_until": T0 + 2 * H}}, {"expect": True, "expect_until": T0 + 2 * H}),
    # --- tasks ---
    ("task-none", "tasks", "task('t')", {}, {"expect": {"state": None, "since": None, "at": None, "result": None}}),
    ("task-running", "tasks", "task('t').state", {"events": [ev(T0 - 10 * M, "t.started", {"title": "T"})]}, {"expect": "running", "expect_until": T0 + 20 * M + 1}),
    ("task-stale", "tasks", "task('t')", {"events": [ev(T0 - 40 * M, "t.started")]}, {"expect": {"state": "failed", "since": 10 * M, "at": T0 - 10 * M, "result": {"error": "stale"}}}),
    ("task-progress-keeps-alive", "tasks", "task('t').state", {"events": [ev(T0 - 40 * M, "t.started"), ev(T0 - 5 * M, "t.progress")]}, {"expect": "running", "expect_until": T0 + 25 * M + 1}),
    ("task-stale-after", "tasks", "task('t').state", {"events": [ev(T0 - 40 * M, "t.started", {"stale_after": 2 * H})]}, {"expect": "running", "expect_until": T0 + 80 * M + 1}),
    ("task-done-result", "tasks", "task('t').result.grams", {"events": [ev(T0 - D, "t.started"), ev(T0 - D + M, "t.done", {"grams": 500})]}, {"expect": 500}),
    ("task-since-moves", "tasks", "task('t').state == 'failed' && task('t').since < 2d", {"events": [ev(T0 - D, "t.failed", {"error": "x"})]}, {"expect": True, "expect_until": T0 + D + 1}),
    ("task-needs-you", "tasks", "task_active('t')", {"events": [ev(T0 - M, "t.needs_you", {"what": "pay"})]}, {"expect": True}),
    ("task-cancelled", "tasks", "task_active('t')", {"events": [ev(T0 - M, "t.cancelled")]}, {"expect": False}),
    ("task-prefix-only", "tasks", "task('t').state", {"events": [ev(T0 - M, "tt.done"), ev(T0 - M, "t.x.done")]}, {"expect": None}),
    ("tasks-counts", "tasks", "tasks", {"events": [ev(T0 - M, "a.started"), ev(T0 - M, "b.needs_you"), ev(T0 - D, "c.failed"), ev(T0 - D, "d.done")]}, {"expect": {"running": 1, "needs_you": 1, "failed": 1}, "expect_until": T0 + 29 * M + 1}),
    # --- stocks ---
    ("stock-rate", "stocks", "stock('s')", {"events": [ev(T0 - 10 * D, "bought", {"g": 1000})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g"}, "rate": {"per_day": 50}}}, "expect": 500}),
    ("stock-runout-cross", "stocks", "runout_in('s') < 4d", {"events": [ev(T0 - 10 * D, "bought", {"g": 1000})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g"}, "rate": {"per_day": 50}}}, "expect": False, "expect_until": T0 + 6 * D + 1}),
    ("stock-empty-horizon", "stocks", "stock('s') <= 0", {"events": [ev(T0 - 10 * D, "bought", {"g": 1000})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g"}, "rate": {"per_day": 50}}}, "expect": False, "expect_until": T0 + 10 * D}),
    ("stock-default", "stocks", "stock('s')", {"events": [ev(T0, "bought")]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g", "default": 300}, "rate": {"per_day": 50}}}, "expect": 300}),
    ("stock-delivery-at", "stocks", "stock('s')", {"events": [ev(T0 - H, "bought", {"g": 1000, "at": T0 + 2 * D})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g", "at": "at"}, "rate": {"per_day": 50}}}, "expect": None, "expect_until": T0 + 2 * D}),
    ("stock-set", "stocks", "stock('s')", {"events": [ev(T0 - 4 * D, "bought", {"g": 1000}), ev(T0 - 2 * D, "counted", {"g": 400})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g"}, "set": {"on": "counted", "amount": "g"}, "rate": {"per_day": 50}}}, "expect": 300}),
    ("stock-learn-median", "stocks", "rate('s')", {"events": [ev(T0 - 40 * D, "b", {"g": 1000}), ev(T0 - 30 * D, "b", {"g": 1000}), ev(T0 - 10 * D, "b", {"g": 1000}), ev(T0 - 5 * D, "b", {"g": 1000}), ev(T0 - 5 * D + H, "b", {"g": 1000})]}, {"track": {"s": {"kind": "stock", "add": {"on": "b", "amount": "g"}, "rate": {"per_day": 36, "learn": True}}}, "expect": 100}),
    ("stock-use-events", "stocks", "[stock('f'), rate('f')]", {"events": [ev(T0 - 10 * D, "new"), ev(T0 - 3 * D, "brewed"), ev(T0 - 2 * D, "brewed"), ev(T0 - D, "brewed")]}, {"track": {"f": {"kind": "stock", "set": {"on": "new", "amount": 60}, "use": {"on": "brewed", "amount": 2}}}, "expect": [54, 3 / 7]}),
    ("stock-unknown-track", "stocks", "stock('nope')", {}, {"expect": None}),
    ("runout-at-use-moves", "stocks", "runout_at('f') < now + 33d", {"events": [ev(T0 - 10 * D, "new"), ev(T0 - 3 * D, "brewed"), ev(T0 - 2 * D, "brewed"), ev(T0 - D, "brewed")]}, {"track": {"f": {"kind": "stock", "set": {"on": "new", "amount": 60}, "use": {"on": "brewed", "amount": 2}}}, "expect": False}),
    ("runout-at-rate-fixed", "stocks", "runout_at('s') - now", {"events": [ev(T0 - 10 * D, "bought", {"g": 1000})]}, {"track": {"s": {"kind": "stock", "add": {"on": "bought", "amount": "g"}, "rate": {"per_day": 50}}}, "expect": 10 * D}),
    # --- freshness ---
    ("age", "freshness", "age('k')", {"dataUpdated": {"k": T0 - H}}, {"expect": H}),
    ("stale-flip", "freshness", "stale('k', 6h)", {"dataUpdated": {"k": T0 - H}}, {"expect": False, "expect_until": T0 + 5 * H + 1}),
    ("stale-never", "freshness", "stale('k', 6h)", {}, {"expect": True}),
    ("fresh-never", "freshness", "fresh('k', 6h)", {}, {"expect": False}),
    # --- other inputs ---
    ("surface-default", "inputs", "surface", {"surface": None}, {"expect": "apps"}),
    ("device-form", "inputs", "device.form", {"device": {"form": "tablet"}}, {"expect": "tablet"}),
    ("place-null", "inputs", "place", {}, {"expect": None}),
    ("at-place", "inputs", "at('shop')", {"place": "shop"}, {"expect": True}),
    ("visible-default", "inputs", "visible('w2')", {"app": "a"}, {"expect": True}),
    ("visible-verdict", "inputs", "visible('w2')", {"app": "a", "verdicts": {"a/w2": {"show": False}}}, {"expect": False}),
    ("online-default", "inputs", "online", {}, {"expect": True}),
    ("self", "inputs", "self.pinned", {"self": {"pinned": True}}, {"expect": True}),
    ("state", "inputs", "state.workout.active == true", {"state": {"workout": {"active": True}}}, {"expect": True}),
    # --- wording (reason only; canonical English) ---
    ("day-today", "wording", "day(now + 1h)", {}, {"expect": "today", "expect_until": T0 + 15 * H}),
    ("day-tomorrow", "wording", "day(now + 1d)", {}, {"expect": "tomorrow"}),
    ("day-weekday", "wording", "day(now + 3d)", {}, {"expect": "Tue"}),
    ("day-far", "wording", "day(now + 10d)", {}, {"expect": "Tue 15.12"}),
    ("ago-days", "wording", "ago(3d + 1h)", {}, {"expect": "3 days"}),
    ("ago-hour", "wording", "ago(90m)", {}, {"expect": "1 hour"}),
    ("ago-min", "wording", "ago(20s)", {}, {"expect": "1 min"}),
    # --- errors ---
    ("let-cycle", "errors", "a", {}, {"lets": {"a": "b + 1", "b": "a + 1"}, "error": "cycle"}),
    ("budget", "errors", "((1 + 2) + 3) + 4", {"maxSteps": 2}, {"error": "budget"}),
    ("unknown-function", "errors", "pow(2, 3)", {}, {"error": "unknown_function"}),
]

# Whole specs: precedence, fail open, budget, show less, recheck.
SPEC_CASES = [
    ("person-pin-beats-hide", {"rules": [{"id": "h", "when": "true", "do": "hide", "reason": "x"}]}, {"person": {"pinned": True}}, {"show": True, "by": "pin", "rule": "h"}),
    ("person-hidden", {"rules": [{"id": "s", "when": "true", "priority": 80}]}, {"person": {"hidden": True}}, {"show": False, "by": "person", "reason": "You hid it"}),
    ("snooze-beats-rule", {"rules": [{"id": "s", "when": "true", "priority": 80}]}, {"person": {"snoozed_until": T0 + H}}, {"show": False, "by": "snooze", "until": T0 + H, "reason": "You asked to be reminded later"}),
    ("pin-beats-snooze", {"rules": [{"id": "s", "when": "true", "reason": "Mine"}]}, {"person": {"pinned": True, "snoozed_until": T0 + H}}, {"show": True, "by": "pin", "reason": "Mine", "until": None}),
    ("pin-beats-hidden", {"rules": [{"id": "s", "when": "true", "reason": "Mine"}]}, {"person": {"pinned": True, "hidden": True}}, {"show": True, "by": "pin", "reason": "Mine"}),
    ("hidden-beats-snooze", {"rules": [{"id": "s", "when": "true"}]}, {"person": {"hidden": True, "snoozed_until": T0 + H}}, {"show": False, "by": "person"}),
    ("future-event-horizon", {"rules": [{"id": "s", "when": "happened('e')"}]}, {"events": [ev(T0 + 2 * M, "e")]}, {"rule": "otherwise", "until": T0 + 2 * M}),
    ("huge-integer-is-null", {"rules": [{"id": "big", "when": "has(data.n)"}]}, {"data": {"n": 10 ** 400}}, {"rule": "otherwise"}),
    ("show-less-1", {"rules": [{"id": "s", "when": "true", "priority": 85}]}, {"person": {"less": 1}}, {"priority": 51}),
    ("show-less-2", {"rules": [{"id": "s", "when": "true", "priority": 85}]}, {"person": {"less": 2}}, {"priority": 31}),
    ("show-less-capped", {"rules": [{"id": "s", "when": "true", "priority": 100}]}, {"person": {"less": 9}}, {"priority": 22}),
    ("otherwise-default", {"rules": [{"id": "never", "when": "false"}]}, {}, {"show": True, "by": "rule", "rule": "otherwise", "priority": 50, "reason": None, "face": "otherwise"}),
    ("face", {"rules": [{"id": "low", "when": "true", "face": "buy"}]}, {}, {"face": "buy", "rule": "low"}),
    ("error-rule-skipped", {"rules": [{"id": "boom", "when": "((1 + 2) + 3) + 4 > 0", "do": "hide", "reason": "x"}, {"id": "ok", "when": "true"}]}, {"maxSteps": 3}, {"show": True, "rule": "ok"}),
    ("priority-expression", {"rules": [{"id": "p", "when": "true", "priority": "scale(since('a'), 0, 10h, 40, 90)"}]}, {"events": [ev(T0 - 2 * H, "a")]}, {"priority": 50, "until": T0 + H}),
    ("priority-rounded", {"rules": [{"id": "p", "when": "true", "priority": "72.5"}]}, {}, {"priority": 73}),
    ("priority-clamped", {"rules": [{"id": "p", "when": "true", "priority": "data.p"}]}, {"data": {"p": 140}}, {"priority": 100}),
    ("recheck", {"rules": [{"id": "p", "when": "true", "recheck": "15m"}]}, {}, {"until": T0 + 15 * M}),
    ("reason-numbers", {"rules": [{"id": "r", "when": "true", "reason": "{2.25} {-0.04} {-2.25} {3} {0.05} {100000000000000000000} {true} {null} {'s'} {[1]}"}]}, {}, {"reason": "2.3 0 -2.2 3 0.1 100000000000000000000 true ? s ?"}),
    ("reason-horizon", {"rules": [{"id": "r", "when": "true", "reason": "{floor(since('a') / 1h)} h"}]}, {"events": [ev(T0 - 90 * M, "a")]}, {"reason": "1 h", "until": None, "reason_until": T0 + 30 * M + 1}),
    ("until-is-whole-ms", {"track": {"s": {"kind": "stock", "add": {"on": "b", "amount": 1000}, "rate": {"per_day": 7}}}, "rules": [{"id": "r", "when": "stock('s') > 0"}]}, {"events": [ev(T0, "b")]}, {"until": math.ceil(T0 + 1000 / (7 / D))}),
]


def _base():
    return {"now": T0, "tzOffsetMin": 180, "surface": "apps", "data": {}, "dataUpdated": {}, "state": {}, "events": []}


def _ctx(changes):
    ctx = _base()
    for k, v in changes.items():
        if v is None:
            ctx.pop(k, None)
        else:
            ctx[k] = v
    return ctx


def _same(a, b):
    from .evaluator import same
    return same(a, b)


def operator_vectors() -> dict:
    cases, problems = [], []
    for cid, group, src, changes, extra in CASES:
        ctx = _ctx(changes)
        spec = {}
        if extra.get("lets"):
            spec["lets"] = {k: parse(v) for k, v in extra["lets"].items()}
        if extra.get("track"):
            spec["track"] = extra["track"]
        ir = parse(src)
        got = evaluate_expr(ir, ctx, spec)
        case = {"id": cid, "group": group, "src": src, "ir": ir, "ctx": ctx}
        if spec:
            case["spec"] = spec
        if "error" in extra:
            if got.get("code") != extra["error"]:
                problems.append("%s: want error %s, got %s" % (cid, extra["error"], got))
            case["want"] = {"error": extra["error"]}
        else:
            if "error" in got:
                problems.append("%s: %s" % (cid, got))
                continue
            if "expect" in extra and not _same(jsonable(extra["expect"]), got["value"]):
                problems.append("%s: want %r, got %r" % (cid, extra["expect"], got["value"]))
            if "expect_until" in extra and extra["expect_until"] != got["until"]:
                problems.append("%s: want until %r, got %r (%+d ms)" % (cid, extra["expect_until"], got["until"], (got["until"] or 0) - extra["expect_until"]))
            case["want"] = {"value": got["value"], "until": got["until"]}
        cases.append(case)
    specs = []
    for sid, src_spec, changes, want in SPEC_CASES:
        res = compile_spec(src_spec, None)
        if not res["ok"]:
            problems.append("%s does not compile: %s" % (sid, res["diagnostics"]))
            continue
        ctx = _ctx(changes)
        got = evaluate(res["compiled"], ctx)
        for k, v in want.items():
            if not _same(v, got.get(k)):
                problems.append("%s: %s want %r, got %r" % (sid, k, v, got.get(k)))
        specs.append({"id": sid, "group": "verdict", "source": src_spec, "compiled": res["compiled"], "ctx": ctx,
                      "want": {k: got[k] for k in VERDICT}})
    # A spec with another IR version, and a corrupt one, fail open.
    for sid, compiled in (("fail-open-ir-version", {"v": 2, "rules": []}), ("fail-open-corrupt", {"v": 1, "rules": "x"}),
                          ("fail-open-no-version", {"rules": []}), ("fail-open-fractional-version", {"v": 1.5, "rules": []})):
        got = evaluate(compiled, _base())
        specs.append({"id": sid, "group": "fail_open", "compiled": compiled, "ctx": _base(),
                      "want": {k: got[k] for k in ("show", "by", "priority")}})
    if problems:
        raise SystemExit("the reference disagrees with the hand-written expectations:\n  " + "\n  ".join(problems))
    return {"v": 1, "ir": 1, "generated_by": "relay_browser.relex (Python reference)", "base": _base(),
            "cases": jsonable(cases), "specs": jsonable(specs)}


def dump(obj) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"), sort_keys=False) + "\n"


def outputs() -> dict:
    catalog = json.loads((ROOT / "catalog.json").read_text(encoding="utf-8"))
    return {"vectors/scenarios.json": dump(scenario_vectors(catalog)), "vectors/operators.json": dump(operator_vectors())}


def main(argv) -> int:
    files = outputs()
    stale = []
    for rel, text in files.items():
        path = ROOT / rel
        if "--write" in argv:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
            print("wrote", path, len(text) // 1024, "KB")
        elif not path.exists() or path.read_text(encoding="utf-8") != text:
            stale.append(rel)
    if stale:
        print("out of date (run with --write):", ", ".join(stale))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
