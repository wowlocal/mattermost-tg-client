"""Relex checker and compiler: a relevance spec in source form -> the compiled spec (IR) and diagnostics written as
repair instructions; also Hub scenes and the app's relevance.lock.json.

    compile_spec(spec, known) -> {"ok", "compiled", "diagnostics", "expanded"?}
    compile_scenes(scenes, known) -> the same shape for target "hub"
    build_lock(raw relevance.json bytes, known) -> {"ok", "lock", "diagnostics"}

``known`` is what the checker can check names against: {events: [...] | None, tasks: [...] | None, data: sample |
None, widgets: [...] | None}. None means "unknown, do not check".
"""

from __future__ import annotations

import copy
import hashlib
import json

from . import library as L
from .parser import ParseError, compile_reason, parse, unparse

COMPILER = "relex-py/1.0.0"
DURATION_RESULT = {n for n, f in L.FUNCS.items() if f.get("result") == "duration"}
INSTANT_RESULT = {n for n, f in L.FUNCS.items() if f.get("result") == "instant"}
LENIENT_WORDS = (" and ", " or ", "not ", "===", "!==", "None", "nil", "undefined", "True", "False")


def near(name: str, pool) -> str | None:
    best, bd = None, 99
    for c in pool:
        d = _lev(name, c)
        if d < bd:
            bd, best = d, c
    return best if best is not None and bd <= max(2, len(name) // 3) else None


def _lev(a: str, b: str) -> int:
    prev = list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        cur = [i] + [0] * len(b)
        for j in range(1, len(b) + 1):
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] != b[j - 1]))
        prev = cur
    return prev[len(b)]


def _path(n):
    if isinstance(n, list) and n and n[0] == "var":
        return [n[1]]
    if isinstance(n, list) and n and n[0] == "get" and type(n[2]) in (str, int):
        p = _path(n[1])
        return p + [n[2]] if p else None
    return None


def ir_size(n, depth=1):
    """(nodes, depth) of an IR tree; a scalar is one node."""
    if not isinstance(n, list):
        return 1, depth
    total, deepest = 1, depth
    for x in n[1:] if n and n[0] not in ("var",) else []:
        c, d = ir_size(x, depth + 1)
        total += c
        deepest = max(deepest, d)
    return total, deepest


