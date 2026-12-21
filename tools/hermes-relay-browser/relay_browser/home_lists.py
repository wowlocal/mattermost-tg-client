"""Home Screen lists the phone binds (docs/relay-location-widgets.md; server plugin 0.26.0, feature home_list_rows).

A Home Screen card of the ``list`` template may give its rows more than a label and a value, and the phone works with
them by itself:

- rows: ``id`` (unique; required with bind or action), ``detail`` (a second line: address, hours), ``lat``/``lon``,
  ``link`` (``{url, open?, fallback?}``: what a tap on the row opens; ``fallback`` an https page for when an app link
  cannot open);
- ``bind``: ``{sort?: distance|none, filter?: {<state key>: value}, limit?: 1..8, show?: [distance, walk]}`` — the
  phone sorts by its own distance to the rows, hides rows whose state does not match, draws ``limit`` rows and the
  distance and walking minutes. The location never reaches the bot;
- ``action``: ``{type: toggle, key, label, on_label?}`` or ``{type: counter, key, label, step?, min?, max?}``: a
  button on each row; the person's taps are written into ``row_state`` (``{<row id>: {<key>: value}}``), offline-safe
  and exactly once, and come back in ``relay_home_widget_list``.

A list with bind or action takes up to 30 rows and 6144 bytes of fields (otherwise 8 rows and 2048, as before).
"""

from __future__ import annotations

import re
import urllib.parse

from . import hub
from . import links

MAX_ROWS = 30
MAX_FIELDS_BYTES = 6144
MAX_DETAIL = 96
MAX_LABEL = 16
MAX_DRAWN = 8
MAX_COUNTER = 9999
MAX_STEP = 100
ROW_ID = re.compile(r"^[a-z0-9_-]{1,32}$")
KEY = re.compile(r"^[a-z_]{1,16}$")
_SHOW = {"distance": "distance", "km": "distance", "dist": "distance", "walk": "walk", "walking": "walk",
         "minutes": "walk", "time": "walk", "eta": "walk"}
_TYPES = {"toggle": "toggle", "check": "toggle", "checkbox": "toggle", "switch": "toggle", "done": "toggle",
          "counter": "counter", "count": "counter", "+1": "counter", "increment": "counter"}

_TRANSLIT = {
    "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i", "й": "y",
    "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f",
    "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
    "і": "i", "ў": "u", "ї": "i", "є": "e", "ґ": "g",
}

DEVICE_NOTE = ("Distance and walking time are worked out on the person's phone from its own location, which never "
               "reaches you; rows are sorted and filtered there too (bind). The person's taps on the row button come "
               "back as fields.row_state in relay_home_widget_list (marks). Update rows with "
               "relay_home_widget_update(fields={rows: [...]}) — their marks stay. The phone asks the person for "
               "location the first time the widget needs it; ask nothing else.")


def slug_id(text: str, limit: int = 32, allowed: str = "a-z0-9") -> str:
    """An id from a label: transliterated (Russian, Belarusian, Ukrainian), lowercase, a-z0-9 and '-'."""
    out = []
    for ch in str(text or "").lower():
        if ch in _TRANSLIT:
            out.append(_TRANSLIT[ch])
        elif ch.isascii() and ch.isalnum():
            out.append(ch)
        else:
            out.append("-")
    slug = re.sub(r"-+", "-", "".join(out)).strip("-")
    return slug[:limit].strip("-") or "row"


def _key(text) -> str:
    return re.sub(r"_+", "_", re.sub(r"[^a-z_]", "_", slug_id(str(text), 16).replace("-", "_"))).strip("_")[:16]


def is_active(fields) -> bool:
    return isinstance(fields, dict) and (fields.get("bind") is not None or fields.get("action") is not None)


def _coordinate(value, limit: float):
    if isinstance(value, bool):
        return None
    n = hub._number(value)
    if n is None or n != n or abs(n) > limit:
        return None
    return round(float(n), 6)


def _coords(item: dict):
    """(lat, lon) from lat/lon (latitude/longitude, lng), "53.9, 27.56" in lat, or coords / point / location; (None,
    None) when there are none; ("bad", None) when they are given but not numbers in range."""
    lat = item.get("lat", item.get("latitude"))
    lon = item.get("lon", item.get("lng", item.get("longitude")))
    if lat is None and lon is None:
        pair = item.get("coords") or item.get("coordinates") or item.get("point") or item.get("location")
        if pair is None:
            return None, None
        if isinstance(pair, dict):
            lat, lon = pair.get("lat"), pair.get("lon", pair.get("lng"))
        elif isinstance(pair, str) and "," in pair:
            lat, lon = (p.strip() for p in pair.split(",", 1))
        elif isinstance(pair, (list, tuple)) and len(pair) == 2:
            lat, lon = pair
        else:
            return "bad", None
    elif isinstance(lat, str) and "," in lat and lon is None:
        lat, lon = (p.strip() for p in lat.split(",", 1))
    lat, lon = _coordinate(lat, 90), _coordinate(lon, 180)
    if lat is None or lon is None:
        return "bad", None
    return lat, lon


