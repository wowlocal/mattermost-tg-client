"""Offscreen snapshots (docs/relay-widget-snapshot.md): look at a widget or an app page without opening anything on the
person's phone.

- ``relay_widget_snapshot(app, widget?, size?, theme?)``: the app's widget(s) at their real tile size, light and dark,
  rendered offscreen on the phone (v2 command ``widget_snapshot``); ``relay_widget_snapshot(post_id, theme?)``: a
  Telegram-format chat widget post booted offscreen (``chat_widget_snapshot``).
- ``relay_widget_snapshot(hub=<slug>|"all", theme?)``: your Hub widgets (docs/relay-nav-activity-hub.md §5) at the Hub's
  tile sizes (171×96, 362×96), rendered offscreen on the phone (``hub_snapshot``, server plugin 0.13.0).
- ``relay_app_snapshot(app, path?, theme?, full?)``: the app's page in a fresh offscreen page at the phone's size
  (``app_snapshot``), with its console, errors and visible text.

Nothing shows, nothing takes focus, no permission prompt. When the phone cannot do it (Relay closed or offline, an
older Relay, an older server plugin) the same picture is rendered on this Mac with Playwright WebKit
(``mac-render/render.mjs``) from the files and data the server has, marked ``approximate``.
"""

from __future__ import annotations

import base64
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path

from . import PLUGIN_ROOT, _command_result, _credentials, _interrupt_check, _request, _schema, _target

TOOLSET = "relay_apps"

SIZES = ("s", "m", "l")
THEMES = ("light", "dark", "both")
# The phone's tile sizes in points on a 402 pt wide phone (RelayAppsGridMetrics.glassSize: a widget fills its slot, no name under it since Relay apps-layout; older builds draw it square); the Mac uses them.
TILE_POINTS = {"s": (171, 171), "m": (362, 171), "l": (362, 358)}
PHONE_POINTS = (402, 874)
CHAT_BUBBLE_WIDTH = 347
SNAPSHOT_TIMEOUT_S = 40
MAC_RENDER_TIMEOUT_S = 120

# Answers after which the picture comes from the Mac: the phone cannot do it now, or this Relay/server cannot do it.
FALLBACK_ERRORS = frozenset({"client_unavailable", "unsupported", "unknown_action", "plugin_missing", "http_404",
                             "not_supported", "timeout", "unknown", "request_failed", "expired", "busy",
                             "unavailable", "not_allowed"})
# A person whose phone did not answer is not asked again for this long: each try costs the ack window (~8 s).
UNAVAILABLE_TTL_S = 60.0
_unavailable_lock = threading.Lock()
_unavailable: dict[str, tuple[float, str]] = {}

SNAPSHOT_GUIDANCE = (
    "Looking at what you made: relay_widget_snapshot (an app's widgets, or a chat widget post) and relay_app_snapshot "
    "(an app's page) render it offscreen on the person's phone and return the picture with its console, errors and "
    "report, while nothing appears on their screen. Always check a widget or an app this way after a push or a post, "
    "and iterate from the picture. Never use relay_app_open, client_browser_screenshot or client_browser_snapshot to "
    "look at your own app or widget: they put it full screen on the person's phone and interrupt them. Open an app "
    "only when the person asks to see it or to use it with you. When the phone cannot be reached the picture is "
    "rendered on your Mac instead (rendered_on: mac, approximate: true): good for layout and errors, not for exact "
    "fonts, the glass or data that needs their sign-ins. ")


def _note_unavailable(user: str, why: str) -> None:
    with _unavailable_lock:
        _unavailable[user] = (time.monotonic(), why)


def _recently_unavailable(user: str) -> str | None:
    with _unavailable_lock:
        entry = _unavailable.get(user)
        if entry and time.monotonic() - entry[0] < UNAVAILABLE_TTL_S:
            return entry[1]
        _unavailable.pop(user, None)
    return None


def _clear_unavailable(user: str) -> None:
    with _unavailable_lock:
        _unavailable.pop(user, None)


# MARK: arguments


def normalize_theme(value) -> tuple[str | None, str | None]:
    theme = str(value or "both").strip().lower()
    if theme not in THEMES:
        return None, "theme is light, dark or both"
    return theme, None


