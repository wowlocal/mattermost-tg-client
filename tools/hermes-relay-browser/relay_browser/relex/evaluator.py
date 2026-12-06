"""Relex evaluator: compiled IR (JSON) -> value with an exact horizon; a compiled spec -> a verdict.

This is the Python reference of infra/relay-browser/relevance/SPEC.md (IR version 1). The device evaluators (Swift in
RelayAppsCore/Relevance, Java in relay-agent) must agree with it on every vector in relevance/vectors/.

A value during evaluation is a tuple (v, s, h): the value now, its slope per ms (a number that moves with time:
1 for ``now`` and ``since()``, the negative consumption rate for a stock, else 0) and its horizon (the earliest
future instant at which it can change for a reason other than moving smoothly; INF: never). Comparisons of two
time-affine numbers solve for their crossing, so ``since("x") > 3d`` knows exactly when it flips.

Pure standard library, Python 3.9+. No randomness, no I/O, no clock other than ``ctx["now"]``.
"""

from __future__ import annotations

import math
import re

INF = float("inf")
S = 1000
M = 60 * S
H = 60 * M
D = 24 * H
W = 7 * D
TICK = 5 * M                 # conditions over values that are not affine in time
RANK_TICK = 6 * TICK         # priorities and wording
STALE_TASK = 30 * M          # a running task with no event for this long reads as failed ("stale")
MAX_STEPS = 2000
MAX_LIST = 500
IR_VERSION = 1
WEEKDAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
DAYPARTS = ((0, "night"), (6, "morning"), (12, "afternoon"), (18, "evening"))
TASK_STATES = ("started", "needs_you", "done", "failed", "cancelled")
USE_EVENTS = ("tap", "open", "action")
SCORE_W = (("urgency", 40.0), ("value", 25.0), ("habit", 20.0), ("freshness", 15.0))
DAY_NAMES = {"mon": "Mon", "tue": "Tue", "wed": "Wed", "thu": "Thu", "fri": "Fri", "sat": "Sat", "sun": "Sun"}
_CLOCK = re.compile(r"([0-9]{1,2}):([0-9]{2})")
_MD = re.compile(r"(?:([0-9]{4})-)?([0-9]{2})-([0-9]{2})")
_DATE = re.compile(r"([0-9]{4})-([0-9]{2})-([0-9]{2})(?:T([0-9]{2}):([0-9]{2}))?")


class RelexError(Exception):
    """An expression that cannot be evaluated (the step budget, a let that refers to itself, an unknown function)."""

    def __init__(self, msg: str, code: str = "error"):
        super().__init__(msg)
        self.code = code


class Moving(dict):
    """A map some of whose keys move with time (``task(name).since``): ``get`` hands out the key's slope."""

    __slots__ = ("slopes",)

    def __init__(self, items, slopes):
        super().__init__(items)
        self.slopes = slopes


# ---------- values ----------

def is_num(x) -> bool:
    t = type(x)
    return (t is float and math.isfinite(x)) or t is int


def num(x):
    """A finite number or None: every arithmetic result passes through here (no NaN, no infinity)."""
    if x is None:
        return None
    return x if math.isfinite(x) else None


def _float(n: int):
    """An integer from JSON as a number; one too large for a double is null."""
    try:
        return float(n)
    except OverflowError:
        return None


def floor(x: float) -> float:
    return float(math.floor(x))


def round_half_up(x: float) -> float:
    """Half up toward +infinity, exact at 0.49999999999999994 (not floor(x + 0.5), not banker's)."""
    f = math.floor(x)
    return float(f + 1) if x - f >= 0.5 else float(f)


def same(a, b) -> bool:
    """Structural equality; a boolean never equals a number; strings by Unicode scalar values."""
    ta, tb = type(a), type(b)
    if ta is bool or tb is bool:
        return a is b
    if is_num(a) and is_num(b):
        return a == b
    if a is None or b is None:
        return a is None and b is None
    if ta is str and tb is str:
        return a == b
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    if isinstance(a, dict) and isinstance(b, dict):
        return len(a) == len(b) and all(k in b and same(v, b[k]) for k, v in a.items())
    return False


def key_of(k):
    """A map key from a value: a string, or an integral number as its decimal digits; else None."""
    if type(k) is str:
        return k
    if is_num(k) and float(k).is_integer():
        return str(int(k))
    return None


def index_of(k, n):
    if is_num(k) and float(k).is_integer() and 0 <= k < n:
        return int(k)
    return None


def format_number(x) -> str:
    """A number in a reason: at most one decimal (half up), no exponent, -0 as 0."""
    n = int(round_half_up(x * 10))
    sign = "-" if n < 0 else ""
    n = abs(n)
    whole, tenth = divmod(n, 10)
    return sign + str(whole) + ("." + str(tenth) if tenth else "")


def text_of(v) -> str:
    if v is None:
        return "?"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if is_num(v):
        return format_number(v)
    if type(v) is str:
        return v
    return "?"


def jsonable(x):
    """Integral floats as ints, for output (verdicts, simulator, vectors)."""
    if type(x) is float and x.is_integer() and abs(x) < 2 ** 53:
        return int(x)
    if isinstance(x, dict):
        return {k: jsonable(v) for k, v in x.items()}
    if isinstance(x, list):
        return [jsonable(v) for v in x]
    return x


# ---------- time zones ----------