def parse_row_link(value) -> tuple[dict | None, str | None]:
    """A row's link: a URL or {url, open?, fallback?} → {url, open?, fallback?} (no marker in the URL: the row carries
    open itself); the card link rules (links.card_link_url)."""
    value = hub._json_arg(value)
    if value in (None, ""):
        return None, None
    if isinstance(value, str):
        value = {"url": value}
    if not isinstance(value, dict):
        return None, "link is a URL or {url, open?, fallback?}"
    url = str(value.get("url") or value.get("href") or "").strip()
    if not url:
        return None, "link.url is required"
    mode, problem = links.parse_open(value.get("open"))
    if problem:
        return None, f"link.{problem}"
    base, marked = links.split_marker(url)
    stored, mode, problem = links.card_link_url(base, mode or marked)
    if problem:
        return None, problem
    out = {"url": base}
    if mode and mode != links.DEFAULT_OPEN:
        out["open"] = mode
    fallback = str(value.get("fallback") or "").strip()
    if fallback:
        parsed = urllib.parse.urlparse(fallback)
        if parsed.scheme != "https" or not parsed.netloc or len(fallback) > 2048:
            return None, "link.fallback is an https page (what opens when the app link cannot)"
        out["fallback"] = fallback
    return out, None


def _state_value(value):
    if isinstance(value, bool):
        return value
    if isinstance(value, str) and value.strip().lower() in ("true", "yes", "on", "да"):
        return True
    if isinstance(value, str) and value.strip().lower() in ("false", "no", "off", "нет"):
        return False
    n = hub._number(value)
    if n is not None and float(n).is_integer():
        return int(n)
    return None


def _toggle_value(value):
    """A toggle's mark: a bool; 1 / 0 and "true" / "false" / "1" / "0" / yes / no become one; else None."""
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)) and value in (0, 1):
        return bool(value)
    if isinstance(value, str):
        text = value.strip().lower()
        if text in ("true", "1", "yes", "on", "да"):
            return True
        if text in ("false", "0", "no", "off", "нет"):
            return False
    return None


def _value_for(key: str, value, action: dict | None):
    """A row_state or filter value: a bool under a toggle's key, else a bool or a whole number."""
    if action and action.get("type") == "toggle" and key == action.get("key"):
        return _toggle_value(value)
    return _state_value(value)


def _bind(value, located: int, action: dict | None = None) -> tuple[dict | None, str | None]:
    value = hub._json_arg(value)
    if value in (None, "", False):
        return None, None
    if value is True or value == "distance":
        value = {"sort": "distance", "show": ["distance", "walk"]}
    if not isinstance(value, dict):
        return None, "bind is {sort?: distance|none, filter?: {key: value}, limit?: 1-8, show?: [distance, walk]}"
    out = {}
    for k in value:
        if k not in ("sort", "filter", "limit", "show"):
            return None, f"bind has sort, filter, limit and show only (not {k})"
    if value.get("sort") not in (None, ""):
        sort = str(value["sort"]).strip().lower()
        if sort in ("near", "nearest", "distance"):
            sort = "distance"
        if sort not in ("distance", "none"):
            return None, "bind.sort is distance or none"
        out["sort"] = sort
    if value.get("filter") not in (None, "", {}):
        flt = hub._json_arg(value["filter"])
        if not isinstance(flt, dict) or len(flt) > 4:
            return None, "bind.filter is {<state key>: true|false|number} (at most 4 keys), e.g. {\"done\": false}"
        out["filter"] = {}
        for k, v in flt.items():
            key = _key(k)
            val = _value_for(key, v, action)
            if not KEY.match(key or "") or val is None:
                return None, "bind.filter is {<state key>: true|false|number}: keys of a-z and _, e.g. {\"done\": false}"
            out["filter"][key] = val
    if value.get("limit") not in (None, ""):
        n = hub._number(value["limit"])
        if n is None or not float(n).is_integer() or not 1 <= int(n) <= MAX_DRAWN:
            return None, f"bind.limit is the rows drawn: 1 to {MAX_DRAWN}"
        out["limit"] = int(n)
    if value.get("show") not in (None, "", []):
        show = value["show"]
        if isinstance(show, str):
            show = [s for s in re.split(r"[,\s]+", show) if s]
        if not isinstance(show, list):
            return None, "bind.show is a list of distance, walk"
        out["show"] = []
        for s in show:
            name = _SHOW.get(str(s).strip().lower())
            if not name:
                return None, "bind.show is a list of distance, walk"
            if name not in out["show"]:
                out["show"].append(name)
    if (out.get("sort") == "distance" or out.get("show")) and not located:
        return None, ("bind sorts or shows by distance, so rows need lat and lon: look the addresses up with "
                      "relay_geocode, never guess coordinates")
    return out, None