class Checker:
    def __init__(self, known: dict | None, lets=(), tracks=()):
        k = dict(known or {})
        self.lets = list(lets)
        self.tracks = list(tracks)
        self.data = k.get("data")
        self.tasks = k.get("tasks")
        self.widgets = k.get("widgets")
        events = k.get("events")
        if events is not None:
            ev = set(events)
            for t in self.tasks or []:
                for st in L.TASK_STATES:
                    ev.add(t + "." + st)
            ev.update(L.BUILTIN_EVENTS)
            self.events = sorted(ev)
        else:
            self.events = None
        self.out: list = []

    def say(self, level, where, msg, **extra):
        d = {"level": level, "where": where, "msg": msg}
        d.update({k: v for k, v in extra.items() if v is not None})
        self.out.append(d)

    # --- kinds, for the unit lint ---
    def kind(self, n):
        if type(n) in (int, float) and type(n) is not bool:
            return "duration_literal" if n >= 1000 and any(n % u == 0 for u in L.LIBRARY["units"].values()) else "number"
        if not isinstance(n, list) or not n:
            return None
        op = n[0]
        if op == "var":
            if n[1] == "now":
                return "instant"
            return None
        if op == "get":
            p = n[1]
            if isinstance(p, list) and p and p[0] == "task":
                return {"since": "duration", "at": "instant"}.get(n[2])
            if isinstance(p, list) and p and p[0] == "last" and n[2] == "t":
                return "instant"
            return None
        if op in DURATION_RESULT:
            return "duration"
        if op in INSTANT_RESULT:
            return "instant"
        if op in ("+", "-"):
            a, b = self.kind(n[1]), self.kind(n[2])
            a = "duration" if a == "duration_literal" else a
            b = "duration" if b == "duration_literal" else b
            if a == "instant" and b == "instant" and op == "-":
                return "duration"
            if a == "instant" and b == "duration":
                return "instant"
            if a == "duration" and b == "duration":
                return "duration"
            if b == "instant" and a == "duration" and op == "+":
                return "instant"
        return None

    def walk(self, n, where, in_reason=False):
        if not isinstance(n, list):
            return
        if not n or type(n[0]) is not str:
            self.say("error", where, "not an expression")
            return
        op, args = n[0], n[1:]
        if op == "var":
            name = args[0]
            if name not in L.VARS and name not in self.lets:
                if name in L.FUNCS:
                    self.say("error", where, "%s is a function: write %s(…). %s" % (name, name, L.signature(name)))
                else:
                    s = near(name, L.VARS + self.lets)
                    self.say("error", where, 'unknown name "%s"' % name + (
                        '. Did you mean "%s"?' % s if s else ". Names: %s" % ", ".join(L.VARS)
                        + ("; let: %s" % ", ".join(self.lets) if self.lets else "")))
            return
        if op == "get":
            path = _path(n)
            if path:
                if path[0] not in L.VARS and path[0] not in self.lets:
                    self.walk(["var", path[0]], where)
            else:
                self.walk(args[0], where, in_reason)
                self.walk(args[1], where, in_reason)
            if path and path[0] == "data" and isinstance(self.data, dict) and len(path) > 1:
                cur = self.data
                for i in range(1, len(path)):
                    key = str(path[i])
                    if not isinstance(cur, dict) or key not in cur:
                        pool = list(cur.keys()) if isinstance(cur, dict) else []
                        s = near(key, pool)
                        self.say("warning", where, "data.%s is not in the app's data now" % ".".join(str(x) for x in path[1:i + 1])
                                 + ('. Did you mean "%s"?' % s if s else (". Keys there: %s." % ", ".join(pool[:12]) if pool else "."))
                                 + " A missing value is null, and a comparison with null is false.")
                        break
                    cur = cur[key]
            return
        if op in ("list", "map"):
            for i, x in enumerate(args):
                if op == "map" and i % 2 == 0:
                    if type(x) is not str:
                        self.say("error", where, "a map key is a name or a string")
                    continue
                self.walk(x, where, in_reason)
            return
        if op not in L.OPERATORS:
            f = L.FUNCS.get(op)
            if not f:
                s = near(op, list(L.FUNCS))
                self.say("error", where, "unknown function %s()" % op + (". Did you mean %s()? %s" % (s, L.signature(s)) if s else ""))
            else:
                lo, hi = f["min"], f["max"]
                if not lo <= len(args) <= hi:
                    self.say("error", where, "%s() takes %s argument%s, got %d. %s" % (
                        op, lo if lo == hi else "%d to %d" % (lo, hi), "" if hi == 1 else "s", len(args), L.signature(op)))
                if op in L.REASON_ONLY and not in_reason:
                    self.say("error", where, "%s() makes words for a reason; use it only inside {…} in a reason" % op)
                if op in L.EVENT_ARG and args:
                    a = args[0]
                    if type(a) is not str:
                        self.say("error", where, "%s() takes the event's name as a string literal. %s" % (op, L.signature(op)))
                    elif self.events is not None and a not in self.events:
                        s = near(a, self.events)
                        self.say("warning", where, 'nothing emits the event "%s"' % a + (
                            '. Did you mean "%s"?' % s if s else ""
                        ) + '. It comes from relay.event("%s") in the app\'s code, a task named in relay.agent.task, or the bot (relay_relevance action event).' % a)
                if op in L.TRACK_ARG:
                    a = args[0] if args else None
                    if type(a) is not str or a not in self.tracks:
                        s = near(a, self.tracks) if type(a) is str else None
                        self.say("error", where, '%s() needs a name declared under "track"' % op + (
                            '. Did you mean "%s"?' % s if s else (": %s" % ", ".join(self.tracks) if self.tracks else ". This spec declares none.")))
                if op in L.TASK_ARG and args and type(args[0]) is str and self.tasks is not None and args[0] not in self.tasks:
                    s = near(args[0], self.tasks)
                    self.say("warning", where, 'no task is named "%s"' % args[0] + (
                        '. Did you mean "%s"?' % s if s else (". Tasks: %s" % ", ".join(self.tasks) if self.tasks else ". The app starts no relay.agent.task with a name.")))
                if op == "visible" and args and type(args[0]) is str and "/" not in args[0] and self.widgets is not None and args[0] not in self.widgets:
                    s = near(args[0], self.widgets)
                    self.say("warning", where, 'the app has no widget "%s"' % args[0] + ('. Did you mean "%s"?' % s if s else ""))
                if op == "time_between":
                    for x in args:
                        if type(x) is str and not _clock_ok(x):
                            self.say("error", where, 'time_between() takes clock times like "07:00" or "21:30" (got "%s")' % x)
                if op in ("date_between", "days_until"):
                    for x in args:
                        if type(x) is str and not _date_ok(x, op == "date_between"):
                            self.say("error", where, '%s() takes %s (got "%s")' % (op, '"MM-DD" or "YYYY-MM-DD"' if op == "date_between" else '"YYYY-MM-DD"', x))
                if op == "round" and len(args) > 1 and not (type(args[1]) is int and -15 <= args[1] <= 15):
                    self.say("warning", where, "round(x, digits): digits is a whole number from -15 to 15")
            for x in args:
                self.walk(x, where, in_reason)
            return
        if op in ("<", "<=", ">", ">=", "==", "!="):
            a, b = args
            ka, kb = self.kind(a), self.kind(b)
            small = lambda x: type(x) in (int, float) and 0 < x < 1000

            def dur_side(x, k):
                return k == "duration"
            if (dur_side(a, ka) and small(b)) or (dur_side(b, kb) and small(a)):
                v = b if dur_side(a, ka) else a
                f = unparse(a if dur_side(a, ka) else b)
                vv = int(v) if float(v).is_integer() else v
                self.say("warning", where, "%s is in milliseconds, and %s is %s ms. Write a duration: %sd, %sh or %sm." % (f, vv, vv, vv, vv, vv))
            if {ka, kb} == {"instant", "duration"}:
                self.say("warning", where, "this compares an instant with a duration (%s). An instant is a point in time "
                         "(now, runout_at(), data timestamps); a duration is a length (since(), age(), 3d)." % unparse(n))
            if {ka, kb} == {"instant", "duration_literal"}:
                lit = a if kb == "instant" else b
                self.say("warning", where, "this compares an instant with %s, a length of time. Compare with now: for example now - x > %s, or since(…) > %s"
                         % (unparse(lit), unparse(lit), unparse(lit)))
            lit = a if type(a) is str else (b if type(b) is str else None)
            is_var = lambda x, nm: isinstance(x, list) and x[:2] == ["var", nm]
            if lit is not None and (is_var(a, "weekday") or is_var(b, "weekday")) and lit not in L.WEEKDAYS:
                self.say("error", where, 'weekday is one of %s (got "%s")' % (", ".join(L.WEEKDAYS), lit))
            if lit is not None and (is_var(a, "daypart") or is_var(b, "daypart")) and lit not in L.DAYPARTS:
                self.say("error", where, 'daypart is one of night (0–6), morning (6–12), afternoon (12–18), evening (18–24) (got "%s")' % lit)
            if lit is not None and (is_var(a, "surface") or is_var(b, "surface")) and lit not in L.LIBRARY["surfaces"]:
                self.say("error", where, 'surface is "apps" or "hub" (got "%s")' % lit)
            numv = a if type(a) in (int, float) else (b if type(b) in (int, float) else None)
            if numv is not None and (is_var(a, "hour") or is_var(b, "hour")) and not 0 <= numv <= 24:
                self.say("error", where, "hour is 0 to 23 (got %s)" % numv)
            if lit is not None:
                for side in (a, b):
                    if isinstance(side, list) and side[:1] == ["get"] and side[2:3] == ["state"] and isinstance(side[1], list) and side[1][:1] == ["task"]:
                        if lit not in L.LIBRARY["task_view_states"]:
                            self.say("error", where, 'a task\'s state is one of %s (got "%s"; "started" reads as "running")' % (", ".join(L.LIBRARY["task_view_states"]), lit))
        if op in ("/", "*") and any(isinstance(x, list) and x[:1] == ["rate"] for x in args):
            self.say("warning", where, "this works out a run-out from rate() by hand: runout_in('<stock>') and "
                     "runout_at('<stock>') already use what is left now and the learned pace (a purchase's leftover, "
                     "deliveries still to come); compute from them instead")
        if op == "-":
            ka, kb = self.kind(args[0]), self.kind(args[1])
            if ka == "instant" and kb == "duration" and isinstance(args[1], list) and (args[1][0] in DURATION_RESULT or args[1][0] == "get"):
                self.say("warning", where, "%s is already a duration (how long ago), so now - it is the instant it happened. "
                         "Compare the duration directly: %s < 2d" % (unparse(args[1]), unparse(args[1])))
        if op == "in" and isinstance(args[0], list) and args[0][:2] == ["var", "weekday"] and isinstance(args[1], list) and args[1][:1] == ["list"]:
            for x in args[1][1:]:
                if type(x) is str and x not in L.WEEKDAYS:
                    self.say("error", where, 'weekday is one of %s (got "%s")' % (", ".join(L.WEEKDAYS), x))
        for x in args:
            self.walk(x, where, in_reason)


