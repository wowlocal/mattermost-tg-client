"""The simulator: a compiled spec over a timeline of inputs -> the transitions of its verdict, with expectations.

Event-driven: it evaluates only when an input changes and at each verdict's own horizon (``until``), so a 40-day run
is a dozen evaluations. Instants are whole milliseconds.

    simulate(compiled, base, run, expect=None, surfaces=None) -> {timeline, evaluations, shown_pct, flips, lints,
                                                                 expectations: [{at, want, got, ok}], passed}
    base: the inputs at the start {tzOffsetMin | tz, surface, device, place, data, dataUpdated, state, events, person,
          widget, app}
    run:  {from, to, events: [{t, type, props?}], data: [{t, key, value}], state: [{t, key, value}]}
"""

from __future__ import annotations

import copy
import datetime
import re

from .evaluator import D, H, M, Zone, evaluate, jsonable, local_parts, pad

FIELDS = ("show", "rule", "by", "size", "priority", "face")
_REL = re.compile(r"^([+-])\s*([0-9]+(?:\.[0-9]+)?)\s*([smhdw])$")
_UNITS = {"s": 1000, "m": M, "h": H, "d": D, "w": 7 * D}


def context_at(base: dict, run: dict, at: int, surface: str | None = None) -> dict:
    """The inputs at instant ``at``: base plus every run input up to it."""
    data = copy.deepcopy(base.get("data") or {})
    updated = dict(base.get("dataUpdated") or {})
    for d in run.get("data") or []:
        if d["t"] <= at:
            data[d["key"]] = d["value"]
            updated[d["key"]] = d["t"]
    state = copy.deepcopy(base.get("state") or {})
    for s in run.get("state") or []:
        if s["t"] <= at:
            state[s["key"]] = s["value"]
    events = list(base.get("events") or []) + [e for e in run.get("events") or [] if e["t"] <= at]
    events.sort(key=lambda e: e["t"])
    ctx = dict(base)
    ctx.update({"now": at, "data": data, "dataUpdated": updated, "state": state, "events": events})
    if surface:
        ctx["surface"] = surface
    return ctx


def _input_times(run):
    times = set()
    for key in ("events", "data", "state"):
        for x in run.get(key) or []:
            if run["from"] < x["t"] <= run["to"]:
                times.add(x["t"])
    return sorted(times)


def simulate(compiled, base: dict, run: dict, expect: list | None = None, max_evals: int = 20000) -> dict:
    run = dict(run)
    run["from"], run["to"] = int(run["from"]), int(run["to"])
    inputs = _input_times(run)
    timeline = []
    t = run["from"]
    evals = 0
    last = None
    while t <= run["to"] and evals < max_evals:
        v = evaluate(compiled, context_at(base, run, t))
        evals += 1
        sig = tuple(v.get(k) for k in ("show", "rule", "priority", "size", "by"))
        if sig != last:
            timeline.append({"t": t, "show": v["show"], "rule": v["rule"], "priority": v["priority"], "size": v["size"],
                             "reason": v["reason"], "by": v["by"], "face": v.get("face")})
            last = sig
        nxt = [x for x in inputs if x > t]
        cands = ([v["until"]] if v["until"] is not None else []) + nxt[:1]
        if not cands:
            break
        t = max(min(cands), t + 1)
    shown = flips = 0
    for i, row in enumerate(timeline):
        end = timeline[i + 1]["t"] if i + 1 < len(timeline) else run["to"]
        if row["show"]:
            shown += end - row["t"]
        if i and row["show"] != timeline[i - 1]["show"]:
            flips += 1
    span = max(1, run["to"] - run["from"])
    lints = []
    rules = (compiled or {}).get("rules") or []
    if shown == 0:
        lints.append("never shown in this run")
    if shown == span and any(r.get("do") == "hide" for r in rules):
        lints.append("never hidden in this run: the hiding rules did not match")
    days = span / D
    if flips >= 6 and flips / days > 6:
        lints.append("flips %d times a day: add a margin between the show and hide conditions" % round(flips / days))
    matched = {row["rule"] for row in timeline}
    for r in rules:
        if r.get("id") not in matched:
            lints.append('rule "%s" never matched in this run' % r.get("id"))
    for i, row in enumerate(timeline):
        end = timeline[i + 1]["t"] if i + 1 < len(timeline) else run["to"]
        if not row["show"] and end - row["t"] > 60 * D and not re.search(r"[0-9]|day|week|month|jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|mon|tue|wed|thu|fri|sat|sun", (row["reason"] or "").lower()):
            lints.append("hidden for over 60 days with a reason that names no date (%s): say when it returns" % row["rule"])
    out = {"timeline": jsonable(timeline), "evaluations": evals, "shown_pct": round(1000 * shown / span) / 10,
           "flips": flips, "lints": lints}
    if expect:
        results = []
        for e in expect:
            ctx = context_at(base, run, int(e["at"]), e.get("surface"))
            if e.get("device"):
                ctx["device"] = e["device"]
            got = evaluate(compiled, ctx)
            want = {k: e[k] for k in FIELDS if k in e}
            ok = all(_match(v, got.get(k)) for k, v in want.items())
            res = {"at": int(e["at"]), "want": want, "got": {k: got.get(k) for k in ("show", "rule", "by", "priority", "size", "reason")}, "ok": ok}
            if e.get("surface"):
                res["surface"] = e["surface"]
            results.append(res)
        out["expectations"] = results
        out["passed"] = sum(1 for r in results if r["ok"])
    return out


