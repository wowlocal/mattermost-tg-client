"""Recipes (design §6.4): parameterised presets the checker expands into ordinary rules. Devices never see a recipe.

    expand({"recipe": "restock", "stock": "beans", "track": {...}, "lead": "4d", "task": "buy-beans"})
        -> {"spec": {track, let, rules, otherwise, group?}} or {"error": "..."}

A recipe is a starting point: the expansion is plain rules, shown by relay_relevance check; once the bot edits the
rules, the recipe is gone (relevance.json holds the rules).
"""

from __future__ import annotations

import json
import re

from .parser import ParseError, parse, unparse

_KEY = re.compile(r"[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*\Z")
_CLOCK = re.compile(r"[0-9]{1,2}:[0-9]{2}\Z")


class RecipeError(Exception):
    pass


def _dur(params, name, default=None):
    v = params.get(name, default)
    if v is None:
        return None
    if isinstance(v, bool):
        raise RecipeError("%s is a duration like \"4d\" or \"90m\"" % name)
    if isinstance(v, (int, float)):
        ms = v
    else:
        try:
            ms = parse(str(v))
        except ParseError:
            ms = None
    if not isinstance(ms, (int, float)) or ms <= 0:
        raise RecipeError("%s is a duration like \"4d\" or \"90m\" (got %s)" % (name, json.dumps(v)))
    return unparse(int(ms))


def _ms(text):
    return parse(text)


def _str(params, name, required=True, pattern=None, what="a name"):
    v = params.get(name)
    if v is None or v == "":
        if required:
            raise RecipeError("%s is required (%s)" % (name, what))
        return None
    if not isinstance(v, str) or (pattern is not None and not pattern.match(v)):
        raise RecipeError("%s is %s (got %s)" % (name, what, json.dumps(v)))
    return v


def _q(s: str) -> str:
    return unparse(s)


def _data(path: str) -> str:
    return "data." + path


def _priority(params, default):
    p = params.get("priority", default)
    if not isinstance(p, (int, float)) or isinstance(p, bool) or not 0 <= p <= 100:
        raise RecipeError("priority is a number from 0 to 100")
    return p


def _else(params, default="hide"):
    e = params.get("else", default)
    if e not in ("hide", "normal"):
        raise RecipeError('else is "hide" or "normal"')
    return e


def _clock(params, name):
    v = _str(params, name, what='a clock time like "07:00"')
    if not _CLOCK.match(v):
        raise RecipeError('%s is a clock time like "07:00" (got "%s")' % (name, v))
    return v


# ---------- the recipes ----------

def restock(p):
    stock = _str(p, "stock", what="the name of a stock declared in track")
    track = p.get("track")
    if not isinstance(track, dict) or stock not in track:
        raise RecipeError('restock needs "track": {"%s": {"kind": "stock", "add": {"on": "<event>", "amount": ...}, "rate": {"per_day": n, "learn": true}}}' % stock)
    lead = _dur(p, "lead", "4d")
    lead_days = _ms(lead) / 86_400_000
    task = _str(p, "task", required=False, what="the name of the agent task that buys it")
    eta = _str(p, "eta_key", required=False, pattern=_KEY, what="a data path holding the delivery time, e.g. order.delivery_at")
    if eta:
        # A purchase counts from its arrival: the add event's prop of the same name as the eta key's last part (a
        # task's result is also its data[into]), unless the track says otherwise.
        track = json.loads(json.dumps(track))
        add = track[stock].get("add")
        if isinstance(add, dict) and not add.get("at"):
            add["at"] = eta.split(".")[-1]
    s = _q(stock)
    rules = []
    lets = {"left": "runout_in(%s)" % s}
    if task:
        lets["order"] = "task(%s)" % _q(task)
        rules += [
            {"id": "confirm", "when": "order.state == 'needs_you'", "priority": 95, "size": "m", "reason": "Waiting for your OK"},
            {"id": "ordering", "when": "order.state == 'running'", "priority": 80, "reason": "Ordering…"},
            {"id": "failed", "when": "order.state == 'failed' && order.since < 2d", "priority": 75, "reason": "The order didn't go through"},
        ]
    if eta:
        lets["on_the_way"] = "has(%s) && now < %s" % (_data(eta), _data(eta))
        rules += [
            {"id": "ordered", "when": "on_the_way && surface == 'apps'", "do": "hide", "reason": "Ordered: arriving {day(%s)}" % _data(eta)},
            {"id": "in_transit", "when": "on_the_way", "priority": 55, "size": "s", "reason": "Arriving {day(%s)}" % _data(eta)},
        ]
    rules += [
        {"id": "stocked", "when": "left > %s" % lead, "do": "hide", "reason": "About {ago(left)} left"},
        {"id": "empty", "when": "stock(%s) <= 0" % s, "priority": 90, "reason": "All gone"},
        {"id": "low", "when": "left <= %s" % lead, "priority": "scale(left / 1d, %s, 0, 60, 90)" % unparse(lead_days), "reason": "Runs out in about {ago(left)}"},
    ]
    return {"track": track, "let": lets, "rules": rules, "otherwise": {"do": "show", "reason": "No purchase on record yet"}}