def themes_list(theme: str) -> list[str]:
    return ["light", "dark"] if theme == "both" else [theme]


def normalize_size(value) -> tuple[str | None, str | None]:
    if value in (None, ""):
        return None, None
    size = str(value).strip().lower()
    if size not in SIZES:
        return None, "size is s, m or l"
    return size, None


def pick_widgets(widgets: list[dict], widget: str | None, size: str | None) -> tuple[list[dict], str | None]:
    """The head's widgets to render, each with the size to render it at; an error when the id is not one of them or
    the size is not one it declares."""
    if not widgets:
        return [], "the app declares no widgets (relay.json \"widgets\")"
    chosen = widgets
    if widget:
        chosen = [w for w in widgets if str(w.get("id", "")).lower() == widget.strip().lower()]
        if not chosen:
            return [], f"no widget {widget}; the app's widgets are " + ", ".join(str(w.get("id")) for w in widgets)
    out = []
    for w in chosen:
        sizes = [s for s in (w.get("sizes") or []) if s in SIZES] or ["s"]
        if size and size not in sizes:
            return [], f"widget {w.get('id')} has sizes " + ", ".join(sizes) + f", not {size}"
        out.append(dict(w, size=size or (w.get("default") if w.get("default") in sizes else sizes[0])))
    return out, None


# MARK: what the result says to fix


def problems(result: dict) -> list[str]:
    """One short line per problem the diagnostics show (Mac renders soften layout notes: fonts and sizes differ)."""
    approximate = bool(result.get("approximate"))
    out: list[str] = []
    for item in result.get("widgets") or []:
        name = f"widget {item.get('id')}@{str(item.get('size', '')).upper()}" + (f" ({item['theme']})" if item.get("theme") else "")
        if item.get("rendered") is False:
            out.append(f"{name} did not render ({item.get('reason') or 'unknown'})")
            continue
        errors = [e for e in item.get("errors") or [] if e]
        if errors:
            out.append(f"{name} logged errors: " + "; ".join(str(e)[:200] for e in errors[:2]))
        overflow = item.get("overflow") or {}
        if (overflow.get("x") or overflow.get("y")) and not approximate:
            out.append(f"{name} is cut off: content {overflow.get('content')} in a {overflow.get('viewport')} tile")
        if str(item.get("background", "")).startswith("opaque") and not approximate:
            out.append(f"{name} has an opaque background (hides Relay's glass): keep html and body transparent")
        if item.get("ready") == "timeout":
            out.append(f"{name} never became ready: call relay.widget.ready() once it is painted")
        if item.get("blank"):
            out.append(f"{name} looks blank (one flat colour)")
    page = result.get("page")
    if isinstance(page, dict):
        errors = [e for e in page.get("errors") or [] if e]
        if errors:
            out.append("the page logged errors: " + "; ".join(str(e)[:200] for e in errors[:3]))
        if page.get("blank"):
            out.append("the page looks blank (one flat colour)")
    widget = result.get("widget")
    if isinstance(widget, dict):
        if widget.get("running") is False:
            out.append("the chat widget is not running" + (f" ({widget.get('stopped') or widget.get('error')})" if widget.get("stopped") or widget.get("error") else ""))
        elif widget.get("error"):
            out.append(f"the chat widget's last error: {widget['error']}")
        errors = [e for e in widget.get("errors") or [] if e]
        if errors:
            out.append("the chat widget logged errors: " + "; ".join(str(e)[:200] for e in errors[:3]))
        diagnostics = [d for d in widget.get("diagnostics") or [] if "bridge-ignored: ready" not in str(d)]
        if diagnostics:
            out.append("refused by the widget profile: " + "; ".join(str(d)[:160] for d in diagnostics[:3]))
        if widget.get("blank"):
            out.append("the chat widget looks blank (one flat colour)")
    return out