def _action(value) -> tuple[dict | None, str | None]:
    value = hub._json_arg(value)
    if value in (None, "", False):
        return None, None
    if isinstance(value, str):
        value = {"type": value}
    if not isinstance(value, dict):
        return None, "action is {type: toggle, key, label, on_label?} or {type: counter, key, label, step?, min?, max?}"
    kind = _TYPES.get(str(value.get("type") or "toggle").strip().lower())
    if not kind:
        return None, "action.type is toggle (a mark the person sets and clears) or counter (a number they add to)"
    key = _key(value.get("key") or ("done" if kind == "toggle" else "count"))
    if not KEY.match(key or ""):
        return None, "action.key is 1 to 16 of a-z and _ (the row_state key it writes, e.g. done)"
    label = " ".join(str(value.get("label") or ("Готово" if kind == "toggle" else "+1")).split())
    out = {"type": kind, "key": key, "label": label}
    if len(label) > MAX_LABEL:
        return None, f"action.label is at most {MAX_LABEL} characters (the button's word, e.g. «Уже есть», «+1»)"
    if kind == "toggle":
        on = " ".join(str(value.get("on_label") or "").split())
        if on:
            if len(on) > MAX_LABEL:
                return None, f"action.on_label is at most {MAX_LABEL} characters"
            out["on_label"] = on
        return out, None
    for name, low, high in (("step", 1, MAX_STEP), ("min", -MAX_COUNTER, MAX_COUNTER), ("max", -MAX_COUNTER, MAX_COUNTER)):
        if value.get(name) not in (None, ""):
            n = hub._number(value[name])
            if n is None or not float(n).is_integer() or not low <= int(n) <= high:
                return None, f"action.{name} is a whole number from {low} to {high}"
            out[name] = int(n)
    if out.get("min", 0) > out.get("max", MAX_COUNTER):
        return None, "action.min is at most max"
    return out, None


def _row_state(value, action: dict | None, rows: list) -> tuple[dict | None, str | None]:
    """row_state from {id: {key: value}}, or a list of row ids (or labels) the toggle marks on."""
    value = hub._json_arg(value)
    if value in (None, ""):
        return None, None
    ids = {r["id"] for r in rows if r.get("id")}
    by_label = {}
    for r in rows:
        if r.get("id"):
            by_label.setdefault(r["label"].lower(), r["id"])
    if isinstance(value, list):
        if not action or action["type"] != "toggle":
            return None, "row_state as a list of rows needs a toggle action; else {<row id>: {<key>: value}}"
        value = {str(v): {action["key"]: True} for v in value}
    if not isinstance(value, dict):
        return None, "row_state is {<row id>: {<key>: true|false|number}}"
    out = {}
    for rid, values in value.items():
        text = str(rid).strip()
        # A real id first, then a label, then the id a label would get.
        rid = text if text in ids else (text.lower() if text.lower() in ids else
                                        by_label.get(text.lower()) or slug_id(text))
        if not isinstance(values, dict):
            if action:
                values = {action["key"]: values}
            else:
                return None, "row_state is {<row id>: {<key>: true|false|number}}"
        entry = {}
        for k, v in values.items():
            key = _key(k)
            val = _value_for(key, v, action)
            if not KEY.match(key or "") or val is None:
                return None, ("row_state values are true, false or a whole number under keys of a-z and _ (a toggle's "
                              "mark is true or false)")
            entry[key] = val
        if len(entry) > 4:
            return None, "row_state has at most 4 keys a row"
        out[rid] = entry
    if len(out) > MAX_ROWS:
        return None, f"row_state has {len(out)} rows; at most {MAX_ROWS}"
    return out, None