def time_window(p):
    fr, to = _clock(p, "from"), _clock(p, "to")
    conds = ["time_between(%s, %s)" % (_q(fr), _q(to))]
    days = p.get("weekdays")
    if days is not None:
        if days == "weekdays":
            conds.insert(0, "!is_weekend")
        elif days == "weekend":
            conds.insert(0, "is_weekend")
        elif isinstance(days, list) and days:
            conds.insert(0, "weekday in [%s]" % ", ".join(_q(str(d)) for d in days))
        else:
            raise RecipeError('weekdays is "weekdays", "weekend" or a list like ["mon", "wed"]')
    dates = p.get("dates")
    if dates is not None:
        if not (isinstance(dates, list) and len(dates) == 2 and all(isinstance(d, str) for d in dates)):
            raise RecipeError('dates is ["12-01", "03-31"] or two ISO dates')
        conds.insert(0, "date_between(%s, %s)" % (_q(dates[0]), _q(dates[1])))
    rule = {"id": "in_window", "when": " && ".join(conds), "priority": _priority(p, 75), "reason": p.get("reason") or "%s–%s" % (fr, to)}
    if p.get("size"):
        rule["size"] = p["size"]
    other = {"do": "hide", "reason": "Back at %s" % fr} if _else(p) == "hide" else {"do": "show"}
    return {"rules": [rule], "otherwise": other}


def cooldown(p):
    after = _str(p, "after", what="the event that starts the cooldown")
    period = _dur(p, "for")
    if period is None:
        raise RecipeError('for is required (a duration like "90m" or "5d")')
    rules = []
    active = p.get("active")
    if active is not None:
        if not (isinstance(active, list) and len(active) == 2):
            raise RecipeError('active is a clock window like ["09:00", "21:00"]')
        rules.append({"id": "off_hours", "when": "!time_between(%s, %s)" % (_q(active[0]), _q(active[1])), "do": "hide", "reason": "Back at %s" % active[0]})
    rules.append({"id": "cooling", "when": "since(%s) < %s" % (_q(after), period), "do": "hide",
                  "reason": "Done {ago(since(%s))} ago; back after %s" % (_q(after), period)})
    return {"rules": rules, "otherwise": {"do": "show", "priority": _priority(p, 60), "reason": p.get("reason") or "Due again"}}


def dismissable(p):
    period = _dur(p, "for", "7d")
    rules = []
    done = _str(p, "done_event", required=False, what="the event after which the suggestion is never shown again")
    if done:
        rules.append({"id": "done", "when": "happened(%s)" % _q(done), "do": "hide", "reason": "Done"})
    rules.append({"id": "dismissed", "when": "dismissed(%s)" % period, "do": "hide", "reason": "Dismissed; back after %s" % period})
    return {"rules": rules, "otherwise": {"do": "show", "priority": _priority(p, 60)}}