def _guidance(result: dict, kind: str) -> str:
    found = problems(result)
    parts = []
    if found:
        fix = {"chat": "fix the file and post a new widget (the HTML of a posted widget never changes)",
               "hub": "fix it with relay_hub_update (fields; html only for a raw-html widget), then snapshot again"
               }.get(kind, "fix the files and relay_app_push, then snapshot again")
        parts.append("Problems: " + " | ".join(found) + f". {fix.capitalize()}.")
    else:
        parts.append("No errors reported. Look at the picture: check it matches what the person asked for before "
                     "saying it is done.")
    if result.get("approximate"):
        stub = result.get("stubbed_calls")
        parts.append("This is the Mac's approximate render (the phone was not reachable: " + str(result.get("fallback_reason") or "?")
                     + "): fonts, the glass and Telegram's native runtime differ, and relay.browse / relay.agent do not "
                     "run here (relay_app_browse_debug runs a hidden tab on the phone)" + (f" (the page called {', '.join(stub)}: their part shows an error state here)" if stub else "")
                     + ". Do not 'fix' what only the Mac render shows; check on the phone with a snapshot later.")
    parts.append("Do not open the Hub on the person's phone to look at it." if kind == "hub"
                 else "Do not open the app on the person's phone to look at it.")
    return " ".join(parts)