def normalize(fields) -> tuple[dict | None, str | None]:
    """A Home Screen list's fields with the row extras, bind, action and row_state, cleaned and checked as the server
    does; or the problem."""
    fields = hub._json_arg(fields)
    if not isinstance(fields, dict):
        return None, "fields is an object (the template's values)"
    f = {k: v for k, v in fields.items() if v is not None}
    for key in ("title", "caption"):
        if key in f and not isinstance(f[key], str):
            f[key] = str(f[key])
    if "tone" in f:
        tone = str(f["tone"]).strip().lower()
        if tone not in hub.TONES:
            return None, "tone is " + ", ".join(hub.TONES)
        f["tone"] = tone
    action, problem = _action(f.get("action"))
    if problem:
        return None, problem
    active = action is not None or f.get("bind") not in (None, "", False)
    max_rows = MAX_ROWS if active else hub.HOME_MAX_ROWS
    raw = hub._json_arg(f.get("rows"))
    if isinstance(raw, dict):
        raw = [dict(v, label=v.get("label") or k) if isinstance(v, dict) else {"label": k, "value": v} for k, v in raw.items()]
    if not isinstance(raw, list):
        return None, f"a list needs fields.rows: up to {max_rows} of {{label, value?, state?, id?, detail?, lat?, lon?, link?}}"
    if len(raw) > max_rows:
        more = "" if active else f" ({MAX_ROWS} with bind or action)"
        return None, f"rows has {len(raw)} rows; at most {max_rows}{more}"
    rows, used, located = [], set(), 0
    for index, item in enumerate(raw):
        item = hub._json_arg(item)
        extra = item if isinstance(item, dict) else {}
        if isinstance(extra, dict) and not extra.get("label") and (extra.get("name") or extra.get("title")):
            extra = dict(extra, label=extra.get("name") or extra.get("title"))
            item = extra
        row = hub._row(item)
        if row is None:
            return None, f"rows[{index}] needs a label"
        row["label"] = " ".join(str(row["label"]).split())
        if "value" in row and (not isinstance(row["value"], (str, int, float)) or isinstance(row["value"], bool)):
            row["value"] = str(row["value"])
        if "state" in row:
            state = str(row["state"]).strip().lower()
            if state not in hub.STATES:
                return None, f"rows[{index}].state is ok, warn, bad or info"
            row["state"] = state
        given = str(extra.get("id") or "").strip().lower()
        if given or active:
            rid = given if ROW_ID.match(given) else slug_id(given or row["label"])
            base, n = rid, 2
            while rid in used:
                suffix = f"-{n}"
                rid, n = base[:32 - len(suffix)] + suffix, n + 1
            used.add(rid)
            row = {"id": rid, **row}
        detail = " ".join(str(extra.get("detail") or extra.get("address") or extra.get("subtitle") or "").split())
        if detail:
            if len(detail) > MAX_DETAIL:
                return None, f"rows[{index}].detail is at most {MAX_DETAIL} characters"
            row["detail"] = detail
        lat, lon = _coords(extra)
        if lat == "bad":
            return None, (f"rows[{index}] ({row['label']}): lat and lon are numbers (degrees, WGS 84), both or neither: "
                          "look the address up with relay_geocode, never guess")
        if lat is not None:
            row["lat"], row["lon"] = lat, lon
            located += 1
        if extra.get("link") not in (None, "") or extra.get("url") not in (None, ""):
            link, problem = parse_row_link(extra.get("link") if extra.get("link") not in (None, "") else extra.get("url"))
            if problem:
                return None, f"rows[{index}].{problem}"
            row["link"] = link
        rows.append(row)
    f["rows"] = rows
    bind, problem = _bind(f.get("bind"), located, action)
    if problem:
        return None, problem
    for name, value in (("bind", bind), ("action", action)):
        if value is None:
            f.pop(name, None)
        else:
            f[name] = value
    if "row_state" in f:
        state, problem = _row_state(f["row_state"], action, rows)
        if problem:
            return None, problem
        if state is None:
            f.pop("row_state")
        else:
            f["row_state"] = state
    limit = MAX_FIELDS_BYTES if active else hub.HOME_MAX_FIELDS_BYTES
    size = hub.utf8_len(hub.compact(f))
    if size > limit:
        more = "" if active else f" ({MAX_FIELDS_BYTES} with bind or action)"
        return None, f"fields are {size} bytes as JSON; at most {limit}{more} (shorten details, or fewer rows)"
    return f, None


def marks(fields) -> dict | None:
    """The person's marks as the bot reads them (relay_home_widget_list): a toggle's rows on and off by label, a
    counter's value per row. None for a list without an action."""
    if not isinstance(fields, dict) or not isinstance(fields.get("action"), dict):
        return None
    action = fields["action"]
    key = action.get("key")
    state = fields.get("row_state") if isinstance(fields.get("row_state"), dict) else {}
    rows = [r for r in (fields.get("rows") or []) if isinstance(r, dict)]
    if action.get("type") == "toggle":
        on_ids = {r.get("id") for r in rows if (state.get(r.get("id")) or {}).get(key) is True}
        return {"key": key, "label": action.get("label"),
                "on": [r.get("label") for r in rows if r.get("id") in on_ids],
                "off": [r.get("label") for r in rows if r.get("id") not in on_ids]}
    return {"key": key, "label": action.get("label"),
            "values": [{"label": r.get("label"), "value": (state.get(r.get("id")) or {}).get(key, 0)} for r in rows]}