def until_event(p):
    frm = _str(p, "from", what="an event or a data path (data.parcel) that starts it")
    until = _str(p, "until", what="the event that ends it")
    linger = _dur(p, "linger")
    u = _q(until)
    if frm.startswith("data."):
        key = frm[5:]
        if not _KEY.match(key):
            raise RecipeError("from is data.<key>")
        top = key.split(".")[0]
        started = "has(data.%s) && (since(%s) == null || age(%s) < since(%s))" % (key, u, _q(top), u)
    else:
        started = "since(%s) != null && (since(%s) == null || since(%s) < since(%s))" % (_q(frm), u, _q(frm), u)
    rules = [{"id": "active", "when": started, "priority": _priority(p, 60), "reason": p.get("reason") or "In progress"}]
    if linger:
        rules.append({"id": "ended", "when": "since(%s) <= %s" % (u, linger), "priority": 40, "reason": "Done {ago(since(%s))} ago" % u})
    return {"rules": rules, "otherwise": {"do": "hide", "reason": "Nothing in progress"}}


def threshold(p):
    value = _str(p, "value", what="an expression, e.g. data.weather.rain_3h")
    try:
        parse(value)
    except ParseError as e:
        raise RecipeError("value: %s" % e)
    above, below = p.get("above"), p.get("below")
    if (above is None) == (below is None):
        raise RecipeError("give above or below (one of them)")
    clear = p.get("clear")
    latch = _str(p, "latch", required=False, pattern=_KEY, what="a state key the app or bot keeps true while it is on")
    v = "(%s)" % value
    if above is not None:
        cond = "%s >= %s" % (v, unparse(above))
        if clear is not None and latch:
            cond = "%s || (state.%s == true && %s > %s)" % (cond, latch, v, unparse(clear))
    else:
        cond = "%s <= %s" % (v, unparse(below))
        if clear is not None and latch:
            cond = "%s || (state.%s == true && %s < %s)" % (cond, latch, v, unparse(clear))
    if clear is not None and not latch:
        raise RecipeError("clear (the hysteresis level) needs latch: a state key kept true while it is on")
    rule = {"id": "crossed", "when": cond, "priority": _priority(p, 80), "reason": p.get("reason") or "Over the line"}
    if p.get("size"):
        rule["size"] = p["size"]
    other = {"do": "hide", "reason": "In its usual range"} if _else(p) == "hide" else {"do": "show", "priority": 45}
    return {"rules": [rule], "otherwise": other}


def fresh_only(p):
    key = _str(p, "key", what="a data key")
    stale_after = _dur(p, "stale_after", "6h")
    rules = []
    hide_after = _dur(p, "hide_after")
    if hide_after:
        rules.append({"id": "dead", "when": "stale(%s, %s)" % (_q(key), hide_after), "do": "hide", "reason": "No data for {ago(age(%s))}" % _q(key)})
    rules.append({"id": "stale", "when": "stale(%s, %s)" % (_q(key), stale_after), "priority": 20, "reason": "No update for {ago(age(%s))}" % _q(key)})
    return {"rules": rules, "otherwise": {"do": "show"}}


def new_until_seen(p):
    key = _str(p, "key", what="a data key")
    mx = _dur(p, "max", "4h")
    return {"rules": [{"id": "new", "when": "fresh(%s, %s) && (since_used() ?? 365d) > age(%s)" % (_q(key), mx, _q(key)),
                       "priority": _priority(p, 80), "reason": p.get("reason") or "New, {ago(age(%s))} ago" % _q(key)}],
            "otherwise": {"do": "show", "priority": 40}}


def chain(p):
    group = _str(p, "group", what="the chain's id, the same on every step")
    order = p.get("order")
    if not isinstance(order, (int, float)) or isinstance(order, bool):
        raise RecipeError("order is this step's number (1, 2, …)")
    done = _str(p, "done", what="the event that completes this step")
    rules = [{"id": "done", "when": "happened(%s)" % _q(done), "do": "hide", "reason": "Done"}]
    after = _str(p, "after", required=False, what="the event that completes the step before")
    if after:
        rules.append({"id": "waiting", "when": "!happened(%s)" % _q(after), "do": "hide", "reason": "After the step before"})
    return {"group": {"id": group, "pick": "first", "max": 1, "order": order}, "rules": rules,
            "otherwise": {"do": "show", "priority": _priority(p, 75), "reason": p.get("reason") or "Next step"}}