def _clock_ok(s):
    parts = s.split(":")
    return len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit() and len(parts[1]) == 2 and int(parts[0]) <= 24 and int(parts[1]) <= 59


def _date_ok(s, month_day):
    import re
    if re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", s):
        return True
    return month_day and re.fullmatch(r"[0-9]{2}-[0-9]{2}", s) is not None


def _expr(ck: Checker, src, where):
    """Parse and check one expression; the IR or None."""
    if isinstance(src, bool) or src is None or type(src) in (int, float):
        return src
    if not isinstance(src, str):
        ck.say("error", where, "an expression is text, e.g. \"since('bought') > 3d\" (got %s)" % json.dumps(src)[:40])
        return None
    try:
        ir = parse(src)
    except ParseError as e:
        s = str(src)
        ck.say("error", where, "%s (column %d: %s⟨here⟩%s)" % (e, e.pos + 1, s[max(0, e.pos - 12):e.pos], s[e.pos:e.pos + 12]), column=e.pos + 1)
        return None
    _limits(ck, ir, where)
    ck.walk(ir, where)
    padded = " " + src + " "
    if any(w in padded for w in LENIENT_WORDS):
        ck.say("info", where, "accepted; the canonical spelling is: %s" % unparse(ir), canonical=unparse(ir))
    return ir