class Zone:
    """The device's zone: an IANA name (``ctx.tz``) or a fixed offset in minutes (``ctx.tzOffsetMin``)."""

    def __init__(self, ctx: dict):
        self.fixed = None
        self.zone = None
        name = ctx.get("tz")
        if isinstance(name, str) and name:
            try:
                from zoneinfo import ZoneInfo
                self.zone = ZoneInfo(name)
            except Exception:
                self.zone = None
        if self.zone is None:
            off = ctx.get("tzOffsetMin")
            self.fixed = (off if is_num(off) else 0) * M

    def offset(self, t: float) -> float:
        """The zone's UTC offset in ms at the instant t."""
        if self.zone is None:
            return self.fixed
        import datetime
        sec = math.floor(t / 1000)
        dt = datetime.datetime.fromtimestamp(sec, datetime.timezone.utc).astimezone(self.zone)
        return dt.utcoffset().total_seconds() * 1000

    def transition(self, now: float, h: float) -> float:
        """A calendar horizon h computed with offset(now), capped at the first instant in (now, h] at which the
        offset differs from offset(now) (a daylight-saving change), found to the millisecond."""
        if self.zone is None or h == INF:
            return h
        off0 = self.offset(now)
        if self.offset(h) == off0:
            return h
        lo, hi = now, h
        while hi - lo > 1:
            mid = math.floor((lo + hi) / 2)
            if self.offset(mid) == off0:
                lo = mid
            else:
                hi = mid
        return hi


def _civil_from_days(z: int):
    z += 719468
    era = z // 146097
    doe = z - era * 146097
    yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    y = yoe + era * 400
    doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    mp = (5 * doy + 2) // 153
    d = doy - (153 * mp + 2) // 5 + 1
    m = mp + 3 if mp < 10 else mp - 9
    return (y + 1 if m <= 2 else y), m, d


def _days_from_civil(y: int, m: int, d: int) -> int:
    y -= 1 if m <= 2 else 0
    era = y // 400
    yoe = y - era * 400
    doy = (153 * (m + (-3 if m > 2 else 9)) + 2) // 5 + d - 1
    doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


class Parts:
    __slots__ = ("day_start", "ms", "hour", "minute", "weekday", "y", "mo", "dom", "off")


def local_parts(zone: Zone, t: float) -> Parts:
    off = zone.offset(t)
    local = t + off
    days = math.floor(local / D)
    p = Parts()
    p.off = off
    p.day_start = days * D - off          # the UTC instant of local midnight, with today's offset
    p.ms = local - days * D
    p.hour = float(math.floor(p.ms / H))
    p.minute = float(math.floor((p.ms % H) / M))
    p.weekday = WEEKDAYS[(days + 3) % 7]   # 1970-01-01 was a Thursday
    p.y, p.mo, p.dom = _civil_from_days(days)
    return p


def pad(n) -> str:
    return ("0" if n < 10 else "") + str(int(n))


def parse_clock(s):
    m = _CLOCK.fullmatch(s) if type(s) is str else None
    if not m or int(m.group(1)) > 24 or int(m.group(2)) > 59:
        return None
    return int(m.group(1)) * H + int(m.group(2)) * M


# ---------- environment ----------

class Env:
    pass


def _event_t(e):
    t = e.get("t") if isinstance(e, dict) else None
    return t if is_num(t) else None


def sort_events(events) -> list:
    """Valid events ordered by (t, id); events with equal keys keep their order (a stable sort)."""
    out = []
    for e in events or []:
        if isinstance(e, dict) and _event_t(e) is not None and type(e.get("type")) is str:
            out.append(e)
    out.sort(key=lambda e: (e["t"], e.get("id") if type(e.get("id")) is str else ""))
    return out


def make_env(compiled: dict, ctx: dict) -> Env:
    E = Env()
    E.ctx = ctx
    E.spec = compiled or {}
    lets = E.spec.get("lets")
    E.lets = lets if isinstance(lets, dict) else {}
    E.now = ctx.get("now")
    if not is_num(E.now):
        raise RelexError("ctx.now is not a number")
    E.events = sort_events(ctx.get("events"))
    E.past = [e for e in E.events if e["t"] <= E.now]
    E.zone = Zone(ctx)
    E.widget = ctx.get("widget")
    E.app = ctx.get("app")
    E.tracks = {}
    E.let_cache = {}
    E.let_stack = []
    E.steps = 0
    E.max_steps = ctx.get("maxSteps") if is_num(ctx.get("maxSteps")) else MAX_STEPS
    E.tick = TICK
    E.local = None
    return E


def parts(E) -> Parts:
    if E.local is None:
        E.local = local_parts(E.zone, E.now)
    return E.local


def cal(E, h):
    """A calendar horizon, capped at a zone transition."""
    return E.zone.transition(E.now, h)


def K(v, h=INF):
    return (v, 0.0, h)


def _obj(name, E):
    v = E.ctx.get(name)
    return v if isinstance(v, dict) else {}


def events_of(E, typ):
    return [e for e in E.past if e["type"] == typ]


def self_events(E, types):
    w = E.widget
    out = []
    for e in E.past:
        if e["type"] in types:
            ew = e.get("widget")
            if not ew or not w or ew == w:
                out.append(e)
    return out


def window_count(E, lst, win):
    if not is_num(win):
        return (float(len(lst)), 0.0, INF)
    lim = E.now - win
    h = INF
    n = 0
    for e in lst:
        if e["t"] > lim:
            n += 1
            h = min(h, e["t"] + win)
    return (float(n), 0.0, h)


# ---------- stocks ----------