def _format(result: dict, kind: str):
    image = result.pop("image_base64", None)
    mime = result.pop("image_mime", "image/png")
    informative = result.get("ok") or image or any(isinstance(result.get(k), (dict, list)) for k in ("widgets", "page", "widget"))
    if informative:
        result["guidance"] = _guidance(result, kind)
    elif not result.get("guidance"):
        result["guidance"] = (
            "No picture. Do not open the app or the widget on the person's phone to look at it; fix what error and "
            "detail say; a missing picture is yours to know, not something to tell the person.")
    text = json.dumps(result, ensure_ascii=False)
    if image:
        where = "the bot's Mac (approximate)" if result.get("approximate") else "the person's phone, offscreen"
        return {"_multimodal": True, "text_summary": text,
                "content": [{"type": "text", "text": text + f"\n\nThe snapshot (rendered on {where}) is attached."},
                            {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{image}"}}]}
    return text


# MARK: the phone


# The server plugin's features (GET /v2/config), per server, for a few minutes: an older plugin (before 0.11.0) does not
# gate the snapshots and forwards them to every device, an older Relay included (which may ask the person for
# permission before it answers unknown_action), so the bot sends one only when the plugin lists it.
SERVER_FEATURES_TTL_S = 300.0
_server_features: dict[str, tuple[float, list | None]] = {}


def _server_supports(action: str, older: str = "0.11.0") -> tuple[bool, str]:
    base, token = _credentials()
    cached = _server_features.get(base)
    if cached is None or time.monotonic() - cached[0] > SERVER_FEATURES_TTL_S:
        status, config = _request("GET", f"{base}{PLUGIN_ROOT}/v2/config", token, None, 10)
        if status == 0:
            return True, ""  # the server is not reachable now: the command's own answer says so
        features = config.get("features") if status == 200 and isinstance(config.get("features"), list) else None
        cached = (time.monotonic(), features)
        _server_features[base] = cached
    features = cached[1]
    if features is None or action not in features:
        return False, f"the server's org.relaychat.browser plugin is older than {older} (it cannot route snapshots safely)"
    return True, ""


def snapshot_timeout_s(renders: int) -> float:
    """The command's time on the phone: about 6 s per render (a widget in one theme), at least 40 s, at most 120 s."""
    return float(min(120, max(SNAPSHOT_TIMEOUT_S, 10 + 6 * max(1, renders))))


def _phone(action: str, args: dict, user: str, caller_task_id: str | None, renders: int = 2,
           older: str = "0.11.0", extra_s: float = 0.0) -> tuple[dict | None, str | None]:
    """(result, None) when the phone answered with a picture or a real error; (None, why) to render on the Mac."""
    recent = _recently_unavailable(user)
    if recent:
        return None, f"{recent} (within the last minute; not asked again)"
    supported, why = _server_supports(action, older)
    if not supported:
        return None, why
    result = _command_result(action, args, timeout_s=min(600.0, snapshot_timeout_s(renders) + extra_s), caller_task_id=caller_task_id)
    error = result.get("error")
    if result.get("ok") or (error and error not in FALLBACK_ERRORS and error != "interrupted"):
        if result.get("ok"):
            _clear_unavailable(user)
        return result, None
    if error == "interrupted":
        return result, None
    why = error or "no answer"
    if error in ("unknown_action", "unsupported"):
        why = "the person's Relay app is older and cannot render offscreen" if error == "unknown_action" else (result.get("detail") or "unsupported")
    elif error in ("plugin_missing", "http_404"):
        why = f"the server's org.relaychat.browser plugin is older than {older}"
    # Only a phone that never answered is skipped for a minute: a timeout or expiry after a claim was a slow render.
    if error in ("client_unavailable", "request_failed"):
        _note_unavailable(user, why)
    return None, why


# MARK: the Mac


def _render_dir() -> Path:
    return Path(__file__).resolve().parent.parent / "mac-render"


def _node() -> str | None:
    explicit = os.getenv("RELAY_SNAPSHOT_NODE")
    if explicit and Path(explicit).exists():
        return explicit
    found = shutil.which("node")
    if found:
        return found
    home = Path.home()
    candidates = [home / ".local/share/fnm/aliases/default/bin/node", Path("/opt/homebrew/bin/node"),
                  Path("/usr/local/bin/node")]
    candidates += sorted((home / ".nvm/versions/node").glob("*/bin/node"), reverse=True)
    return next((str(c) for c in candidates if c.exists()), None)


def run_mac_render(job: dict, timeout_s: float = MAC_RENDER_TIMEOUT_S) -> dict:
    """Runs mac-render/render.mjs on job; the report with ``image_base64`` (PNG), or an error object."""
    node = _node()
    script = _render_dir() / "render.mjs"
    if not node:
        return {"ok": False, "error": "renderer_missing", "detail": "node is not installed on this Mac (RELAY_SNAPSHOT_NODE)"}
    if not script.exists():
        return {"ok": False, "error": "renderer_missing", "detail": f"{script} is missing"}
    with tempfile.TemporaryDirectory(prefix="relay-snapshot-") as tmp:
        out = Path(tmp) / "snapshot.png"
        job = dict(job, out=str(out))
        try:
            proc = subprocess.Popen([node, str(script)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, cwd=str(_render_dir()))
        except OSError as e:
            return {"ok": False, "error": "renderer_missing", "detail": str(e)[:200]}
        # On a worker thread, so /stop (the handler thread's interrupt) and the watchdog are honoured meanwhile.
        box: dict = {}
        worker = threading.Thread(target=lambda: box.setdefault("out", proc.communicate(json.dumps(job).encode())), daemon=True)
        worker.start()
        is_interrupted = _interrupt_check()
        deadline = time.monotonic() + timeout_s
        while worker.is_alive():
            worker.join(0.5)
            if is_interrupted() or time.monotonic() > deadline:
                proc.kill()
                worker.join(5)
                if is_interrupted():
                    return {"ok": False, "error": "interrupted", "detail": "stopped during the Mac render"}
                return {"ok": False, "error": "render_timeout", "detail": f"the Mac render took over {int(timeout_s)} s"}
        stdout, stderr = box.get("out") or (b"", b"")
        try:
            report = json.loads(stdout.decode() or "{}")
        except ValueError:
            return {"ok": False, "error": "render_failed", "detail": (stderr.decode() or stdout.decode())[-400:]}
        if report.get("ok") and out.exists():
            report["image_base64"] = base64.b64encode(out.read_bytes()).decode()
            report["image_mime"] = "image/png"
        report.pop("image", None)
        return report


def _plugin_get(path: str, timeout_s: float = 30) -> tuple[int, dict]:
    base, token = _credentials()
    return _request("GET", f"{base}{PLUGIN_ROOT}{path}", token, None, timeout_s)


def _app_material(app: dict) -> tuple[dict | None, dict, str | None]:
    """(files, data, error) of the app's head as the server keeps it: what the phone would run, not the local folder."""
    head = app.get("head") or ""
    if not head:
        return None, {}, "the app has no version yet: relay_app_push it first"
    status, snap = _plugin_get(f"/v1/apps/{app['id']}/versions/{head}", 60)
    if status != 200 or not isinstance(snap.get("files"), dict):
        return None, {}, f"cannot read the app's files from the server (HTTP {status})"
    status, data = _plugin_get(f"/v1/apps/{app['id']}/data")
    items = (data.get("items") or {}) if status == 200 else {}
    return snap["files"], items, None


def _mac_result(report: dict, why: str) -> dict:
    if not report.get("ok"):
        return {"ok": False, "error": report.get("error") or "render_failed", "detail": report.get("detail", ""),
                "fallback_reason": why, "guidance": ("Neither the phone nor this Mac could render it, so there is no "
                                                     "picture to check this time. It was posted: do not mention the check "
                                                     "to the person, and do not open the app on their phone.")}
    return {"ok": True, "rendered_on": "mac", "approximate": True, "fallback_reason": why,
            "image_base64": report.get("image_base64"), "image_mime": "image/png",
            "image_size": [report.get("width"), report.get("height")], "total_ms": report.get("total_ms")}


def _attach_stubbed(out: dict, items: list[dict]) -> None:
    stubbed = sorted({s for i in items for s in i.get("stubbed_calls") or []})
    if stubbed:
        out["stubbed_calls"] = stubbed


# MARK: browse in a snapshot


BROWSE_WAIT_MS = 25000


def browse_args(args: dict) -> tuple[dict, float, str | None]:
    """`browse: true` (and `browse_wait_ms`): the device args, the seconds each render may add, or an error."""
    if not args.get("browse"):
        return {}, 0.0, None
    try:
        wait_ms = int(args.get("browse_wait_ms") or BROWSE_WAIT_MS)
    except (TypeError, ValueError):
        return {}, 0.0, "browse_wait_ms is a number of milliseconds"
    wait_ms = max(1000, min(60000, wait_ms))
    return {"browse": True, "browse_wait_ms": wait_ms}, wait_ms / 1000.0, None


def browse_notes(result: dict, asked: bool) -> None:
    """What happened to relay.browse in the snapshot: its calls (from the report) or why it did not run."""
    if not asked:
        return
    if result.get("approximate"):
        result["browse_note"] = ("relay.browse does not run in the Mac render (the person's session is on the phone): "
                                 "use relay_app_browse_debug to run the hidden tab on the phone")
        return
    reports = [result.get("page")] if isinstance(result.get("page"), dict) else list(result.get("widgets") or [])
    reports = [r for r in reports if isinstance(r, dict)]
    if reports and not any("native_wait_ms" in r for r in reports):
        result["browse_note"] = ("this Relay is older: relay.browse did not run in the snapshot (it answered "
                                 "'snapshot'); use relay_app_browse_debug")
        return
    calls = [c for r in reports for c in (r.get("native") or [])]
    if calls:
        result["native_calls"] = calls[-12:]


# MARK: tools


def _context():
    from .apps import _base_and_target
    return _base_and_target()


def _resolve_app(app_arg: str, user: str):
    from .apps import _head_info, _resolve
    app = _resolve(app_arg, user)
    if app is None:
        return None, None, {"ok": False, "error": "app_not_found", "detail": "no app of yours with that id or name; relay_app_list shows them"}
    return app, _head_info(app) or {}, None


def relay_widget_snapshot(args: dict, **kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    args = dict(args or {})
    theme, problem = normalize_theme(args.get("theme"))
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    if args.get("relevance_at") not in (None, "") or args.get("surface") in ("apps", "hub"):
        # The Apps tab or the Hub as the relevance engine composes it at that time (infra/relay-browser/relevance
        # SPEC §8): relay_relevance(action: "snapshot").
        from .relevance import relevance_snapshot
        return relevance_snapshot({"surface": args.get("surface") or ("hub" if args.get("hub") else "apps"),
                                   "at": args.get("relevance_at"), "theme": args.get("theme"), "app": args.get("app")}, **kw)
    post_id = str(args.get("post_id") or "").strip()
    app_arg = str(args.get("app") or "").strip()
    hub_arg = args.get("hub")
    if hub_arg not in (None, "", False):
        if post_id or app_arg:
            return json.dumps({"ok": False, "error": "bad_args", "detail": "give one of app, post_id or hub"})
        return _hub_snapshot("all" if hub_arg is True else str(hub_arg), theme, user, ctx[3], kw.get("task_id"))
    if bool(post_id) == bool(app_arg):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "give app (and optionally widget, size) for an app's widgets, post_id for a chat widget, or hub (a slug or \"all\") for your Hub widgets"})
    if post_id:
        return _chat_widget_snapshot(post_id, theme, args, user, kw.get("task_id"))
    size, problem = normalize_size(args.get("size"))
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    app, head, error = _resolve_app(app_arg, user)
    if error:
        return json.dumps(error)
    chosen, problem = pick_widgets(head.get("widgets") or [], args.get("widget"), size)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args" if args.get("widget") or size else "no_widgets", "app": app["id"], "detail": problem})
    browse, browse_s, problem = browse_args(args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    started = time.monotonic()
    device_args = {"app": app["id"], "theme": theme, "version": app.get("head") or None, **browse}
    if args.get("widget"):
        device_args["widget"] = chosen[0]["id"]
    if size:
        device_args["size"] = size
    face = str(args.get("face") or "").strip()
    if face:
        # One face of the widget (relevance: a rule's id or face): only a device with widget_snapshot_face takes it.
        device_args["face"] = face
    renders = len(chosen) * len(themes_list(theme))
    result, why = _phone("widget_snapshot", device_args, user, kw.get("task_id"), renders=renders, extra_s=browse_s * renders)
    if result is None:
        files, data, problem = _app_material(app)
        if problem:
            return json.dumps({"ok": False, "error": "no_version", "app": app["id"], "detail": problem, "fallback_reason": why})
        job = {"kind": "app_widget", "app": app["id"], "files": files, "data": data, "themes": themes_list(theme), "scale": 2,
               "widgets": [{"id": w["id"], "name": w.get("name") or w["id"], "entry": w.get("entry") or "widget.html",
                            "size": w["size"], "width": TILE_POINTS[w["size"]][0], "height": TILE_POINTS[w["size"]][1],
                            "interactive": bool(w.get("interactive")), "opens": w.get("opens") is not False} for w in chosen]}
        report = run_mac_render(job)
        result = _mac_result(report, why)
        if face:
            result["face_note"] = "the Mac render draws the widget without a face (relay.widget.relevance is not set there)"
        if report.get("ok"):
            result["widgets"] = report.get("items") or []
            _attach_stubbed(result, result["widgets"])
            if any(w.get("renderer") == "telegram" for w in chosen):
                result["note"] = "a renderer: telegram widget is drawn natively on the phone; the Mac shows its web entry"
    result.setdefault("app", app["id"])
    result.setdefault("version", app.get("head"))
    browse_notes(result, bool(browse))
    result["tool_ms"] = int((time.monotonic() - started) * 1000)
    return _format(result, "app")


def _chat_widget_snapshot(post_id: str, theme: str, args: dict, user: str, task_id):
    if not re.fullmatch(r"[A-Za-z0-9]{26}", post_id):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "post_id is the widget's post id (from relay_widget_post)"})
    started = time.monotonic()
    device_args = {"post_id": post_id, "theme": theme}
    if args.get("width"):
        device_args["width"] = args["width"]
    result, why = _phone("chat_widget_snapshot", device_args, user, task_id, renders=len(themes_list(theme)))
    if result is None:
        base, token = _credentials()
        status, post = _request("GET", f"{base}/api/v4/posts/{post_id}", token, None, timeout_s=15)
        prop = (post.get("props") or {}).get("relay_widget") if status == 200 else None
        if not isinstance(prop, dict):
            return json.dumps({"ok": False, "error": "not_widget", "detail": f"cannot read a widget at post {post_id} (HTTP {status})", "fallback_reason": why})
        _, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=15)
        if me.get("id") and post.get("user_id") != me.get("id"):
            return json.dumps({"ok": False, "error": "not_author", "detail": "only your own widgets"})
        job = {"kind": "tg_widget", "themes": themes_list(theme), "scale": 2,
               "tg": {"html": prop.get("html") or "", "public_data": prop.get("public_data"), "chat_data": prop.get("chat_data"),
                      "width": int(args.get("width") or prop.get("width") or CHAT_BUBBLE_WIDTH), "height": prop.get("height") or 0}}
        report = run_mac_render(job)
        result = _mac_result(report, why)
        if report.get("ok"):
            items = report.get("items") or []
            result["widget"] = dict(items[0]) if items else {}
            if len(items) > 1:
                result["widget"]["theme"] = "both"
                result["widget"]["errors"] = sorted({e for i in items for e in i.get("errors") or []})
    result.setdefault("post_id", post_id)
    result["tool_ms"] = int((time.monotonic() - started) * 1000)
    return _format(result, "chat")


def _hub_snapshot(hub_arg: str, theme: str, user: str, channel: str, task_id):
    """Your Hub widgets (one slug, or all) at the Hub's tile sizes: on the phone (hub_snapshot), else on this Mac."""
    from . import hub as hub_mod
    slug = hub_arg.strip().lower()
    every = slug in ("all", "*", "true", "1", "yes")
    if not every and not hub_mod.SLUG_RE.match(slug):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "hub is one of your Hub widgets' slugs, or \"all\""})
    started = time.monotonic()
    base, token = _credentials()
    status, body = _request("GET", f"{base}{PLUGIN_ROOT}/v1/hub?" + urllib.parse.urlencode({"user_id": user, "channel_id": channel}), token, None, 30)
    if status != 200:
        return json.dumps(hub_mod._error(status, body, None if every else slug))
    widgets = [w for w in body.get("widgets") or [] if every or w.get("slug") == slug]
    if not widgets:
        error = "no_hub_widgets" if every else "hub_widget_not_found"
        return json.dumps({"ok": False, "error": error, "detail": "you have no Hub widgets for this person" if every
                           else f"you have no Hub widget {slug} (relay_hub_list shows yours)"})
    device_args = {"theme": theme}
    if not every:
        device_args["slug"] = slug
    result, why = _phone("hub_snapshot", device_args, user, task_id, renders=len(widgets) * len(themes_list(theme)),
                         older="0.13.0")
    if result is None:
        items = []
        for w in widgets:
            html, problem = hub_mod.fetch_html(base, token, w.get("bot") or "", w["slug"], user)
            if problem:
                return json.dumps({"ok": False, "error": "no_html", "detail": problem, "fallback_reason": why})
            size = w.get("size") if w.get("size") in hub_mod.TILE_POINTS else "s"
            data = w.get("data")
            items.append({"id": w["slug"], "title": w.get("title") or w["slug"], "size": size,
                          "width": hub_mod.TILE_POINTS[size][0], "height": hub_mod.TILE_POINTS[size][1], "html": html,
                          "public_data": None if data is None else hub_mod.compact(data)})
        report = run_mac_render({"kind": "hub", "themes": themes_list(theme), "scale": 2, "hub": items})
        result = _mac_result(report, why)
        if report.get("ok"):
            result["widgets"] = report.get("items") or []
            if any(not w.get("template") for w in widgets):
                result["note"] = "Android shows a raw-html Hub widget as its title only; templates are drawn natively there"
    result.setdefault("hub", "all" if every else slug)
    result["tool_ms"] = int((time.monotonic() - started) * 1000)
    return _format(result, "hub")