def _limits(ck: Checker, ir, where):
    nodes, depth = ir_size(ir)
    if nodes > L.LIMITS["ir_nodes"]:
        ck.say("error", where, "the expression has %d nodes; at most %d. Name parts of it under \"let\"." % (nodes, L.LIMITS["ir_nodes"]))
    if depth > L.LIMITS["ir_depth"]:
        ck.say("error", where, "the expression nests %d deep; at most %d. Name parts of it under \"let\"." % (depth, L.LIMITS["ir_depth"]))


def _duration(value, ck: Checker, where):
    """A duration given as a number (ms) or text ("15m"); ms or None."""
    if type(value) in (int, float) and not isinstance(value, bool):
        return value
    if isinstance(value, str):
        try:
            ir = parse(value)
        except ParseError:
            ir = None
        if type(ir) in (int, float):
            return ir
    ck.say("error", where, 'a duration like "15m", "6h" or "3d" (got %s)' % json.dumps(value))
    return None


def _outcome(ck: Checker, r: dict, where: str, when_src) -> dict:
    o = {"do": r.get("do", "show") or "show"}
    if o["do"] not in ("show", "hide"):
        ck.say("error", where, '"do" is "show" or "hide" (got "%s"). To raise or lower a shown widget, set "priority" '
               "(0–100; 70 and above is promoted, 30 and below goes last)." % r.get("do"))
    if r.get("priority") is not None:
        p = r["priority"]
        if type(p) in (int, float) and not isinstance(p, bool):
            if not 0 <= p <= 100:
                ck.say("error", where, "priority is 0 to 100 (got %s)" % p)
            if p >= 95 and not any(w in str(when_src or "") for w in ("needs_you", "failed")):
                ck.say("warning", where, "a fixed priority of 95 or more is for a task that needs the person right now; "
                       "other widgets lose their place to it. Use 70–89 for promoted.")
            o["priority"] = p
        else:
            o["priority"] = _expr(ck, p, where + ".priority")
            if type(o["priority"]) in (int, float) and not 0 <= o["priority"] <= 100:
                ck.say("error", where, "priority is 0 to 100 (got %s)" % o["priority"])
    if r.get("size") is not None:
        if r["size"] not in L.LIBRARY["sizes"]:
            ck.say("error", where, 'size is "s", "m" or "l" (got "%s")' % r["size"])
        o["size"] = r["size"]
    if r.get("reason") is not None:
        try:
            o["reason"] = compile_reason(r["reason"])
            for part in o["reason"]:
                if isinstance(part, dict):
                    _limits(ck, part["ir"], where + ".reason")
                    ck.walk(part["ir"], where + ".reason", in_reason=True)
        except ParseError as e:
            ck.say("error", where + ".reason", "%s (column %d)" % (e, e.pos + 1), column=e.pos + 1)
    elif o["do"] == "hide":
        ck.say("warning", where, 'a hiding rule has no "reason": the person sees why a widget is hidden, and when it '
               'comes back, in the "Hidden for now" list ("Back on Monday at 07:00")')
    if r.get("face") is not None:
        o["face"] = str(r["face"])
    if r.get("recheck") is not None:
        ms = _duration(r["recheck"], ck, where + ".recheck")
        if ms is not None:
            o["recheck"] = max(L.LIMITS["recheck_min_ms"], ms)
    return o


