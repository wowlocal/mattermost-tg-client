"""client_location — the phone's current location, once, when the person's question needs it («где ближайшая?»)
(docs/relay-location-widgets.md; server plugin 0.25.0 gates the action on the device feature ``location``).

The command goes through the client channel like the browser's: the phone answers with its own fix after the
system's location permission (asked the first time, the only prompt), or with why it could not. Nothing is kept:
the answer is for this turn. Home Screen lists never need it (the phone sorts them itself).

Device contract: action ``location``, args ``{accuracy: best|approximate, max_age_ms, timeout_ms}`` → ``{ok: true,
lat, lon, accuracy_m, at (ms since 1970)}`` or ``{ok: false, error: location_denied | location_unavailable |
location_timeout}``.
"""

from __future__ import annotations

import json

from . import _schema

ACTION = "location"

GUIDANCE = {
    "location_denied": ("The person has not allowed Relay to use their location (or turned it off): say so in one "
                        "line and answer without it (ask which area they are in); Settings → Relay → Location turns "
                        "it on."),
    "location_unavailable": "The phone could not get a fix right now: answer without it or ask where they are.",
    "location_timeout": "No fix in time (indoors, or GPS off): answer without it or ask where they are.",
    "unsupported": "This person's Relay app is older and cannot share its location: ask where they are.",
}


def client_location(args: dict, **_kw):
    from . import _command_result
    args = dict(args or {})
    accuracy = str(args.get("accuracy") or "best").strip().lower()
    if accuracy not in ("best", "approximate"):
        accuracy = "best"
    try:
        max_age_s = max(0, min(600, int(float(60 if args.get("max_age_s") in (None, "") else args["max_age_s"]))))
        timeout_s = max(3, min(30, int(float(12 if args.get("timeout_s") in (None, "") else args["timeout_s"]))))
    except (TypeError, ValueError):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "max_age_s and timeout_s are seconds"})
    result = _command_result(ACTION, {"accuracy": accuracy, "max_age_ms": max_age_s * 1000, "timeout_ms": timeout_s * 1000},
                             timeout_s=timeout_s + 20)
    result.pop("client_features", None)
    result.pop("task_ignored", None)
    reason = result.get("error") if result.get("error") != "unsupported" else "unsupported"
    if result.get("reason") == "unsupported":
        reason = "unsupported"
    if result.get("ok"):
        result["guidance"] = ("The person's location for this answer only: use it for distances or the nearest place; "
                              "work it out yourself (straight line × 1.25 at about 80 m a minute for walking) and do not "
                              "send it to other services (routing sites, search, the web), store it, or repeat the "
                              "coordinates unless they ask. A route link (2GIS, Yandex) starting from «my location» needs "
                              "no coordinates of theirs.")
    elif reason in GUIDANCE:
        result["guidance"] = GUIDANCE[reason]
    return json.dumps(result, ensure_ascii=False)


SCHEMAS = {
    "client_location": _schema(
        "client_location",
        "Ask the person's phone for its current location, once, when their question needs it («где ближайшая точка?», "
        "«сколько идти до…», «что рядом»). The phone asks them for location permission the first time (the system "
        "prompt). Returns {lat, lon, accuracy_m, at} or why not (location_denied, location_unavailable, "
        "location_timeout). Not for Home Screen lists: the phone sorts those by distance itself. Never store it.",
        {"accuracy": {"type": "string", "enum": ["best", "approximate"], "description": "best (default) or approximate (a city block)"},
         "max_age_s": {"type": "integer", "description": "A fix up to this old is fine (default 60)"},
         "timeout_s": {"type": "integer", "description": "How long the phone may try (3-30, default 12)"}},
        []),
}


def register(ctx) -> None:
    ctx.register_tool(name="client_location", toolset="relay_browser", schema=SCHEMAS["client_location"],
                      handler=client_location, emoji="📍")