def exclusive(p):
    key = _str(p, "state_key", pattern=_KEY, what="a state path, e.g. workout.active")
    value = p.get("when_value", True)
    return {"rules": [{"id": "other_face", "when": "state.%s == %s" % (key, unparse(value)), "do": "hide",
                       "reason": p.get("reason") or "The other tile is showing"}], "otherwise": {"do": "show"}}


def fade_ignored(p):
    after = p.get("after", 8)
    if not isinstance(after, int) or after < 1:
        raise RecipeError("after is a count of views without a use (default 8)")
    rest = _dur(p, "rest", "14d")
    return {"rules": [{"id": "ignored", "when": "ignored_count() >= %d && since('shown') < %s" % (after, rest), "do": "hide",
                       "reason": "You have not used it; back after %s" % rest}], "otherwise": {"do": "show"}}


def habit(p):
    window = _dur(p, "window", "14d")
    rules = []
    dormant = _dur(p, "dormant_after", "30d")
    if dormant:
        rules.append({"id": "dormant", "when": "(since_used() ?? 365d) > %s" % dormant, "priority": 15, "reason": "Not used for a while"})
    rules.append({"id": "habit", "when": "true", "priority": "scale(used_count(%s), 0, 10, 40, 80)" % window})
    return {"rules": rules}


def deadline(p):
    at = _str(p, "at", what="a data path holding the instant (data.invoice.due) or a date (2026-12-20)")
    window = _dur(p, "window", "14d")
    wdays = _ms(window) / 86_400_000
    if at.startswith("data."):
        if not _KEY.match(at[5:]):
            raise RecipeError("at is data.<path> or a date")
        days = "(%s - now) / 1d" % at
        when_text = "{day(%s)}" % at
    elif re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", at):
        days = "days_until(%s)" % _q(at)
        when_text = at
    else:
        raise RecipeError("at is data.<path> or a date like 2026-12-20")
    parts = ["urgency: scale(days, %s, 0, 0, 1)" % unparse(wdays)]
    if p.get("value") is not None:
        parts.append("value: %s" % p["value"])
    return {"let": {"days": days},
            "rules": [{"id": "past", "when": "days < 0", "do": "hide", "reason": "Past"},
                      {"id": "due", "when": "days <= %s" % unparse(wdays), "priority": "score({%s})" % ", ".join(parts), "reason": "Due " + when_text}],
            "otherwise": {"do": "hide", "reason": "Not due for a while"}}


def per_device(p):
    form = p.get("form")
    if form not in ("phone", "tablet"):
        raise RecipeError('form is "phone" or "tablet": where the widget shows')
    rules = [{"id": "elsewhere", "when": "device.form != %s" % _q(form), "do": "hide", "reason": "Shown on your %s" % ("iPad" if form == "tablet" else "phone")}]
    surface = p.get("surface")
    if surface is not None:
        if surface not in ("apps", "hub"):
            raise RecipeError('surface is "apps" or "hub"')
        rules.append({"id": "other_surface", "when": "surface != %s" % _q(surface), "do": "hide", "reason": "Shown in %s" % ("the Hub" if surface == "hub" else "Apps")})
    other = {"do": "show"}
    if p.get("size"):
        other["size"] = p["size"]
    return {"rules": rules, "otherwise": other}


