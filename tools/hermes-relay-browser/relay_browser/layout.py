"""relay_apps_layout — arrange the person's Relay Apps tab (docs/relay-apps-layout.md, server plugin 0.12.0).

``get`` reads what you last set, what each of the person's devices shows now (and whether the person changed it
after you), and every tile you can place. ``set`` writes a new revision of your layout (``PUT /v1/layout``): your
tiles in order with their sizes (``tiles``) and the rest of your tiles (``hidden``; together they must name every tile
of yours), and, per app, whether a tap expands a tile in place or opens the app full screen (``open_modes``, kept on
each app's record: ``PATCH /v1/apps/{id} {open_mode}``). Each device applies a revision once, as if the person had
arranged the tab that way; the person's own changes after it stay until you set another one.
"""

from __future__ import annotations

import json
import urllib.parse

from . import _credentials, _request, _schema, _target, PLUGIN_ROOT

TOOLSET = "relay_apps"

LAYOUT_GUIDANCE = (
    "Arranging the Apps tab: call relay_apps_layout(action: get) first (the tiles you can place, what the phone "
    "shows now, whether the person changed it since your last layout). Then set YOUR tiles in order, most-used first: "
    "tiles = [{tile: widget, app, widget, size}, {tile: app, app}, {tile: browser}], and every other tile of yours in "
    "hidden (tiles and hidden together must name all of them; a hidden widget is removed from the tab, a hidden icon "
    "too, but an app none of whose shown widgets opens it keeps its icon). Other bots' tiles follow yours. The grid is "
    "4 columns: S widgets are 2x2 (two side by side, or one beside four icons), M 4x2 and L 4x4 span the width; "
    "widgets have no name under them, so the widget itself must say what it is. open_modes per app: \"expand\" (a tap "
    "on a widget grows it into a card over the tab, with a full-screen button; the default for widgets) or "
    "\"fullscreen\" (the app opens full screen; the default for icons; best for editors, maps, long lists); null goes "
    "back to relay.json \"open_mode\" and the defaults. A layout overrides what the person arranged by hand: set "
    "one when they ask you to arrange the tab, or right after you made or reworked apps, not on every push. When they "
    "asked for this change, just do it (their request is the go-ahead, even if get says changed_by_person); only when "
    "you act unasked and get says changed_by_person, ask before undoing their arrangement. ")


def _ctx():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _tile(raw) -> dict | None:
    """A tile as the plugin takes it; strings like "widget:notes/today:m", "app:notes", "browser" are accepted too."""
    if isinstance(raw, dict):
        out = {k: raw[k] for k in ("tile", "app", "widget", "size") if raw.get(k) not in (None, "")}
        if "tile" not in out and out.get("app"):
            out["tile"] = "widget" if out.get("widget") else "app"
        return out if out.get("tile") else None
    if isinstance(raw, str):
        text = raw.strip()
        if text == "browser":
            return {"tile": "browser"}
        kind, _, rest = text.partition(":")
        if kind == "app" and rest:
            return {"tile": "app", "app": rest}
        if kind == "widget" and "/" in rest:
            app, _, widget = rest.partition("/")
            widget, _, size = widget.partition(":")
            out = {"tile": "widget", "app": app, "widget": widget}
            if size:
                out["size"] = size
            return out
    return None