def track(E, name):
    """A tracked stock, derived from the event log on every evaluation (SPEC.md, "Stocks")."""
    cfgs = E.spec.get("track") or {}
    if type(name) is not str or not isinstance(cfgs, dict) or not isinstance(cfgs.get(name), dict):
        return None
    if name in E.tracks:
        return E.tracks[name]
    cfg = cfgs[name]
    now = E.now

    def amount(rule, e):
        a = rule.get("amount")
        if is_num(a):
            return a
        props = e.get("props")
        v = props.get(a) if (type(a) is str and isinstance(props, dict)) else None
        if is_num(v):
            return v
        d = rule.get("default")
        return d if is_num(d) else 0.0

    def effective(rule, e):
        at = rule.get("at")
        props = e.get("props")
        if type(at) is str and isinstance(props, dict) and is_num(props.get(at)):
            return props[at]
        return e["t"]

    cset, cadd, cuse = (cfg.get(k) if isinstance(cfg.get(k), dict) else None for k in ("set", "add", "use"))
    rate = cfg.get("rate") if isinstance(cfg.get("rate"), dict) else None
    moves = []
    for e in E.past:
        typ = e["type"]
        if cset is not None and typ == cset.get("on"):
            moves.append((e["t"], "set", amount(cset, e)))
        if cadd is not None and typ == cadd.get("on"):
            moves.append((effective(cadd, e), "add", amount(cadd, e)))
        if cuse is not None and typ == cuse.get("on"):
            moves.append((e["t"], "use", amount(cuse, e)))
    moves.sort(key=lambda m: m[0])
    per_day = rate.get("per_day") if (rate is not None and is_num(rate.get("per_day"))) else None
    horizon = INF
    for m in moves:
        if m[0] > now:
            horizon = min(horizon, m[0])   # a delivery still to come
    past = [m for m in moves if m[0] <= now]
    if cuse is not None:
        win = 14 * D
        used = [m for m in past if m[1] == "use" and m[0] > now - win]
        if len(used) >= 3:
            tot = 0.0
            for m in used:
                tot = tot + m[2]
            per_day = tot / 14
            for m in used:
                horizon = min(horizon, m[0] + win)
    elif rate is not None and rate.get("learn") is True:
        adds = [m for m in past if m[1] == "add"]
        implied = []
        for i in range(len(adds) - 1):
            dt = adds[i + 1][0] - adds[i][0]
            if dt >= D:
                implied.append(adds[i][2] / (dt / D))
        last3 = sorted(implied[-3:])
        if last3:
            per_day = last3[(len(last3) - 1) // 2]
    level = 0.0
    at = past[0][0] if past else now
    known = False
    per_ms = per_day / D if (per_day is not None and cuse is None) else 0.0
    for m in past:
        level = max(0.0, level - per_ms * (m[0] - at))
        at = m[0]
        if m[1] == "set":
            level = float(m[2])
            known = True
        elif m[1] == "add":
            level = level + m[2]
            known = True
        else:
            level = max(0.0, level - m[2])
    cur = max(0.0, level - per_ms * (now - at)) if known else None
    r = {"level": cur, "per_day": per_day, "slope": (-per_ms) if (cur is not None and cur > 0) else 0.0, "h": horizon}
    if cur is not None and cur > 0 and per_ms > 0:
        r["h"] = min(r["h"], now + cur / per_ms)
    E.tracks[name] = r
    return r


# ---------- tasks ----------

def task_view(E, name):
    """task(name): the latest lifecycle event <name>.started|needs_you|done|failed|cancelled, as
    {state, since, at, result}; a running task with no event of its own for 30 minutes (or the started event's
    props.stale_after ms) reads as failed with result {error: "stale"}. Returns (view, horizon)."""
    if type(name) is not str:
        return {"state": None, "since": None, "at": None, "result": None}, INF
    last = None
    live = None
    prefix = name + "."
    for e in E.past:
        typ = e["type"]
        if not typ.startswith(prefix):
            continue
        live = e["t"]
        st = typ[len(prefix):]
        if st in TASK_STATES:
            last = e
    if last is None:
        return {"state": None, "since": None, "at": None, "result": None}, INF
    st = last["type"][len(prefix):]
    props = last.get("props") if isinstance(last.get("props"), dict) else {}
    at = last["t"]
    h = INF
    if st == "started":
        limit = props.get("stale_after") if is_num(props.get("stale_after")) and props.get("stale_after") > 0 else STALE_TASK
        stale_at = live + limit + 1
        if E.now >= stale_at:
            return Moving({"state": "failed", "since": E.now - (stale_at - 1), "at": stale_at - 1,
                           "result": {"error": "stale"}}, {"since": 1.0}), INF
        h = stale_at
    return Moving({"state": "running" if st == "started" else st, "since": E.now - at, "at": at,
                   "result": props}, {"since": 1.0}), h


def task_names(E):
    names = []
    for e in E.past:
        typ = e["type"]
        d = typ.rfind(".")
        if d > 0 and typ[d + 1:] in TASK_STATES and typ[:d] not in names:
            names.append(typ[:d])
    return names


# ---------- evaluation ----------

def eval_node(n, E):
    if type(n) is not list:
        if type(n) is int:
            n = _float(n)
        return (n, 0.0, INF)
    E.steps += 1
    if E.steps > E.max_steps:
        raise RelexError("the expression is too expensive (step budget)", "budget")
    if not n or type(n[0]) is not str:
        raise RelexError("not an IR node", "bad_ir")
    op = n[0]
    a = n[1:]
    if op == "var":
        return eval_var(a[0] if a else None, E)
    if op == "get":
        o = eval_node(a[0], E)
        k = eval_node(a[1], E)
        h = min(o[2], k[2])
        ov = o[0]
        if isinstance(ov, dict):
            key = key_of(k[0])
            if key is not None and key in ov:
                v = ov[key]
                s = ov.slopes.get(key, 0.0) if isinstance(ov, Moving) else 0.0
                return (_float(v) if type(v) is int else v, s, h)
        elif isinstance(ov, list):
            i = index_of(k[0], len(ov))
            if i is not None:
                v = ov[i]
                return (_float(v) if type(v) is int else v, 0.0, h)
        return (None, 0.0, h)
    if op == "list":
        xs = [eval_node(x, E) for x in a]
        h = INF
        for x in xs:
            h = min(h, x[2])
            if x[1]:
                h = min(h, E.now + E.tick)
        return ([x[0] for x in xs], 0.0, h)
    if op == "map":
        o = {}
        h = INF
        for i in range(0, len(a) - 1, 2):
            x = eval_node(a[i + 1], E)
            o[str(a[i])] = x[0]
            h = min(h, x[2])
            if x[1]:
                h = min(h, E.now + E.tick)
        return (o, 0.0, h)
    if op == "&&":
        l = eval_node(a[0], E)
        if l[0] is not True:
            return (False, 0.0, l[2])
        r = eval_node(a[1], E)
        return (r[0] is True, 0.0, min(l[2], r[2]))
    if op == "||":
        l = eval_node(a[0], E)
        if l[0] is True:
            return (True, 0.0, l[2])
        r = eval_node(a[1], E)
        return (r[0] is True, 0.0, min(l[2], r[2]))
    if op == "!":
        x = eval_node(a[0], E)
        return (x[0] is not True, 0.0, x[2])
    if op == "?:":
        c = eval_node(a[0], E)
        x = eval_node(a[1] if c[0] is True else a[2], E)
        return (x[0], x[1], min(c[2], x[2]))
    if op == "??":
        l = eval_node(a[0], E)
        if l[0] is not None:
            return l
        r = eval_node(a[1], E)
        return (r[0], r[1], min(l[2], r[2]))
    if op == "neg":
        x = eval_node(a[0], E)
        if is_num(x[0]):
            return (-x[0], -x[1], x[2])
        return (None, 0.0, x[2])
    if op in ("+", "-", "*", "/", "%"):
        return arith(op, eval_node(a[0], E), eval_node(a[1], E), E)
    if op in ("==", "!=", "<", "<=", ">", ">="):
        return compare(op, eval_node(a[0], E), eval_node(a[1], E), E)
    if op == "in":
        x = eval_node(a[0], E)
        xs = eval_node(a[1], E)
        h = min(x[2], xs[2], E.now + E.tick if x[1] else INF)
        xv, sv = x[0], xs[0]
        if isinstance(sv, list):
            return (any(same(y, xv) for y in sv), 0.0, h)
        if type(sv) is str and type(xv) is str:
            return (xv in sv, 0.0, h)
        if isinstance(sv, dict):
            key = key_of(xv)
            return (key is not None and key in sv, 0.0, h)
        return (False, 0.0, h)
    return eval_call(op, a, E)


def arith(op, l, r, E):
    h = min(l[2], r[2])
    lv, rv = l[0], r[0]
    if op == "+" and type(lv) is str and type(rv) is str:
        return (lv + rv, 0.0, h)
    if not is_num(lv) or not is_num(rv):
        return (None, 0.0, h)
    ls, rs = l[1], r[1]
    if op == "+":
        v, s = num(lv + rv), ls + rs
    elif op == "-":
        v, s = num(lv - rv), ls - rs
    elif op == "*":
        if ls and rs:
            return (num(lv * rv), 0.0, min(h, E.now + E.tick))
        v, s = num(lv * rv), ls * rv + rs * lv
    elif op == "/":
        if rv == 0:
            return (None, 0.0, min(h, E.now + E.tick) if rs else h)
        if rs:
            return (num(lv / rv), 0.0, min(h, E.now + E.tick))
        v, s = num(lv / rv), ls / rv
    else:  # %: the sign of the divisor (floored)
        if rv == 0:
            return (None, 0.0, h)
        return (num(lv - rv * math.floor(lv / rv)), 0.0, min(h, E.now + E.tick) if (ls or rs) else h)
    if v is None:
        return (None, 0.0, h)
    return (float(v), s, h)


def compare(op, l, r, E):
    h = min(l[2], r[2])
    lv, rv = l[0], r[0]
    if is_num(lv) and is_num(rv):
        d = lv - rv
        ds = l[1] - r[1]
        if ds != 0:
            cross = E.now - d / ds   # when the two meet
            if cross > E.now:
                h = min(h, floor(cross) + 1)
            elif cross == E.now:
                h = min(h, E.now + 1)
        if op == "==":
            return (d == 0, 0.0, h)
        if op == "!=":
            return (d != 0, 0.0, h)
        if op == "<":
            return (d < 0, 0.0, h)
        if op == "<=":
            return (d <= 0, 0.0, h)
        if op == ">":
            return (d > 0, 0.0, h)
        return (d >= 0, 0.0, h)
    if op == "==":
        return (same(lv, rv), 0.0, h)
    if op == "!=":
        return (not same(lv, rv), 0.0, h)
    if type(lv) is str and type(rv) is str:
        res = {"<": lv < rv, "<=": lv <= rv, ">": lv > rv, ">=": lv >= rv}[op]
        return (res, 0.0, h)
    return (False, 0.0, h)   # an ordering with null or mixed types is false


def eval_var(name, E):
    if type(name) is str and name in E.lets:
        if name in E.let_stack:
            raise RelexError('let "%s" refers to itself' % name, "cycle")
        if name not in E.let_cache:
            E.let_stack.append(name)
            try:
                E.let_cache[name] = eval_node(E.lets[name], E)
            finally:
                E.let_stack.pop()
        return E.let_cache[name]
    ctx = E.ctx
    if name == "now":
        return (float(E.now), 1.0, INF)
    if name == "surface":
        s = ctx.get("surface")
        return K(s if type(s) is str and s else "apps")
    if name == "place":
        p = ctx.get("place")
        return K(p if type(p) is str else None)
    if name == "online":
        return K(ctx.get("online") is not False)
    if name in ("data", "state", "device", "self"):
        return K(_obj(name, E))
    if name == "tasks":
        running = needs = failed = 0.0
        h = INF
        for nm in task_names(E):
            view, th = task_view(E, nm)
            h = min(h, th)
            st = view["state"]
            running += st == "running"
            needs += st == "needs_you"
            failed += st == "failed"
        return K({"running": running, "needs_you": needs, "failed": failed}, h)
    if name not in ("hour", "minute", "minutes", "weekday", "is_weekend", "today", "month", "day_of_month", "daypart"):
        return K(None)
    L = parts(E)
    next_day = cal(E, L.day_start + D)
    if name == "hour":
        return (L.hour, 0.0, cal(E, L.day_start + (L.hour + 1) * H))
    if name == "minute":
        return (L.minute, 0.0, cal(E, E.now - (E.now + L.off) % M + M))
    if name == "minutes":
        return (L.ms / M, 1 / M, next_day)
    if name == "weekday":
        return (L.weekday, 0.0, next_day)
    if name == "is_weekend":
        return (L.weekday in ("sat", "sun"), 0.0, next_day)
    if name == "today":
        return ("%d-%s-%s" % (L.y, pad(L.mo), pad(L.dom)), 0.0, next_day)
    if name == "month":
        return (float(L.mo), 0.0, next_day)
    if name == "day_of_month":
        return (float(L.dom), 0.0, next_day)
    part, nxt = "night", 6
    for i, (start, label) in enumerate(DAYPARTS):
        if L.hour >= start:
            part = label
            nxt = DAYPARTS[i + 1][0] if i + 1 < len(DAYPARTS) else 24
    return (part, 0.0, cal(E, L.day_start + nxt * H))


def _nums(x):
    if not isinstance(x, list) or len(x) > MAX_LIST:
        return None
    return [float(y) for y in x if is_num(y)]


def _fsum(xs):
    t = 0.0
    for x in xs:   # a left fold, never sum() (3.12+ compensates)
        t = t + x
    return t


def _sd(xs):
    if xs is None or len(xs) < 2:
        return None
    m = _fsum(xs) / len(xs)
    t = 0.0
    for c in xs:
        t = t + (c - m) * (c - m)
    return math.sqrt(t / (len(xs) - 1))


def crossing(x, level, E):
    """The first whole ms after a moving x meets level (now + 1 when it meets it now); INF when it never will."""
    if not x[1]:
        return INF
    t = E.now - (x[0] - level) / x[1]
    if t > E.now:
        return floor(t) + 1
    return E.now + 1 if t == E.now else INF


def stepped(x, p, shift, hAll, E):
    """The horizon of floor(x * p + shift) for a moving x: its next step, exactly."""
    h = hAll
    if x[1]:
        y = x[0] * p + shift
        f = math.floor(y)
        ys = x[1] * p
        dt = (f + 1 - y) / ys if ys > 0 else (y - f) / -ys
        h = min(h, E.now + max(1.0, floor(dt) + 1))
    return h


def scale_like(x, a, b, c, d, hAll, E):
    xv = x[0]
    if not is_num(xv) or not all(is_num(q) for q in (a, b, c, d)) or a == b:
        return (None, 0.0, hAll)
    lo, hi = min(a, b), max(a, b)
    k = (d - c) / (b - a)
    cl = min(hi, max(lo, xv))
    val = num(c + (cl - a) * k)
    h = hAll
    s = 0.0
    if x[1]:
        # Inside, or on an edge and moving into the range: it moves with x until the edge it moves toward.
        if lo < xv < hi or (xv == lo and x[1] > 0) or (xv == hi and x[1] < 0):
            s = x[1] * k
            h = min(h, crossing(x, hi if x[1] > 0 else lo, E))
        else:
            h = min(h, crossing(x, lo if xv <= lo else hi, E))
    return (None if val is None else float(val), s, h)


def _pow10(d: int) -> float:
    p = 1.0
    for _ in range(abs(d)):
        p = p * 10.0
    return p


def eval_call(op, a, E):
    args = [eval_node(x, E) for x in a]
    hAll = INF
    for x in args:
        hAll = min(hAll, x[2])
    vs = [x[0] for x in args]

    def v(i):
        return vs[i] if i < len(vs) else None

    now = E.now
    moving = any(x[1] for x in args)

    def pure(val):
        return (val, 0.0, min(hAll, now + E.tick) if moving else hAll)

    if op == "time_between":
        fr, to = parse_clock(v(0)), parse_clock(v(1))
        if fr is None or to is None:
            return K(None, hAll)
        L = parts(E)
        inside = (fr <= L.ms < to) if fr <= to else (L.ms >= fr or L.ms < to)
        cands = [L.day_start + x + (0 if x > L.ms else D) for x in (fr, to)]
        return (inside, 0.0, min(hAll, cal(E, min(cands))))
    if op == "date_between":
        def md(s):
            m = _MD.fullmatch(s) if type(s) is str else None
            return (m.group(1), int(m.group(2)) * 100 + int(m.group(3))) if m else None
        A, B = md(v(0)), md(v(1))
        if A is None or B is None:
            return K(None, hAll)
        L = parts(E)
        h = min(hAll, cal(E, L.day_start + D))
        if A[0] is not None and B[0] is not None:
            t = "%d-%s-%s" % (L.y, pad(L.mo), pad(L.dom))
            return (v(0) <= t <= v(1), 0.0, h)
        cur = L.mo * 100 + L.dom
        res = (A[1] <= cur <= B[1]) if A[1] <= B[1] else (cur >= A[1] or cur <= B[1])
        return (res, 0.0, h)
    if op == "days_until":
        m = _DATE.fullmatch(v(0)) if type(v(0)) is str else None
        if not m:
            return K(None, hAll)
        L = parts(E)
        local = _days_from_civil(int(m.group(1)), int(m.group(2)), int(m.group(3))) * D + int(m.group(4) or 0) * H + int(m.group(5) or 0) * M
        t = local - L.off
        # Computed with today's offset: a daylight-saving change within the next day moves it, so it is a horizon.
        nd = L.day_start + D
        h = hAll
        if E.zone.zone is not None and E.zone.offset(nd) != L.off:
            h = min(h, E.zone.transition(now, nd))
        return ((t - now) / D, -1 / D, h)
    if op == "since":
        es = events_of(E, v(0))
        return (now - es[-1]["t"], 1.0, hAll) if es else K(None, hAll)
    if op == "happened":
        c = window_count(E, events_of(E, v(0)), v(1))
        return (c[0] > 0, 0.0, min(hAll, c[2]))
    if op == "count":
        c = window_count(E, events_of(E, v(0)), v(1))
        return (c[0], 0.0, min(hAll, c[2]))
    if op == "last":
        es = events_of(E, v(0))
        if not es:
            return K(None, hAll)
        e = es[-1]
        o = dict(e["props"]) if isinstance(e.get("props"), dict) else {}
        o["t"] = e["t"]
        return K(o, hAll)
    if op == "sum":
        lst = events_of(E, v(0))
        h = hAll
        if is_num(v(2)):
            lst = [e for e in lst if e["t"] > now - v(2)]
            for e in lst:
                h = min(h, e["t"] + v(2))
        acc = 0.0
        key = v(1)
        for e in lst:
            p = e.get("props")
            x = p.get(key) if (isinstance(p, dict) and type(key) is str) else None
            acc = acc + (x if is_num(x) else 0)
        return (num(acc), 0.0, h)
    if op == "seen_count":
        c = window_count(E, self_events(E, ("shown",)), v(0))
        return (c[0], 0.0, min(hAll, c[2]))
    if op == "used_count":
        c = window_count(E, self_events(E, USE_EVENTS), v(0))
        return (c[0], 0.0, min(hAll, c[2]))
    if op == "ignored_count":
        used = self_events(E, USE_EVENTS)
        last_use = used[-1]["t"] if used else -INF
        return K(float(len([e for e in self_events(E, ("shown",)) if e["t"] > last_use])), hAll)
    if op == "since_used":
        used = self_events(E, USE_EVENTS)
        return (now - used[-1]["t"], 1.0, hAll) if used else K(None, hAll)
    if op == "snoozed":
        until = snooze_until(E)
        return (True, 0.0, until) if until is not None else K(False, hAll)
    if op == "dismissed":
        c = window_count(E, self_events(E, ("dismiss",)), v(0))
        return (c[0] > 0, 0.0, min(hAll, c[2]))
    if op in ("stock", "rate", "runout_in", "runout_at"):
        t = track(E, v(0))
        th = min(hAll, t["h"]) if t is not None else hAll
        if op == "rate":
            return K(None if t is None or t["per_day"] is None else float(t["per_day"]), th)
        if t is None or t["level"] is None:
            return K(None, th)
        if op == "stock":
            return (t["level"], t["slope"], th)
        if not t["per_day"]:
            return K(None, th)
        ms = t["level"] / (t["per_day"] / D)
        slope_in = -1.0 if t["slope"] else 0.0
        if op == "runout_in":
            return (num(ms), slope_in, th)
        # runout_at = now + runout_in: fixed while the stock drains at its rate, moving with now while it does not
        # (use events: the level steps, so the run-out instant slides forward until the next use).
        return (num(now + ms), 1.0 + slope_in, th)
    if op == "age":
        u = _obj("dataUpdated", E).get(v(0)) if type(v(0)) is str else None
        return (now - u, 1.0, hAll) if is_num(u) else K(None, hAll)
    if op in ("stale", "fresh"):
        u = _obj("dataUpdated", E).get(v(0)) if type(v(0)) is str else None
        if not is_num(u) or not is_num(v(1)):
            return K(op == "stale", hAll)
        is_stale = now - u > v(1)
        return K(is_stale if op == "stale" else not is_stale, hAll if is_stale else min(hAll, u + v(1) + 1))
    if op == "has":
        return K(v(0) is not None, hAll)
    if op == "task":
        view, th = task_view(E, v(0))
        return K(view, min(hAll, th))
    if op == "task_active":
        view, th = task_view(E, v(0))
        return K(view["state"] in ("running", "needs_you"), min(hAll, th))
    if op == "visible":
        key = v(0)
        if type(key) is not str:
            return K(True, hAll)
        app = E.app
        full = key if ("/" in key or type(app) is not str or not app) else app + "/" + key
        vd = _obj("verdicts", E).get(full)
        return K(vd.get("show") is not False if isinstance(vd, dict) else True, hAll)
    if op == "at":
        p = E.ctx.get("place")
        return K(type(p) is str and same(p, v(0)), hAll)
    if op == "between":
        lo = compare(">=", args[0], args[1], E)
        hi = compare("<=", args[0], args[2], E)
        return (lo[0] and hi[0], 0.0, min(lo[2], hi[2]))
    if op in ("min", "max"):
        if not args or not all(is_num(x[0]) for x in args):
            return K(None, hAll)
        best = args[0]
        h = hAll
        cop = "<" if op == "min" else ">"
        for x in args[1:]:
            c = compare(cop, x, best, E)
            h = min(h, c[2])
            if c[0]:
                best = x
        return (best[0], best[1], h)
    if op == "abs":
        if not is_num(v(0)):
            return K(None, hAll)
        s0 = args[0][1]
        up = v(0) > 0 or (v(0) == 0 and s0 >= 0)   # at 0 it leaves upward whichever way x moves
        h = hAll
        if s0 and v(0) != 0:
            h = min(h, crossing(args[0], 0, E))
        return (abs(v(0)), s0 if up else -s0, h)
    if op == "round":
        if not is_num(v(0)):
            return K(None, hAll)
        d = v(1)
        if d is None:
            d = 0
        if not is_num(d) or not float(d).is_integer() or abs(d) > 15:
            return K(None, hAll)
        d = int(d)
        p = _pow10(d)
        x = args[0]
        if d >= 0:
            val = round_half_up(x[0] * p) / p
            h = stepped(x, p, 0.5, hAll, E)
        else:
            val = round_half_up(x[0] / p) * p
            h = stepped((x[0] / p, x[1] / p, x[2]), 1.0, 0.5, hAll, E)
        return (num(val), 0.0, h)
    if op == "floor":
        if not is_num(v(0)):
            return K(None, hAll)
        return (floor(v(0)), 0.0, stepped(args[0], 1.0, 0.0, hAll, E))
    if op == "ceil":
        if not is_num(v(0)):
            return K(None, hAll)
        neg = (-v(0), -args[0][1], args[0][2])
        return (-floor(-v(0)) + 0.0, 0.0, stepped(neg, 1.0, 0.0, hAll, E))
    if op == "clamp":
        return scale_like(args[0], v(1), v(2), v(1), v(2), hAll, E)
    if op == "scale":
        return scale_like(args[0], v(1), v(2), v(3), v(4), hAll, E)
    if op == "avg":
        xs = _nums(v(0))
        return K(_fsum(xs) / len(xs) if xs else None, hAll)
    if op == "stddev":
        return K(_sd(_nums(v(0))), hAll)
    if op == "zscore":
        xs = _nums(v(1))
        s = _sd(xs)
        if not is_num(v(0)) or not s:
            return pure(None)
        return pure(num((v(0) - _fsum(xs) / len(xs)) / s))
    if op == "pct_change":
        if is_num(v(0)) and is_num(v(1)) and v(1) != 0:
            return pure(num((v(0) - v(1)) / abs(v(1)) * 100))
        return pure(None)
    if op == "len":
        x = v(0)
        if isinstance(x, (list, dict)) or type(x) is str:
            return K(float(len(x)), hAll)
        return K(None, hAll)
    if op == "score":
        o = v(0)
        if not isinstance(o, dict):
            return K(None, hAll)
        sm = 0.0
        wsum = 0.0
        for k, w in SCORE_W:
            x = o.get(k)
            if is_num(x):
                sm = sm + w * min(1.0, max(0.0, x))
                wsum = wsum + w
        return K(round_half_up(100 * sm / wsum) if wsum else None, hAll)
    if op == "day":
        if not is_num(v(0)):
            return K(None, hAll)
        L = parts(E)
        T = local_parts(E.zone, v(0))
        diff = round_half_up((T.day_start - L.day_start) / D)
        nm = DAY_NAMES[T.weekday]
        if diff == 0:
            txt = "today"
        elif diff == 1:
            txt = "tomorrow"
        elif diff == -1:
            txt = "yesterday"
        elif 1 < diff < 7:
            txt = nm
        else:
            txt = "%s %d.%s" % (nm, T.dom, pad(T.mo))
        return K(txt, min(hAll, cal(E, L.day_start + D)))
    if op == "ago":
        if not is_num(v(0)):
            return K(None, hAll)
        x = abs(v(0))
        if x >= 2 * D:
            txt = "%d days" % round_half_up(x / D)
        elif x >= D:
            txt = "1 day"
        elif x >= 2 * H:
            txt = "%d hours" % round_half_up(x / H)
        elif x >= H:
            txt = "1 hour"
        else:
            txt = "%d min" % max(1.0, round_half_up(x / M))
        s0 = args[0][1] if v(0) >= 0 else -args[0][1]
        unit = D if x >= 2 * D else (H if x >= 2 * H else M)
        h = stepped((x / unit, s0 / unit, hAll), 1.0, 0.5, hAll, E)
        for edge in (H, 2 * H, D, 2 * D):
            h = min(h, crossing((x, s0, hAll), edge, E))
        return K(txt, h)
    raise RelexError("unknown function %s()" % op, "unknown_function")


def snooze_until(E):
    """The end of an active snooze: the widget's last ``snooze`` event (props.until) or ctx.person.snoozed_until."""
    until = None
    sn = self_events(E, ("snooze",))
    if sn:
        p = sn[-1].get("props")
        u = p.get("until") if isinstance(p, dict) else None
        if is_num(u) and u > E.now:
            until = u
    person = _obj("person", E)
    u = person.get("snoozed_until")
    if is_num(u) and u > E.now:
        until = u if until is None else max(until, u)
    return until


# ---------- expressions and verdicts ----------

def ceil_ms(h):
    """Horizons are whole milliseconds, rounded up; None for never."""
    if h == INF or h is None:
        return None
    return math.ceil(h)


def evaluate_expr(ir, ctx: dict, spec: dict | None = None) -> dict:
    """One expression: {value, until} (or {error, code}). Used by the operator vectors and ``explain``."""
    E = make_env(spec or {}, ctx)
    try:
        v, _s, h = eval_node(ir, E)
    except RelexError as e:
        return {"error": str(e), "code": e.code, "steps": E.steps}
    return {"value": jsonable(v), "until": ceil_ms(h), "steps": E.steps}


def _priority_of(r, E, trace):
    priority = 50.0
    h = INF
    rp = r.get("priority")
    if rp is None:
        return priority, h
    if is_num(rp):
        return float(rp), h
    try:
        p = eval_node(rp, E)
        if is_num(p[0]):
            priority = p[0]
        h = min(h, p[2])
        if p[1]:
            h = min(h, E.now + max(M, abs(5.0 / p[1])))
    except RelexError as ex:
        if trace is not None:
            trace.append({"rule": r.get("id"), "part": "priority", "error": str(ex), "code": ex.code})
    return priority, h


def _reason_of(r, E):
    parts_ = r.get("reason")
    if not isinstance(parts_, list):
        return None, INF
    out = ""
    rh = INF
    for p in parts_:
        if type(p) is str:
            out += p
            continue
        try:
            x = eval_node(p.get("ir") if isinstance(p, dict) else None, E)
            rh = min(rh, x[2])
            if x[1]:
                rh = min(rh, E.now + M)
            out += text_of(x[0])
        except RelexError:
            out += "?"
    return out, rh


def fail_open(error: str, code: str = "error") -> dict:
    return {"show": True, "by": "error", "priority": 50, "size": None, "rule": None, "face": None, "reason": None,
            "until": None, "reason_until": None, "error": error, "code": code}


def evaluate(compiled: dict | None, ctx: dict, opts: dict | None = None) -> dict:
    """A verdict for one target: {show, by, priority, size, rule, face, reason, until, reason_until, steps}.
    No spec: shown, by none. A spec this evaluator cannot run (another IR version, not an object): fail open."""
    trace = [] if (opts and opts.get("trace")) else None
    if compiled is None:
        return {"show": True, "by": "none", "priority": 50, "size": None, "rule": None, "face": None, "reason": None,
                "until": None, "reason_until": None, "steps": 0}
    if not isinstance(compiled, dict) or not isinstance(compiled.get("rules"), list):
        return fail_open("the spec is not a compiled relevance spec", "bad_spec")
    if type(compiled.get("v")) is not int or compiled.get("v") != IR_VERSION:
        return fail_open("the spec is IR version %r; this evaluator runs %d" % (compiled.get("v"), IR_VERSION), "ir_version")
    try:
        E = make_env(compiled, ctx)
    except RelexError as e:
        return fail_open(str(e), e.code)
    h = INF
    hit = None
    for r in compiled["rules"]:
        if not isinstance(r, dict):
            continue
        try:
            res = K(False) if r.get("when") is None else eval_node(r["when"], E)
        except RelexError as ex:   # an error skips the rule (it never hides)
            if trace is not None:
                trace.append({"rule": r.get("id"), "error": str(ex), "code": ex.code})
            continue
        h = min(h, res[2])
        if trace is not None:
            trace.append({"rule": r.get("id"), "matched": res[0] is True, "value": jsonable(res[0]), "until": ceil_ms(res[2])})
        if res[0] is True:
            hit = r
            break
    other = compiled.get("otherwise") if isinstance(compiled.get("otherwise"), dict) else {"id": "otherwise", "do": "show"}
    r = hit if hit is not None else other
    rc = r.get("recheck")
    if is_num(rc) and rc > 0:
        h = min(h, E.now + max(M, rc))
    E.tick = RANK_TICK
    priority, ph = _priority_of(r, E, trace)
    h = min(h, ph)
    priority = max(0.0, min(100.0, round_half_up(priority)))
    reason, rh = _reason_of(r, E)
    show = r.get("do") != "hide"
    by = "rule"
    person = _obj("person", E)
    less = person.get("less")
    if is_num(less) and less > 0:
        for _ in range(min(3, int(less))):
            priority = priority * 0.6
        priority = round_half_up(priority)
    # An event already in the log but after now (a device clock a little ahead) counts from its t.
    future = [e["t"] for e in E.events if e["t"] > E.now]
    if future:
        h = min(h, min(future))
    until = snooze_until(E)
    if person.get("pinned") is True:          # the pin beats the person's hide and a snooze; the rule's reason stays
        show = True
        by = "pin"
    elif person.get("hidden") is True:
        show = False
        by = "person"
        reason = "You hid it"
    elif until is not None:
        show = False
        by = "snooze"
        h = min(h, until)
        reason = "You asked to be reminded later"
    rid = r.get("id") if type(r.get("id")) is str else "otherwise"
    out = {"show": show, "by": by, "priority": jsonable(priority),
           "size": r.get("size") if r.get("size") in ("s", "m", "l") else None,
           "rule": rid, "face": r.get("face") if type(r.get("face")) is str and r.get("face") else rid,
           "reason": reason, "until": ceil_ms(h), "reason_until": ceil_ms(rh), "steps": E.steps}
    if trace is not None:
        out["trace"] = trace
    return out


def evaluate_scenes(compiled: dict | None, ctx: dict) -> dict:
    """The active Hub scene of one bot: {scene, name, priority, slots, until} (scene None: ``otherwise``)."""
    if not isinstance(compiled, dict) or not isinstance(compiled.get("scenes"), list):
        return {"scene": None, "slots": "all", "until": None}
    try:
        E = make_env({"lets": compiled.get("lets") or {}}, ctx)
    except RelexError as e:
        return {"scene": None, "slots": "all", "until": None, "error": str(e)}
    h = INF
    for sc in compiled["scenes"]:
        try:
            res = eval_node(sc.get("when"), E)
        except RelexError:
            continue
        h = min(h, res[2])
        if res[0] is True:
            E.tick = RANK_TICK
            pr, ph = _priority_of(sc, E, None)
            h = min(h, ph)
            return {"scene": sc.get("id"), "name": sc.get("name") or sc.get("id"),
                    "priority": jsonable(max(0.0, min(100.0, round_half_up(pr)))),
                    "slots": sc.get("slots") or [], "until": ceil_ms(h)}
    other = compiled.get("otherwise") if isinstance(compiled.get("otherwise"), dict) else {}
    return {"scene": None, "slots": other.get("slots", "all"), "until": ceil_ms(h)}