def _check_track(ck: Checker, name, t, where):
    if not isinstance(t, dict):
        ck.say("error", where, 'a track is {"kind": "stock", "add": {...}, "rate": {...}}')
        return
    if t.get("kind", "stock") != "stock":
        ck.say("error", where, 'the only kind is "stock" (got "%s")' % t.get("kind"))
    if not t.get("add") and not t.get("set"):
        ck.say("error", where, 'a stock needs "add" ({"on": event, "amount": number or prop}) or "set"')
    rate = t.get("rate") if isinstance(t.get("rate"), dict) else None
    if not t.get("use") and not (rate and (type(rate.get("per_day")) in (int, float) or rate.get("learn") is True)):
        ck.say("error", where, 'without "use" events a stock needs "rate": {"per_day": n} (and "learn": true to learn it from the purchases)')
    add = t.get("add") if isinstance(t.get("add"), dict) else None
    if add and isinstance(add.get("on"), str) and add["on"].endswith(".done") and not add.get("at"):
        ck.say("warning", where + ".add", 'a purchase made by a task usually arrives after the task is done: if its result '
               'has the arrival time (delivery_at, say), set "at" to that prop, so the stock counts from the arrival'
               + (' and the learned pace runs from arrival to arrival (otherwise the days in transit count as use)'
                  if rate and rate.get("learn") is True else ''))
    for part in ("add", "use", "set"):
        p = t.get(part)
        if p is None:
            continue
        if not isinstance(p, dict) or type(p.get("on")) is not str:
            ck.say("error", "%s.%s" % (where, part), '%s is {"on": "<event>", "amount": number or "<prop>"}' % part)
            continue
        if ck.events is not None and p["on"] not in ck.events:
            s = near(p["on"], ck.events)
            ck.say("warning", "%s.%s" % (where, part), 'nothing emits the event "%s"' % p["on"] + ('. Did you mean "%s"?' % s if s else ""))