def relay_apps_layout(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    action = str(args.get("action") or "get").strip().lower()
    if action == "get":
        status, body = _request("GET", f"{base}{PLUGIN_ROOT}/v1/layout?user_id={user}", token, None, 30)
        if status == 404:
            return json.dumps({"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.12.0 (no layouts)"})
        if status != 200:
            return json.dumps({"ok": False, "status": status, **(body if isinstance(body, dict) else {})})
        out = {"ok": True, **body}
        if not out.get("devices"):
            out["note"] = "no device has reported its tab yet (an older Relay, or the person has not opened it since)"
        return json.dumps(out)
    if action != "set":
        return json.dumps({"ok": False, "error": "bad_args", "detail": "action is get or set"})
    payload: dict = {"user_id": user, "channel_id": channel}

    def tile_list(name):
        raw = args.get(name)
        if raw is None:
            return None, None
        if isinstance(raw, str):
            try:
                raw = json.loads(raw)
            except ValueError:
                raw = [part for part in raw.replace(",", " ").split() if part]
        if not isinstance(raw, list):
            return None, f"{name} is a list of {{tile, app, widget, size}}"
        out = []
        for index, item in enumerate(raw):
            tile = _tile(item)
            if tile is None:
                return None, f"{name}[{index}] is not a tile: {item!r}"
            out.append(tile)
        return out, None

    tiles, problem = tile_list("tiles")
    hidden, problem2 = tile_list("hidden")
    if problem or problem2:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem or problem2})
    modes = args.get("open_modes")
    if isinstance(modes, str) and modes.strip():
        try:
            modes = json.loads(modes)
        except ValueError:
            modes = "bad"
    if modes and not isinstance(modes, dict):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "open_modes is an object {app: \"expand\" | \"fullscreen\" | null}"})
    if tiles is None and not modes:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "set needs tiles (your tiles in order, with hidden: the rest), open_modes, or both"})
    out: dict = {"ok": True}
    if tiles is not None:
        payload["tiles"] = tiles
        payload["hidden"] = hidden or []
        status, body = _request("PUT", f"{base}{PLUGIN_ROOT}/v1/layout", token, payload, 30)
        if status == 404:
            return json.dumps({"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.12.0 (no layouts)"})
        if status != 200:
            return json.dumps({"ok": False, "status": status, **(body if isinstance(body, dict) else {})})
        layout = body.get("layout") or {}
        out.update({"rev": layout.get("rev"), "layout": layout, "devices": body.get("devices") or []})
        if body.get("warnings"):
            out["warnings"] = body["warnings"]
    if modes:
        applied, failed = {}, {}
        for app, mode in modes.items():
            value = None if mode in (None, "", "default") else mode
            status, body = _request("PATCH", f"{base}{PLUGIN_ROOT}/v1/apps/{urllib.parse.quote(str(app), safe='')}", token, {"open_mode": value}, 30)
            if status == 200 and (value is None or body.get("open_mode") == value):
                applied[app] = value or "default"
            elif status == 200:
                failed[app] = "the server's Relay plugin is older than 0.12.0 (it ignored open_mode)"
            else:
                failed[app] = (body or {}).get("detail") or (body or {}).get("error") or f"HTTP {status}"
        out["open_modes"] = applied
        if failed:
            out["ok"] = bool(applied) or tiles is not None
            out["open_mode_errors"] = failed
    out["note"] = ("the person's devices apply it at their next sync (within seconds while Relay is open); "
                   "relay_apps_layout(get) shows what they show")
    return json.dumps(out)


SCHEMA = _schema(
    "relay_apps_layout",
    "Read or arrange the person's Relay Apps tab: the order of your apps' tiles (widgets, icons, the Browser), widget "
    "sizes, which of your widgets and icons show, and per app whether a tap expands the tile in place or opens the "
    "app full screen. " + LAYOUT_GUIDANCE,
    {"action": {"type": "string", "enum": ["get", "set"], "description": "get (default): what you set, what each device shows, the tiles you can place. set: a new layout."},
     "tiles": {"type": "array", "description": "set: your tiles shown, in order (left to right, top to bottom). Each {tile: \"widget\", app, widget, size: s|m|l} | {tile: \"app\", app} | {tile: \"browser\"}, or the short form \"widget:<app>/<widget>:<size>\", \"app:<app>\", \"browser\". Leave out to change only open_modes.",
               "items": {"type": ["object", "string"]}},
     "hidden": {"type": "array", "description": "set (with tiles): every other tile of yours, hidden from the tab (same forms, no size). tiles + hidden must name all your tiles (get lists them).",
                "items": {"type": ["object", "string"]}},
     "open_modes": {"type": "object", "description": "set: {app: \"expand\" | \"fullscreen\" | null}; null follows the app's relay.json open_mode again."}},
    [])

TOOLS = (("relay_apps_layout", relay_apps_layout, "🧩"),)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMA, handler=handler, emoji=emoji)