def _match(want, got) -> bool:
    if isinstance(want, bool) or isinstance(got, bool):
        return want is got
    return want == got


# ---------- times for the tool ----------

def parse_at(value, start: int, zone: Zone | None = None) -> int | None:
    """An instant from "+10m", "-2d", ms since the epoch, an ISO time ("2026-12-08T14:00", local), or "now"."""
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return int(value)
    if not isinstance(value, str):
        return None
    s = value.strip()
    if s == "now":
        return start
    m = _REL.match(s)
    if m:
        n = float(m.group(2)) * _UNITS[m.group(3)]
        return int(start + n if m.group(1) == "+" else start - n)
    try:
        dt = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None
    if dt.tzinfo is None:
        naive_ms = int(dt.replace(tzinfo=datetime.timezone.utc).timestamp() * 1000)
        off = (zone or Zone({})).offset(naive_ms)
        return naive_ms - int(off)
    return int(dt.timestamp() * 1000)


def fmt_time(t: int, zone: Zone) -> str:
    p = local_parts(zone, t)
    minute = int(p.minute)
    return "%s %s %s %s:%s" % (p.weekday.capitalize(), pad(p.dom), _MONTHS[p.mo - 1], pad(p.hour), pad(minute))


_MONTHS = ("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")


def render(result: dict, zone: Zone) -> str:
    """The timeline as text: one line per transition, then the summary."""
    lines = []
    for row in result["timeline"]:
        lines.append("%s  %s  %3s  %-11s %s%s" % (fmt_time(row["t"], zone), "SHOW" if row["show"] else "hide",
                                                row["priority"], row["rule"] or "-", row["reason"] or "",
                                                "" if row["by"] == "rule" else "  (by %s)" % row["by"]))
    summary = "shown %s%% of the time · %d show/hide flips · %d evaluations" % (result["shown_pct"], result["flips"], result["evaluations"])
    if "expectations" in result:
        summary += " · expectations %d/%d" % (result["passed"], len(result["expectations"]))
    lines.append(summary)
    for e in result.get("expectations") or []:
        if not e["ok"]:
            lines.append("FAILED at %s%s: want %s, got %s" % (fmt_time(e["at"], zone), " (%s)" % e["surface"] if e.get("surface") else "",
                                                        e["want"], {k: e["got"][k] for k in e["want"] if k in e["got"]}))
    for lint in result.get("lints") or []:
        lines.append("lint: " + lint)
    return "\n".join(lines)