def compile_spec(spec, known: dict | None = None) -> dict:
    """A widget's spec (source form, or a recipe) -> {"ok", "compiled", "diagnostics", "expanded"?}."""
    from . import recipes
    diags: list = []
    expanded = None
    if isinstance(spec, dict) and spec.get("recipe"):
        exp = recipes.expand(spec)
        if exp.get("error"):
            return {"ok": False, "compiled": None, "diagnostics": [{"level": "error", "where": "recipe", "msg": exp["error"]}]}
        expanded = exp["spec"]
        spec = expanded
    if not isinstance(spec, dict):
        return {"ok": False, "compiled": None, "diagnostics": [{"level": "error", "where": "spec", "msg": "a spec is an object: {\"rules\": [...], \"otherwise\": {...}}"}]}
    size = len(json.dumps(spec, ensure_ascii=False).encode())
    lets = spec.get("let") if isinstance(spec.get("let"), dict) else {}
    tracks = spec.get("track") if isinstance(spec.get("track"), dict) else {}
    ck = Checker(known, lets=list(lets), tracks=list(tracks))
    ck.out = diags
    if size > L.LIMITS["spec_source_bytes"]:
        ck.say("error", "spec", "the spec is %d bytes; at most %d" % (size, L.LIMITS["spec_source_bytes"]))
    for key in spec:
        if key not in L.LIBRARY["spec"]["keys"]:
            s = near(key, L.LIBRARY["spec"]["keys"])
            ck.say("warning", key, 'unknown key "%s" (ignored)' % key + ('. Did you mean "%s"?' % s if s else ""))
    rules_src = spec.get("rules") if isinstance(spec.get("rules"), list) else []
    if spec.get("rules") is not None and not isinstance(spec.get("rules"), list):
        ck.say("error", "rules", "rules is a list of {id, when, do?, priority?, size?, reason?}")
    if len(rules_src) > L.LIMITS["rules"]:
        ck.say("error", "rules", "%d rules; at most %d" % (len(rules_src), L.LIMITS["rules"]))
    if len(lets) > L.LIMITS["lets"]:
        ck.say("error", "let", "%d lets; at most %d" % (len(lets), L.LIMITS["lets"]))
    if len(tracks) > L.LIMITS["tracks"]:
        ck.say("error", "track", "%d tracks; at most %d" % (len(tracks), L.LIMITS["tracks"]))
    out = {"v": L.IR_VERSION, "track": copy.deepcopy(tracks), "lets": {}, "rules": [], "otherwise": None, "group": None}
    for name, t in tracks.items():
        _check_track(ck, name, t, "track.%s" % name)
    for name, src in lets.items():
        if name in L.VARS:
            ck.say("error", "let.%s" % name, '"%s" is a built-in name; pick another' % name)
        out["lets"][name] = _expr(ck, src, "let.%s" % name)
    seen = set()
    for i, r in enumerate(rules_src):
        if not isinstance(r, dict):
            ck.say("error", "rules[%d]" % i, "a rule is {id, when, do?, priority?, size?, reason?}")
            continue
        where = "rules[%d]" % i + (" (%s)" % r["id"] if r.get("id") else "")
        rid = r.get("id")
        if not rid or type(rid) is not str:
            ck.say("error", where, 'a rule needs an "id" (it names the rule in explanations and is the widget\'s face)')
        elif rid in seen or rid == "otherwise":
            ck.say("error", where, 'two rules are named "%s"' % rid if rid in seen else '"otherwise" is reserved; name the rule differently')
        seen.add(rid)
        for key in r:
            if key not in L.LIBRARY["spec"]["rule_keys"]:
                s = near(key, L.LIBRARY["spec"]["rule_keys"])
                ck.say("warning", where, 'unknown key "%s" in a rule (ignored)' % key + ('. Did you mean "%s"?' % s if s else ""))
        if "when" not in r:
            ck.say("error", where, 'a rule needs "when"; what applies when no rule matches goes in "otherwise"')
        c = {"id": rid, "when": _expr(ck, r.get("when"), where + ".when") if "when" in r else None}
        c.update(_outcome(ck, r, where, r.get("when")))
        if c["when"] is True and i < len(rules_src) - 1:
            ck.say("warning", where, "this rule always matches, so the rules after it never run")
        out["rules"].append(c)
    other = spec.get("otherwise") if isinstance(spec.get("otherwise"), dict) else {}
    if "when" in other:
        ck.say("error", "otherwise", '"otherwise" has no "when": it applies when no rule matches')
    out["otherwise"] = dict({"id": "otherwise"}, **_outcome(ck, other, "otherwise", None))
    if not rules_src:
        ck.say("warning", "rules", "no rules: the widget is always shown (a widget with no spec is shown too)")
    g = spec.get("group")
    if g is not None:
        if not isinstance(g, dict) or type(g.get("id")) is not str or not g.get("id"):
            ck.say("error", "group", 'group is {"id": "setup", "pick": "first" | "best", "max": 1, "order": 2}')
        else:
            if g.get("pick", "first") not in L.LIBRARY["spec"]["group_picks"]:
                ck.say("error", "group", 'group.pick is "first" (lowest order: chains) or "best" (highest priority)')
            mx = g.get("max", 1)
            if not (type(mx) is int and 1 <= mx <= L.LIMITS["group_max"]):
                ck.say("error", "group", "group.max is a whole number from 1 to %d" % L.LIMITS["group_max"])
            if g.get("order") is not None and (type(g.get("order")) not in (int, float) or abs(g["order"]) > 1e9):
                ck.say("error", "group", "group.order is a number")
            if g.get("pick", "first") == "first" and type(g.get("order")) not in (int, float):
                ck.say("error", "group", 'group.order (a number) decides who goes first when pick is "first"')
            out["group"] = {"id": g["id"], "pick": g.get("pick", "first"), "max": mx, "order": g.get("order", 0)}
    result = {"ok": not any(d["level"] == "error" for d in diags), "compiled": out, "diagnostics": diags}
    if expanded is not None:
        result["expanded"] = expanded
    return result