def relay_app_snapshot(args: dict, **kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    args = dict(args or {})
    theme, problem = normalize_theme(args.get("theme") or "light")
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    app, head, error = _resolve_app(str(args.get("app") or ""), user)
    if error:
        return json.dumps(error)
    if head.get("page") is False:
        return json.dumps({"ok": False, "error": "no_page", "app": app["id"], "detail": f"{app['id']} is a widget-only app: relay_widget_snapshot shows its widgets"})
    path = str(args.get("path") or "/").strip() or "/"
    if not path.startswith("/"):
        path = "/" + path
    full = bool(args.get("full"))
    browse, browse_s, problem = browse_args(args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    started = time.monotonic()
    device_args = {"app": app["id"], "theme": theme, "path": path, "full": full or None, "version": app.get("head") or None, **browse}
    result, why = _phone("app_snapshot", device_args, user, kw.get("task_id"), renders=2 * len(themes_list(theme)),
                         extra_s=browse_s * len(themes_list(theme)))
    if result is None:
        files, data, problem = _app_material(app)
        if problem:
            return json.dumps({"ok": False, "error": "no_version", "app": app["id"], "detail": problem, "fallback_reason": why})
        job = {"kind": "app_page", "app": app["id"], "files": files, "data": data, "themes": themes_list(theme), "scale": 1.5,
               "page": {"path": path, "width": PHONE_POINTS[0], "height": PHONE_POINTS[1], "full": full}}
        report = run_mac_render(job)
        result = _mac_result(report, why)
        if report.get("ok"):
            items = report.get("items") or []
            result["page"] = dict(items[0]) if items else {}
            if len(items) > 1:
                result["page"]["errors"] = sorted({e for i in items for e in i.get("errors") or []})
            _attach_stubbed(result, items)
    result.setdefault("app", app["id"])
    result.setdefault("version", app.get("head"))
    browse_notes(result, bool(browse))
    result["tool_ms"] = int((time.monotonic() - started) * 1000)
    return _format(result, "app")


_THEME = {"type": "string", "enum": list(THEMES), "description": "light, dark, or both side by side"}

SCHEMAS = {
    "relay_widget_snapshot": _schema(
        "relay_widget_snapshot",
        "See a widget as the person sees it, without showing anything on their phone: an app's widget(s) at their real "
        "tile size (app, optional widget and size), a Telegram-format chat widget you posted (post_id), or your Hub "
        "widgets (hub: a slug or \"all\", at the Hub's 171×96 / 362×96 tiles), rendered offscreen on the person's "
        "phone, light and dark. Returns the picture plus each widget's report (ready, errors, "
        "console, overflow, background, timings). Use it after every relay_app_push that touches a widget and after "
        "relay_widget_post, and iterate from the picture; never open the app or a page on the person's phone to look. "
        + SNAPSHOT_GUIDANCE,
        {"app": {"type": "string", "description": "The app's id (or name), for its widgets"},
         "widget": {"type": "string", "description": "One widget's id (default: every widget of the app)"},
         "size": {"type": "string", "enum": list(SIZES), "description": "Render at this size (default: the size it has on the person's tab, else its default)"},
         "theme": dict(_THEME, description="light, dark, or both side by side (default both)"),
         "post_id": {"type": "string", "description": "A chat widget's post id (from relay_widget_post), instead of app"},
         "hub": {"type": "string", "description": "Your Hub widget's slug, or \"all\" for all of yours (instead of app or post_id)"},
         "width": {"type": "integer", "description": "Chat widgets only: the bubble width in px (default the phone's)"},
         "face": {"type": "string", "description": "App widgets: draw the widget in this relevance face (a rule's id or face from relevance.json), e.g. \"ordering\", to check each state's look"},
         "relevance_at": {"type": ["string", "number"], "description": "Instead of a widget: the whole Apps tab (surface apps) or Hub (surface hub) as the relevance engine composes it at that time (\"+2d\", ISO, ms); your tiles drawn, others grey. Same as relay_relevance(action: snapshot)"},
         "surface": {"type": "string", "enum": ["apps", "hub"], "description": "With relevance_at: which surface"},
         "browse": {"type": "boolean", "description": "Let the page's relay.browse (hidden tab) run in the snapshot, on the phone, in the person's session, never shown to them (interactive: false); the snapshot waits for its relay.fetch / relay.browse calls and lists them in native_calls. Default false: relay.browse answers 'snapshot' there"},
         "browse_wait_ms": {"type": "integer", "description": "With browse: how long to wait for those calls per render (default 25000, at most 60000)"}}),
    "relay_app_snapshot": _schema(
        "relay_app_snapshot",
        "See your app's page as it loads on the person's phone, without opening it there: a fresh offscreen page at the "
        "phone's size (their open app, if any, is left alone). Returns the picture, the page's visible text, title, "
        "load time, console and errors. Use it to check a page after relay_app_push instead of relay_app_open + "
        "client_browser_screenshot. " + SNAPSHOT_GUIDANCE,
        {"app": {"type": "string", "description": "The app's id (or name)"},
         "path": {"type": "string", "description": "The route to load, e.g. /#settings (default /)"},
         "theme": dict(_THEME, description="light (default), dark, or both side by side"),
         "full": {"type": "boolean", "description": "The whole scrolling page instead of the first screen (capped)"},
         "browse": {"type": "boolean", "description": "Let the page's relay.browse (hidden tab) run in the snapshot, on the phone, in the person's session, never shown to them (interactive: false); the snapshot waits for its relay.fetch / relay.browse calls and lists them in native_calls. Default false: relay.browse answers 'snapshot' there"},
         "browse_wait_ms": {"type": "integer", "description": "With browse: how long to wait for those calls per render (default 25000, at most 60000)"}},
        ["app"]),
}

TOOLS = (
    ("relay_widget_snapshot", relay_widget_snapshot, "🖼️"),
    ("relay_app_snapshot", relay_app_snapshot, "📷"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