def task_bound(p):
    task = _str(p, "task", what="the agent task's name")
    result_for = _dur(p, "result_for", "12h")
    failed_for = _dur(p, "failed_for", "1d")
    return {"let": {"t": "task(%s)" % _q(task)},
            "rules": [
                {"id": "needs_you", "when": "t.state == 'needs_you'", "priority": 95, "size": "m", "reason": "Needs your answer"},
                {"id": "running", "when": "t.state == 'running'", "priority": 66, "reason": "Working on it, {ago(t.since)} so far"},
                {"id": "failed", "when": "t.state == 'failed' && t.since < %s" % failed_for, "priority": 70, "reason": "It stopped"},
                {"id": "ready", "when": "t.state == 'done' && t.since < %s && (since_used() ?? 365d) > t.since" % result_for, "priority": 82, "reason": "Ready"},
            ],
            "otherwise": {"do": "hide", "reason": "Nothing running"}}


def at_place(p):
    place = _str(p, "place", what="a saved place (home, work, shop)")
    rule = {"id": "here", "when": "at(%s)" % _q(place), "priority": _priority(p, 85), "size": p.get("size") or "m",
            "reason": p.get("reason") or "You are at %s" % place}
    other = {"do": "hide", "reason": "Shows at %s" % place} if _else(p) == "hide" else {"do": "show", "size": "s"}
    return {"rules": [rule], "otherwise": other}


def hub_only_around(p):
    start = _str(p, "start", what="a data path holding the start instant, e.g. data.next.start")
    end = _str(p, "end", what="a data path holding the end instant")
    for v, n in ((start, "start"), (end, "end")):
        if not (v.startswith("data.") and _KEY.match(v[5:])):
            raise RecipeError("%s is data.<path>" % n)
    lead = _dur(p, "lead", "30m")
    return {"rules": [
        {"id": "apps", "when": "surface != 'hub'", "do": "show"},
        {"id": "now", "when": "between(now, %s - 5m, %s)" % (start, end), "priority": 93, "size": "m", "reason": p.get("reason") or "Now"},
        {"id": "soon", "when": "between(now, %s - %s, %s)" % (start, lead, start), "priority": 74, "reason": "In {ago(%s - now)}" % start},
    ], "otherwise": {"do": "hide", "reason": "Back %s before the next one" % lead}}


RECIPES = {
    "restock": (restock, "stock (a track), lead=4d, task?, eta_key? (a data path with the arrival time; the stock then counts purchases from their arrival)"),
    "time_window": (time_window, "from, to, weekdays? (\"weekdays\" | \"weekend\" | [\"mon\", …]), dates?, else=hide|normal, priority=75"),
    "cooldown": (cooldown, "after (event), for (duration), active? ([\"09:00\", \"21:00\"])"),
    "dismissable": (dismissable, "for=7d, done_event?"),
    "until_event": (until_event, "from (event or data.<key>), until (event), linger?"),
    "threshold": (threshold, "value (expression), above | below, clear? + latch?, else=hide|normal"),
    "fresh_only": (fresh_only, "key, stale_after=6h, hide_after?"),
    "new_until_seen": (new_until_seen, "key, max=4h"),
    "chain": (chain, "group, order, done (event), after? (event)"),
    "exclusive": (exclusive, "state_key, when_value=true"),
    "fade_ignored": (fade_ignored, "after=8, rest=14d"),
    "habit": (habit, "window=14d, dormant_after=30d"),
    "deadline": (deadline, "at (data.<path> or a date), window=14d, value?"),
    "per_device": (per_device, "form (phone | tablet), surface?, size?"),
    "task_bound": (task_bound, "task, result_for=12h, failed_for=1d"),
    "at_place": (at_place, "place, else=hide|normal"),
    "hub_only_around": (hub_only_around, "start, end (data paths), lead=30m"),
}


def expand(spec: dict) -> dict:
    name = spec.get("recipe")
    entry = RECIPES.get(name)
    if entry is None:
        from .checker import near
        s = near(str(name), list(RECIPES))
        return {"error": 'unknown recipe "%s"' % name + ('. Did you mean "%s"?' % s if s else ". Recipes: %s" % ", ".join(RECIPES))}
    try:
        out = entry[0](spec)
    except RecipeError as e:
        return {"error": "%s: %s. Parameters: %s" % (name, e, entry[1])}
    return {"spec": out}