def compile_scenes(src, known: dict | None = None) -> dict:
    """Hub scenes (target "hub"): {"scenes": [{id, name?, when, priority?, slots: [{widget, size?, priority?}]}],
    "let"?, "otherwise"?: {"slots": "all" | [...]}} -> compiled."""
    diags: list = []
    if isinstance(src, list):
        src = {"scenes": src}
    if not isinstance(src, dict) or not isinstance(src.get("scenes"), list):
        return {"ok": False, "compiled": None, "diagnostics": [{"level": "error", "where": "scenes", "msg": 'scenes is a list: [{"id": "morning", "when": "...", "slots": [{"widget": "weather", "size": "m"}]}]'}]}
    lets = src.get("let") if isinstance(src.get("let"), dict) else {}
    ck = Checker(known, lets=list(lets))
    ck.out = diags
    widgets = ck.widgets
    out = {"v": L.IR_VERSION, "lets": {}, "scenes": [], "otherwise": {"slots": "all"}}
    if len(lets) > L.LIMITS["lets"]:
        ck.say("error", "let", "%d lets; at most %d" % (len(lets), L.LIMITS["lets"]))
    for name, e in lets.items():
        if name in L.VARS:
            ck.say("error", "let.%s" % name, '"%s" is a built-in name; pick another' % name)
        out["lets"][name] = _expr(ck, e, "let.%s" % name)
    if len(src["scenes"]) > L.LIMITS["scenes"]:
        ck.say("error", "scenes", "%d scenes; at most %d" % (len(src["scenes"]), L.LIMITS["scenes"]))

    def slots_of(slots, where):
        if slots == "all":
            return "all"
        if not isinstance(slots, list):
            ck.say("error", where, 'slots is a list of {"widget": slug, "size"?: "s"|"m"|"l", "priority"?: n}, or "all"')
            return []
        if len(slots) > L.LIMITS["scene_slots"]:
            ck.say("error", where, "%d slots; at most %d" % (len(slots), L.LIMITS["scene_slots"]))
        res = []
        for j, s in enumerate(slots):
            if isinstance(s, str):
                s = {"widget": s}
            if not isinstance(s, dict) or type(s.get("widget")) is not str:
                ck.say("error", "%s[%d]" % (where, j), 'a slot is {"widget": "<your Hub widget slug>", "size"?: "m"}')
                continue
            if widgets is not None and s["widget"] not in widgets:
                near_ = near(s["widget"], widgets)
                ck.say("warning", "%s[%d]" % (where, j), 'you have no Hub widget "%s"' % s["widget"] + ('. Did you mean "%s"?' % near_ if near_ else (". Yours: %s" % ", ".join(widgets) if widgets else "")))
            slot = {"widget": s["widget"]}
            if s.get("size") is not None:
                if s["size"] not in L.LIBRARY["sizes"]:
                    ck.say("error", "%s[%d]" % (where, j), 'size is "s", "m" or "l"')
                slot["size"] = s["size"]
            if s.get("priority") is not None:
                if type(s["priority"]) not in (int, float) or not 0 <= s["priority"] <= 100:
                    ck.say("error", "%s[%d]" % (where, j), "a slot's priority is a number from 0 to 100")
                slot["priority"] = s["priority"]
            res.append(slot)
        return res

    seen = set()
    for i, sc in enumerate(src["scenes"]):
        where = "scenes[%d]" % i + (" (%s)" % sc.get("id") if isinstance(sc, dict) and sc.get("id") else "")
        if not isinstance(sc, dict):
            ck.say("error", where, "a scene is {id, name?, when, priority?, slots}")
            continue
        if type(sc.get("id")) is not str or not sc["id"] or sc["id"] in seen:
            ck.say("error", where, "each scene needs its own id")
        seen.add(sc.get("id"))
        c = {"id": sc.get("id"), "name": str(sc.get("name") or sc.get("id") or "")[:40],
             "when": _expr(ck, sc.get("when"), where + ".when") if "when" in sc else None}
        if "when" not in sc:
            ck.say("error", where, 'a scene needs "when"')
        if sc.get("priority") is not None:
            p = sc["priority"]
            c["priority"] = p if type(p) in (int, float) else _expr(ck, p, where + ".priority")
            if type(c["priority"]) in (int, float) and not 0 <= c["priority"] <= 100:
                ck.say("error", where, "priority is 0 to 100")
        c["slots"] = slots_of(sc.get("slots"), where + ".slots")
        out["scenes"].append(c)
    if isinstance(src.get("otherwise"), dict) and "slots" in src["otherwise"]:
        out["otherwise"] = {"slots": slots_of(src["otherwise"]["slots"], "otherwise.slots")}
    return {"ok": not any(d["level"] == "error" for d in diags), "compiled": out, "diagnostics": diags}


