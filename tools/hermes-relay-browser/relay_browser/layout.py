"""relay_apps_layout — arrange the person's Relay Apps tab (docs/relay-apps-layout.md, server plugin 0.12.1).

A screen per device (0.12.1): ``set`` takes a ``target`` (all, phone, tablet or one device id from ``get``), so the
phone and the iPad get their own arrangement; ``generate`` asks the plugin for a tablet screen made from the phone's
(the person's "redo the iPad screen"). With a target other than all, ``open_modes`` go into that revision (those
devices only); with all they patch each app's record, as before.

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
    "4 columns on a phone: S widgets are 2x2 (two side by side, or one beside four icons), M 4x2 and L 4x4 span the "
    "width; widgets have no name under them, so the widget itself must say what it is. Each device has its own "
    "screen: get lists the person's devices (form phone or tablet, screen size, effective_rev). Design per form "
    "factor: on a tablet (iPad: the tab fills the window, 8 columns portrait, 12 landscape, widgets grow wider) use "
    "bigger widgets (M and L), put the glanceable ones first and set widgets_first: true (widgets, then a row of "
    "icons); keep the phone compact (S, most-used first). target: \"phone\", \"tablet\", a device id, or "
    "\"all\" (the default; it replaces your phone/tablet/device layouts). A tablet without a layout of yours gets "
    "a generated one from the phone's order; action generate (target tablet or a device) makes it again when the "
    "person asks to redo the iPad screen. open_modes per app: \"expand\" (the default: a tap on a widget grows it "
    "into a card over the tab, with a full-screen button; best for glanceable or interactive widgets and small apps) "
    "or \"fullscreen\" (the app opens over the whole screen; best for readers, long documents, maps, games and "
    "editors); decide case by case, per device when it matters (target + open_modes, tiles may be left out). The "
    "person's own long-press choice still wins. With target all, null goes back to relay.json \"open_mode\" and the "
    "defaults. A layout overrides what the person arranged by hand on those devices: set "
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
    target = str(args.get("target") or "all").strip()
    if action == "generate":
        if target.lower() == "all":
            target = "tablet"
        status, body = _request("POST", f"{base}{PLUGIN_ROOT}/v1/layout/generate", token,
                                {"user_id": user, "channel_id": channel, "target": target}, 30)
        if status == 404:
            return json.dumps({"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.12.1 (no generated screens)"})
        if status != 200:
            return json.dumps({"ok": False, "status": status, **(body if isinstance(body, dict) else {})})
        layout = body.get("layout") or {}
        return json.dumps({"ok": True, "rev": layout.get("rev"), "layout": layout, "devices": body.get("devices") or [],
                           "note": "generated from the phone's order with bigger widgets, widgets first; adjust it with set (same target) if needed"})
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
        return json.dumps({"ok": False, "error": "bad_args", "detail": "action is get, set or generate"})
    payload: dict = {"user_id": user, "channel_id": channel}
    everyone = target.lower() in ("", "all")
    if not everyone:
        payload["target"] = target
    widgets_first = args.get("widgets_first")
    if isinstance(widgets_first, str):
        widgets_first = {"true": True, "false": False}.get(widgets_first.strip().lower())
    if isinstance(widgets_first, bool):
        payload["widgets_first"] = widgets_first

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
    if tiles is None and not modes and "widgets_first" not in payload:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "set needs tiles (your tiles in order, with hidden: the rest), open_modes, widgets_first, or some of them"})
    out: dict = {"ok": True}
    if modes:
        # In the revision too (null clears that app's mode there and in your narrower revisions; tiles may be left
        # out to keep the arrangement). With target all they also go on each app's record (below), which new devices
        # and older builds follow.
        payload["open_modes"] = {app: (None if mode in (None, "", "default") else mode) for app, mode in modes.items()}
        if not everyone:
            modes = None
    if tiles is not None or not everyone or "widgets_first" in payload or "open_modes" in payload:
        if tiles is not None:
            payload["tiles"] = tiles
            payload["hidden"] = hidden or []
        status, body = _request("PUT", f"{base}{PLUGIN_ROOT}/v1/layout", token, payload, 30)
        best_effort = everyone and tiles is None and "widgets_first" not in payload
        if best_effort and status != 200:
            # Everyone's open modes alone: the records (below) carry them; an older plugin has no modes-only revision.
            pass
        elif status == 404:
            return json.dumps({"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.12.0 (no layouts)"})
        elif status != 200:
            return json.dumps({"ok": False, "status": status, **(body if isinstance(body, dict) else {})})
        else:
            layout = body.get("layout") or {}
            if not everyone and layout.get("target") in (None, "all"):
                return json.dumps({"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.12.1 (no per-device layouts); it set everyone's"})
            out.update({"rev": layout.get("rev"), "target": layout.get("target") or "all", "layout": layout, "devices": body.get("devices") or []})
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
    {"action": {"type": "string", "enum": ["get", "set", "generate"], "description": "get (default): your layouts, the person's devices (form, screen, what each shows), the tiles you can place. set: a new layout. generate: a tablet screen made from the phone's (target tablet or a device id)."},
     "target": {"type": "string", "description": "set / generate: \"all\" (default for set; replaces your narrower ones), \"phone\", \"tablet\" (default for generate), or a device id from get."},
     "widgets_first": {"type": "boolean", "description": "set: on those devices, widgets first then the icons (the dashboard order; generated tablet screens have it)."},
     "tiles": {"type": "array", "description": "set: your tiles shown, in order (left to right, top to bottom). Each {tile: \"widget\", app, widget, size: s|m|l} | {tile: \"app\", app} | {tile: \"browser\"}, or the short form \"widget:<app>/<widget>:<size>\", \"app:<app>\", \"browser\". Leave out to change only open_modes.",
               "items": {"type": ["object", "string"]}},
     "hidden": {"type": "array", "description": "set (with tiles): every other tile of yours, hidden from the tab (same forms, no size). tiles + hidden must name all your tiles (get lists them).",
                "items": {"type": ["object", "string"]}},
     "open_modes": {"type": "object", "description": "set: {app: \"expand\" | \"fullscreen\" | null}. With target all they go on each app (null: relay.json's open_mode again); with another target they hold on those devices only."}},
    [])

TOOLS = (("relay_apps_layout", relay_apps_layout, "🧩"),)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMA, handler=handler, emoji=emoji)