def spec_hash(compiled) -> str:
    return hashlib.sha256(json.dumps(compiled, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()[:16]


def build_lock(raw: bytes, known: dict | None = None) -> dict:
    """relevance.json (bytes) -> {"ok", "lock", "diagnostics", "source"}. The lock is what devices read:
    {"v": 1, "ir": 1, "compiler", "source_sha256", "widgets": {id: {"hash", "spec"}}, "icon"?: {"hash", "spec"}}."""
    diags: list = []
    try:
        source = json.loads(raw.decode("utf-8") if isinstance(raw, (bytes, bytearray)) else raw)
    except (ValueError, UnicodeDecodeError) as e:
        return {"ok": False, "lock": None, "diagnostics": [{"level": "error", "where": "relevance.json", "msg": "not valid JSON: %s" % e}]}
    if not isinstance(source, dict) or not (isinstance(source.get("widgets"), dict) or "icon" in source):
        return {"ok": False, "lock": None, "diagnostics": [{"level": "error", "where": "relevance.json",
                "msg": 'relevance.json is {"widgets": {"<widget id>": spec, ...}, "icon": spec?} (a spec: {"rules": [...], "otherwise": {...}} or {"recipe": ...})'}]}
    for key in source:
        if key not in ("widgets", "icon", "v"):
            diags.append({"level": "warning", "where": "relevance.json", "msg": 'unknown key "%s" (ignored)' % key})
    lock = {"v": 1, "ir": L.IR_VERSION, "compiler": COMPILER,
            "source_sha256": hashlib.sha256(raw if isinstance(raw, (bytes, bytearray)) else raw.encode()).hexdigest(),
            "widgets": {}}
    widgets_known = (known or {}).get("widgets")
    for wid, spec in (source.get("widgets") or {}).items():
        if widgets_known is not None and wid not in widgets_known:
            s = near(wid, widgets_known)
            diags.append({"level": "error", "where": "widgets.%s" % wid, "msg": 'relay.json declares no widget "%s"' % wid
                          + ('. Did you mean "%s"?' % s if s else (". Widgets: %s" % ", ".join(widgets_known) if widgets_known else ""))})
        res = compile_spec(spec, known)
        for d in res["diagnostics"]:
            diags.append(dict(d, where="widgets.%s.%s" % (wid, d["where"])))
        if res["compiled"] is not None:
            lock["widgets"][wid] = {"hash": spec_hash(res["compiled"]), "spec": res["compiled"]}
    if source.get("icon") is not None:
        res = compile_spec(source["icon"], known)
        for d in res["diagnostics"]:
            diags.append(dict(d, where="icon.%s" % d["where"]))
        if res["compiled"] is not None:
            lock["icon"] = {"hash": spec_hash(res["compiled"]), "spec": res["compiled"]}
    ok = not any(d["level"] == "error" for d in diags)
    if ok and len(json.dumps(lock).encode()) > L.LIMITS["lock_bytes"]:
        diags.append({"level": "error", "where": "relevance.json", "msg": "the compiled lock is over %d bytes" % L.LIMITS["lock_bytes"]})
        ok = False
    return {"ok": ok, "lock": lock if ok else None, "diagnostics": diags, "source": source}
