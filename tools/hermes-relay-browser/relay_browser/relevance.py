"""relay_relevance — when each of your widgets shows on the person's devices, and how high it ranks (the relevance
engine: infra/relay-browser/relevance/SPEC.md, design ~/prototypes/relay-relevance/design.md §6; server plugin 0.13.1).

A spec is rules in JSON with Relex conditions (``relay_browser/relex``), written by the bot in the app folder's
``relevance.json`` (``{"widgets": {"<widget>": spec}, "icon": spec?}``), or on a Hub widget (``relay_hub_post``'s
``relevance``), or as the bot's Hub scenes. Hermes checks and compiles it; ``relay_app_push`` uploads the compiled
``relevance.lock.json`` beside it (``prepare_push``); every device evaluates it locally.

Actions: check, set, get, explain, simulate, event, state, clear. ``check``, ``simulate`` and ``explain`` need no
device: they run the Python reference on the app folder and the inputs the server keeps.
"""

from __future__ import annotations

import base64
import json
import re
import time
import urllib.parse

from . import PLUGIN_ROOT, _credentials, _request, _schema, _target
from .relex import build_lock, compile_scenes, compile_spec, evaluate, spec_hash
from .relex.evaluator import D, Zone, jsonable
from .relex.simulator import fmt_time, parse_at, render, simulate

TOOLSET = "relay_apps"
MAX_SET_FAILURES = 3

GUIDANCE = (
    "Relevance (relay_relevance): a widget that is useful only some of the time gets rules saying when it shows and "
    "how high it ranks; every device evaluates them itself, offline too. Write them in the app folder's relevance.json "
    "({\"widgets\": {\"<widget id>\": spec}}; a spec is {\"rules\": [{id, when, do: show|hide, priority, size, reason}], "
    "\"otherwise\": {...}} or a recipe), or call relay_relevance(action: set). The loop: check until clean (its "
    "messages say how to fix), simulate with expect until the timeline does what the person asked, push "
    "(relay_app_push compiles it), then get shows each device's live verdict and what the person pinned, snoozed or "
    "asked to see less of: a pin or \"show less\" is feedback to act on. Hide with a reason that says when it comes "
    "back. 50 is normal, 70+ promoted, 90+ only for something that needs the person now. \"Bring it up\", \"put it on "
    "top\", \"make it prominent\" are priority: keep the widget shown the rest of the time unless the person says to "
    "hide it. When you simulate a situation the person describes, give the events and data that already existed (times "
    "before the start: \"-1d\") as well as what happens next. A widget with no spec is always shown. Reference: "
    "skills/relay/references/relevance.md.")

_EVENT_CALL = re.compile(r"relay\.event\(\s*['\"]([A-Za-z0-9_.:-]{1,64})['\"]")
_WIDGET_DONE = re.compile(r"relay\.widget\.done\(")
_TASK_NAME = re.compile(r"relay\.agent\.task\(\s*\{[^)]{0,800}?\bname\s*:\s*['\"]([A-Za-z0-9_.:-]{1,64})['\"]", re.S)
_TASK_INTO = re.compile(r"relay\.agent\.task\(\s*\{[^)]{0,800}?\binto\s*:\s*['\"]([A-Za-z0-9_.-]{1,64})['\"]", re.S)
_SET_FAILURES: dict = {}


# ---------- the app folder ----------

def _decode(files: dict, path: str) -> bytes | None:
    raw = files.get(path)
    if raw is None:
        return None
    try:
        return base64.b64decode(raw)
    except ValueError:
        return None


def known_from_files(files: dict, data: dict | None = None) -> dict:
    """What the checker can check names against, from the pushed files (base64): the widgets relay.json declares,
    the events the code emits (relay.event("…")), the tasks it starts (relay.agent.task({name: "…"})), and the app's
    data (a sample)."""
    widgets = None
    manifest = _decode(files, "relay.json")
    if manifest is not None:
        try:
            m = json.loads(manifest)
            widgets = [w.get("id") for w in m.get("widgets") or [] if isinstance(w, dict) and w.get("id")]
        except ValueError:
            widgets = None
    events, tasks, into = set(), set(), set()
    for path in files:
        if not path.endswith((".js", ".mjs", ".html", ".htm")):
            continue
        text = (_decode(files, path) or b"").decode("utf-8", "replace")
        events.update(_EVENT_CALL.findall(text))
        tasks.update(_TASK_NAME.findall(text))
        into.update(_TASK_INTO.findall(text))
        if _WIDGET_DONE.search(text):
            for w in widgets or []:
                events.add(w + ".done")
    sample = dict(data or {})
    for key in into:
        sample.setdefault(key, {})
    return {"widgets": widgets, "events": sorted(events), "tasks": sorted(tasks), "data": sample if (data is not None or into) else None}


def prepare_push(files: dict, data: dict | None = None) -> tuple[dict | None, dict | None]:
    """relay_app_push's hook: with relevance.json in the files, compile it and add relevance.lock.json (refused on
    errors); without it, drop a stale lock. Returns (info for the push result | None, a refusal | None)."""
    raw = _decode(files, "relevance.json")
    if raw is None:
        files.pop("relevance.lock.json", None)
        return None, None
    res = build_lock(raw, known_from_files(files, data))
    errors = [d for d in res["diagnostics"] if d["level"] == "error"]
    warnings = [d for d in res["diagnostics"] if d["level"] == "warning"]
    if errors:
        return None, {"ok": False, "error": "bad_relevance", "detail": "relevance.json has errors; nothing was pushed",
                      "diagnostics": errors + warnings,
                      "guidance": "Fix relevance.json as each message says (relay_relevance(action: check) shows them), then push again."}
    lock = json.dumps(res["lock"], ensure_ascii=False, separators=(",", ":")).encode()
    files["relevance.lock.json"] = base64.b64encode(lock).decode()
    info = {"widgets": sorted(res["lock"]["widgets"]), "icon": "icon" in res["lock"]}
    if warnings:
        info["warnings"] = warnings
    return info, None


# ---------- the plugin ----------

def _ctx():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _get(base, token, path):
    status, body = _request("GET", f"{base}{PLUGIN_ROOT}{path}", token, None, 30)
    return (body if status == 200 and isinstance(body, dict) else None), status


def _app_inputs(ctx, app_id: str) -> dict:
    """The app's synced inputs as the server keeps them: data (and each key's time), state, the event log."""
    base, token, _, _ = ctx
    out = {"data": {}, "dataUpdated": {}, "state": {}, "events": [], "notes": []}
    data, status = _get(base, token, f"/v1/apps/{app_id}/data")
    if data:
        for key, item in (data.get("items") or {}).items():
            out["data"][key] = item.get("value")
            out["dataUpdated"][key] = item.get("updated_at")
    elif status:
        out["notes"].append("the app's data could not be read (HTTP %s)" % status)
    state, status = _get(base, token, f"/v1/apps/{app_id}/state")
    if state:
        out["state"] = {k: v.get("value") for k, v in (state.get("items") or {}).items() if v.get("value") is not None}
    elif status == 404:
        out["notes"].append("the server's Relay plugin is older than 0.13.1: no synced state or event log")
    events, _ = _get(base, token, f"/v1/apps/{app_id}/events")
    if events:
        out["events"] = [{k: e[k] for k in ("id", "t", "type", "widget", "props") if e.get(k) is not None} for e in events.get("events") or []]
    return out


def _devices(ctx) -> list:
    base, token, user, _ = ctx
    rel, _ = _get(base, token, f"/v1/relevance?user_id={urllib.parse.quote(user)}")
    return (rel or {}).get("devices") or []


def _device_ctx(ctx, wanted: str | None) -> dict:
    """{device, tz} for an evaluation: the named device (id, name or form) among the person's reporting devices,
    else the most recent; with none, a phone in the server's zone guess (UTC+3 if nothing else)."""
    for d in _devices(ctx) if ctx else []:
        info = d.get("device") if isinstance(d.get("device"), dict) else dict(d, id=d.get("device"))
        if not wanted or wanted in (info.get("id"), info.get("name"), info.get("form")):
            out = {"device": {k: info.get(k) for k in ("form", "platform", "id") if info.get(k)}}
            if info.get("tz"):
                out["tz"] = info["tz"]
            out["device_name"] = info.get("name") or info.get("id")
            return out
    form = wanted if wanted in ("phone", "tablet") else "phone"
    return {"device": {"form": form, "platform": "ios"}, "tz": "Europe/Moscow", "device_name": None}


# ---------- resolving a target ----------

def _apps():
    from . import apps
    return apps


def _folder_snapshot(app: str, task_id=None, folder=None):
    """(app record or None, folder, files) for an app id or slug (folder: the app's folder when it is not the
    workspace's <app>)."""
    from . import app_workspace
    apps = _apps()
    user, _, _ = _target()
    record = apps._resolve(app, user) if user else None
    if folder:
        folder = apps._folder(app, folder)
    else:
        folder = apps._app_folder(record, task_id) if record else apps._folder(app, None)
    snap = app_workspace.execute("read", str(folder), task_id=task_id)
    if snap.get("error"):
        return record, folder, None, snap["error"]
    return record, snap.get("folder", str(folder)), snap.get("files") or {}, None


def _source(files: dict) -> dict:
    raw = _decode(files, "relevance.json")
    if raw is None:
        return {"widgets": {}}
    try:
        src = json.loads(raw)
    except ValueError:
        return {"widgets": {}, "_invalid": True}
    return src if isinstance(src, dict) else {"widgets": {}, "_invalid": True}


def _parse_target(args) -> tuple[str | None, str | None, str | None]:
    """(kind, app or slug, widget): kind is widget | icon | hub | hub_widget."""
    target = str(args.get("target") or "").strip()
    if target == "hub":
        return "hub", None, None
    if target.startswith("hub:"):
        return "hub_widget", target[4:], None
    if target.startswith("widget:") and "/" in target:
        app, _, widget = target[7:].partition("/")
        return "widget", app, widget
    if target.startswith("app:"):
        return "icon", target[4:], None
    app = str(args.get("app") or "").strip() or None
    widget = str(args.get("widget") or "").strip() or None
    if app and widget:
        return ("icon" if widget == "icon" else "widget"), app, None if widget == "icon" else widget
    if app and args.get("icon"):
        return "icon", app, None
    return None, app, widget


def _spec_arg(args):
    spec = args.get("spec")
    if isinstance(spec, str):
        try:
            spec = json.loads(spec)
        except ValueError:
            return None, "spec is a JSON object"
    if spec is None and args.get("recipe"):
        spec = dict(args.get("params") or {}, recipe=args["recipe"])
    return spec, None


def _summary(compiled) -> dict:
    if not compiled:
        return {}
    return {"rules": [r.get("id") for r in compiled.get("rules") or []], "hash": spec_hash(compiled)}


def _diag_text(diags):
    return ["%s %s: %s" % (d["level"], d["where"], d["msg"]) for d in diags]


# ---------- actions ----------

def _check(args, ctx, task_id):
    kind, app, _ = _parse_target(args)
    if kind == "hub":
        res = compile_scenes(args.get("scenes"), None)
        return {"ok": res["ok"], "diagnostics": _diag_text(res["diagnostics"]),
                "scenes": [s.get("id") for s in (res["compiled"] or {}).get("scenes", [])]}
    if kind == "hub_widget" or ((args.get("spec") is not None or args.get("recipe")) and not app):
        spec, problem = _spec_arg(args)
        if problem or spec is None:
            return {"ok": False, "error": "bad_args", "detail": problem or "give app (checks its relevance.json), or spec / recipe"}
        res = compile_spec(spec, None)
        out = {"ok": res["ok"], "diagnostics": _diag_text(res["diagnostics"]), "compiled": _summary(res["compiled"])}
        if res.get("expanded"):
            out["expanded"] = res["expanded"]
        return out
    if not app:
        return {"ok": False, "error": "bad_args", "detail": "app is required (or spec to check a spec on its own)"}
    record, folder, files, problem = _folder_snapshot(app, task_id, args.get("dir"))
    if problem:
        return {"ok": False, "error": "bad_folder", "detail": problem}
    raw = _decode(files, "relevance.json")
    if raw is None:
        return {"ok": True, "folder": str(folder), "note": "no relevance.json: every widget of this app is always shown",
                "known": known_from_files(files)}
    data = _app_inputs(ctx, record["id"])["data"] if (ctx and record) else None
    known = known_from_files(files, data)
    res = build_lock(raw, known)
    out = {"ok": res["ok"], "folder": str(folder), "diagnostics": _diag_text(res["diagnostics"]),
           "known": {k: known[k] for k in ("widgets", "events", "tasks")}}
    if res["lock"]:
        out["targets"] = {w: _summary(t["spec"]) for w, t in res["lock"]["widgets"].items()}
        if "icon" in res["lock"]:
            out["targets"]["icon"] = _summary(res["lock"]["icon"]["spec"])
        # A quick week from now on the current inputs: the lints a run finds.
        lints = {}
        inputs = _app_inputs(ctx, record["id"]) if (ctx and record) else {"data": {}, "dataUpdated": {}, "state": {}, "events": []}
        now = int(time.time() * 1000)
        for wid, t in res["lock"]["widgets"].items():
            base = {"tz": "Europe/Moscow", "surface": "apps", "device": {"form": "phone"}, "app": record["id"] if record else app,
                    "widget": wid, "data": inputs["data"], "dataUpdated": inputs["dataUpdated"], "state": inputs["state"], "events": inputs["events"]}
            sim = simulate(t["spec"], base, {"from": now, "to": now + 7 * D})
            found = [x for x in sim["lints"] if "never matched" not in x]
            if found:
                lints[wid] = found
        if lints:
            out["week_lints"] = lints
    expanded = {w: s for w, s in (res.get("source") or {}).get("widgets", {}).items() if isinstance(s, dict) and s.get("recipe")}
    if expanded:
        out["recipes"] = {w: compile_spec(s, None).get("expanded") for w, s in expanded.items()}
        out["note"] = "recipes expand into these rules; to change one, write the rules into relevance.json instead of the recipe"
    if not res["ok"]:
        out["guidance"] = "Fix each error as its message says and check again; nothing was sent."
    return out


def _is_compiled(spec: dict) -> bool:
    """A spec already in compiled form (IR): v 1, "lets" (never the source's "let"), no recipe, and every expression a
    literal or an IR node, every reason a list of parts. Anything else is source and is compiled."""
    if type(spec.get("v")) is not int or spec.get("v") != 1 or "let" in spec or "recipe" in spec or not isinstance(spec.get("lets"), dict):
        return False
    if not isinstance(spec.get("rules"), list) or not isinstance(spec.get("otherwise"), dict):
        return False
    if any(isinstance(x, str) for x in spec["lets"].values()):
        return False
    for r in spec["rules"] + [spec["otherwise"]]:
        if not isinstance(r, dict) or isinstance(r.get("when"), str) or isinstance(r.get("priority"), str):
            return False
        if r.get("reason") is not None and not isinstance(r.get("reason"), list):
            return False
    return True


def compile_for_hub(spec: dict):
    """A Hub widget's relevance: a source spec (or a recipe) compiled, or an already compiled spec checked (the
    server validates its IR)."""
    if _is_compiled(spec):
        return spec, None
    res = compile_spec(spec, None)
    errors = [d for d in res["diagnostics"] if d["level"] == "error"]
    if errors:
        return None, "relevance: " + " | ".join(_diag_text(errors))
    return res["compiled"], None


def _set(args, ctx, task_id):
    base, token, user, channel = ctx
    kind, app, widget = _parse_target(args)
    if kind == "hub":
        hub, _ = _get(base, token, f"/v1/hub?user_id={urllib.parse.quote(user)}&channel_id={urllib.parse.quote(channel)}")
        slugs = [w.get("slug") for w in (hub or {}).get("widgets") or []]
        res = compile_scenes(args.get("scenes"), {"widgets": slugs})
        if not res["ok"]:
            return _set_failed(("hub",), {"ok": False, "error": "bad_relevance", "diagnostics": _diag_text(res["diagnostics"])})
        warn = [d for d in res["diagnostics"] if d["level"] == "warning"]
        if warn and not args.get("accept_warnings"):
            return _set_failed(("hub",), {"ok": False, "error": "warnings", "diagnostics": _diag_text(warn),
                                          "detail": "fix them, or pass accept_warnings with a reason"})
        status, body = _request("PUT", f"{base}{PLUGIN_ROOT}/v1/hub/scenes", token, {"user_id": user, "channel_id": channel, "scenes": res["compiled"]}, 30)
        if status != 200:
            return _http_error(status, body)
        _SET_FAILURES.pop(("hub",), None)
        return {"ok": True, "target": "hub", "scenes": [s["id"] for s in res["compiled"]["scenes"]], "muted": body.get("muted")}
    spec, problem = _spec_arg(args)
    if problem or spec is None:
        return {"ok": False, "error": "bad_args", "detail": problem or "spec (rules) or recipe (+ params) is required"}
    if kind == "hub_widget":
        compiled, problem = compile_for_hub(spec)
        if problem:
            return _set_failed(("hub", app), {"ok": False, "error": "bad_relevance", "detail": problem})
        status, body = _request("PATCH", f"{base}{PLUGIN_ROOT}/v1/hub/widgets/{app}", token,
                                {"user_id": user, "channel_id": channel, "relevance": compiled}, 30)
        if status != 200:
            return _http_error(status, body)
        _SET_FAILURES.pop(("hub", app), None)
        return {"ok": True, "target": "hub:" + app, "compiled": _summary(compiled)}
    if kind not in ("widget", "icon") or not app:
        return {"ok": False, "error": "bad_args", "detail": "name the target: app + widget, app + icon: true, target: \"widget:<app>/<widget>\", \"hub:<slug>\" or \"hub\""}
    record, folder, files, problem = _folder_snapshot(app, task_id, args.get("dir"))
    if problem:
        return {"ok": False, "error": "bad_folder", "detail": problem}
    data = _app_inputs(ctx, record["id"])["data"] if record else None
    known = known_from_files(files, data)
    if kind == "widget" and known["widgets"] is not None and widget not in known["widgets"]:
        return {"ok": False, "error": "unknown_widget", "detail": "relay.json declares no widget %r (it has %s)" % (widget, ", ".join(known["widgets"]) or "none")}
    res = compile_spec(spec, known)
    errors = [d for d in res["diagnostics"] if d["level"] == "error"]
    warnings = [d for d in res["diagnostics"] if d["level"] == "warning"]
    key = (app, widget or "icon")
    if errors:
        return _set_failed(key, {"ok": False, "error": "bad_relevance", "diagnostics": _diag_text(errors + warnings)})
    if warnings and not str(args.get("accept_warnings") or "").strip():
        return _set_failed(key, {"ok": False, "error": "warnings", "diagnostics": _diag_text(warnings),
                                 "detail": "fix them, or pass accept_warnings: \"<why they do not apply>\""})
    source = _source(files)
    if source.get("_invalid"):
        return {"ok": False, "error": "bad_folder", "detail": "relevance.json in the folder is not valid JSON; fix or delete it first"}
    source.setdefault("widgets", {})
    if kind == "icon":
        source["icon"] = spec
    else:
        source["widgets"][widget] = spec
    text = json.dumps(source, ensure_ascii=False, indent=2) + "\n"
    from . import app_workspace
    written = app_workspace.execute("write", str(folder), task_id=task_id, files={"relevance.json": base64.b64encode(text.encode()).decode()})
    if written.get("error"):
        return {"ok": False, "error": "bad_folder", "detail": written["error"]}
    _SET_FAILURES.pop(key, None)
    out = {"ok": True, "target": "widget:%s/%s" % (app, widget) if kind == "widget" else "app:" + app,
           "compiled": _summary(res["compiled"]), "written": str(folder) + "/relevance.json"}
    if res.get("expanded"):
        out["expanded"] = res["expanded"]
    if args.get("push", True) is not False:
        pushed = _apps().relay_app_push({"app": record["id"] if record else app, "message": args.get("message") or "relevance: %s" % (widget or "icon")}, task_id=task_id)
        try:
            pushed = json.loads(pushed) if isinstance(pushed, str) else json.loads(pushed.get("text_summary", "{}"))
        except (ValueError, AttributeError):
            pushed = {"ok": False, "detail": str(pushed)[:300]}
        out["push"] = {k: pushed.get(k) for k in ("ok", "version", "error", "detail", "diagnostics", "relevance") if pushed.get(k) is not None}
    else:
        out["note"] = "written, not pushed: relay_app_push sends it"
    return out


def _set_failed(key, out):
    n = _SET_FAILURES.get(key, 0) + 1
    _SET_FAILURES[key] = n
    if n >= MAX_SET_FAILURES:
        out["guidance"] = ("Three attempts in a row did not pass. Stop and ask the person what they want this widget to "
                           "do, or leave it without a spec (always shown).")
    return out


def _http_error(status, body):
    body = body if isinstance(body, dict) else {}
    if status == 404 and body.get("detail") in (None, "", "unknown route"):
        return {"ok": False, "error": "not_supported", "detail": "the server's Relay plugin is older than 0.13.1 (no relevance)"}
    return {"ok": False, "status": status, "error": body.get("error") or "http_%s" % status, "detail": body.get("detail", "")}


def _get_action(args, ctx, task_id):
    base, token, user, _ = ctx
    body, status = _get(base, token, f"/v1/relevance?user_id={urllib.parse.quote(user)}")
    if body is None:
        return _http_error(status, {})
    app = str(args.get("app") or "").strip()
    targets = body.get("targets") or []
    if app:
        record = _apps()._resolve(app, user)
        app_id = record["id"] if record else app
        targets = [t for t in targets if t["target"] in ("app:" + app_id,) or t["target"].startswith("widget:%s/" % app_id)]
    zone = Zone({"tz": "Europe/Moscow"})
    for t in targets:
        for d in t.get("devices") or []:
            if d.get("until"):
                d["until_local"] = fmt_time(d["until"], zone)
        hidden = [d for d in t.get("devices") or [] if d.get("show") is False]
        if hidden:
            t["hidden_for_now_on"] = [d.get("name") or d.get("device") for d in hidden]
    out = {"ok": True, "targets": targets, "devices": body.get("devices") or []}
    if not targets:
        out["note"] = "no device has reported a verdict for your widgets yet (or none has a spec)"
    hints = []
    for t in targets:
        if any(d.get("pinned") for d in t.get("devices") or []):
            hints.append("%s is pinned on a device: the person wants it there; do not hide it with rules" % t["target"])
        if (t.get("person") or {}).get("show_less"):
            hints.append("%s: the person asked to see it less (level %s): lower its priority or show it less often" % (t["target"], t["person"]["show_less"]))
        if any(d.get("flapping") for d in t.get("devices") or []):
            hints.append("%s flaps (more than 6 show/hide flips a day): add a margin between the show and hide conditions" % t["target"])
    if hints:
        out["feedback"] = hints
    return out


def _resolve_spec(args, ctx, task_id):
    """(compiled spec, base ctx for evaluation, label) for explain / simulate; or (None, None, error dict)."""
    kind, app, widget = _parse_target(args)
    empty = bool(args.get("empty"))
    devctx = _device_ctx(ctx, args.get("device")) if (ctx and not empty) else _device_ctx(None, args.get("device"))
    base = {"surface": args.get("surface") or "apps", "device": devctx["device"], "data": {}, "dataUpdated": {}, "state": {}, "events": []}
    if devctx.get("tz"):
        base["tz"] = devctx["tz"]
    if args.get("tz"):
        base["tz"] = args["tz"]
    spec_arg, problem = _spec_arg(args)
    if problem:
        return None, None, {"ok": False, "error": "bad_args", "detail": problem}
    if kind == "hub_widget" and spec_arg is None:
        if not ctx:
            return None, None, {"ok": False, "error": "no_client", "detail": "a Hub widget's spec is read from the server"}
        b, token, user, channel = ctx
        hub, _ = _get(b, token, f"/v1/hub?user_id={urllib.parse.quote(user)}&channel_id={urllib.parse.quote(channel)}")
        w = next((w for w in (hub or {}).get("widgets") or [] if w.get("slug") == app), None)
        if not w or not w.get("relevance"):
            return None, None, {"ok": False, "error": "no_spec", "detail": "your Hub widget %r has no relevance spec" % app}
        base["surface"] = "hub"
        if not empty:
            data = w.get("data") if isinstance(w.get("data"), dict) else {}
            base["data"] = data
            base["dataUpdated"] = {k: w.get("updated_at") for k in data}
        return w["relevance"], base, "hub:" + app
    if spec_arg is not None:
        res = compile_spec(spec_arg, None)
        if not res["ok"]:
            return None, None, {"ok": False, "error": "bad_relevance", "diagnostics": _diag_text(res["diagnostics"])}
        compiled = res["compiled"]
        label = "spec"
    else:
        if kind not in ("widget", "icon") or not app:
            return None, None, {"ok": False, "error": "bad_args", "detail": "name the target (app + widget, \"widget:<app>/<widget>\", \"hub:<slug>\") or give spec"}
        record, folder, files, problem = _folder_snapshot(app, task_id, args.get("dir"))
        if problem:
            return None, None, {"ok": False, "error": "bad_folder", "detail": problem}
        raw = _decode(files, "relevance.json")
        if raw is None:
            return None, None, {"ok": False, "error": "no_spec", "detail": "the app has no relevance.json: every widget is always shown"}
        res = build_lock(raw, None)
        if not res["ok"]:
            return None, None, {"ok": False, "error": "bad_relevance", "diagnostics": _diag_text(res["diagnostics"])}
        entry = res["lock"].get("icon") if kind == "icon" else res["lock"]["widgets"].get(widget)
        if entry is None:
            return None, None, {"ok": False, "error": "no_spec", "detail": "relevance.json has no spec for %s" % (widget or "the icon")}
        compiled = entry["spec"]
        label = "widget:%s/%s" % (app, widget) if kind == "widget" else "app:" + app
        app_id = record["id"] if record else app
        base["app"] = app_id
        if widget:
            base["widget"] = widget
        if ctx and record and not empty:
            inputs = _app_inputs(ctx, app_id)
            base.update({k: inputs[k] for k in ("data", "dataUpdated", "state", "events")})
            if inputs["notes"]:
                base["_notes"] = inputs["notes"]
    return compiled, base, label


def _bot_target(args, ctx):
    """The target as the plugin takes it from the bot (widget:<app id>/<widget>, app:<app id>, hub:<slug>) and the app id."""
    kind, app, widget = _parse_target(args)
    if kind == "hub_widget":
        return "hub:" + app, None
    if kind in ("widget", "icon") and app:
        user = ctx[2] if ctx else ""
        record = _apps()._resolve(app, user) if user else None
        app_id = record["id"] if record else app
        return ("widget:%s/%s" % (app_id, widget) if kind == "widget" else "app:" + app_id), app_id
    return None, None


def _with_arg(args, app_id, start, zone):
    """SPEC §8 `with` from the tool's arguments: `with` as given (times turned into ms), or events / data / state in
    simulate's form (\"+10m\" times) for the target's app."""
    raw = args.get("with")
    out = {}
    if isinstance(raw, dict):
        for key in ("events", "data", "state"):
            items = []
            for x in raw.get(key) or []:
                if isinstance(x, dict):
                    y = dict(x)
                    if y.get("at") is not None:
                        y["at"] = parse_at(y["at"], start, zone)
                    if app_id and not y.get("app") and not y.get("hub"):
                        y["app"] = app_id
                    items.append(y)
            if items:
                out[key] = items
        return out or None
    for key in ("events", "data", "state"):
        items = []
        for x in args.get(key) or []:
            if not isinstance(x, dict):
                continue
            y = {k: v for k, v in x.items() if k != "at"}
            if x.get("at") is not None:
                y["at"] = parse_at(x["at"], start, zone)
            if key == "events" and isinstance(y.get("props"), dict):
                y["props"] = _relative_values(y["props"], start, zone)
            if key == "data" and "value" in y:
                y["value"] = _relative_values(y["value"], start, zone)
            if app_id and not y.get("app") and not y.get("hub"):
                y["app"] = app_id
            items.append(y)
        if items:
            out[key] = items
    return out or None


def _device_explain(args, ctx, task_id):
    """(result, None) from the person's device, or (None, why) to compute it here."""
    from . import snapshots
    target, app_id = _bot_target(args, ctx)
    if not target:
        return None, "no target the device can explain"
    zone = Zone({"tz": "Europe/Moscow"})
    now = int(time.time() * 1000)
    at = parse_at(args.get("at"), now, zone) if args.get("at") is not None else None
    dev = {"target": target}
    if at is not None:
        dev["at"] = at
    if args.get("surface") in ("apps", "hub"):
        dev["surface"] = args["surface"]
    with_ = _with_arg(args, app_id, at or now, zone)
    if with_:
        dev["with"] = with_
    return snapshots._phone("relevance_explain", dev, ctx[2], task_id, renders=1, older="0.13.1")


def _explain(args, ctx, task_id):
    if args.get("device") is True and ctx:
        result, why = _device_explain(args, ctx, task_id)
        if result is not None:
            if result.get("ok"):
                result["computed"] = "on the person's device (%s), with its pins and everything it has synced" % ((result.get("device") or {}).get("name") or "?")
            return result
        args = dict(args, device=None)
        out = _explain_local(args, ctx, task_id)
        if isinstance(out, dict):
            out["device_fallback"] = why
        return out
    return _explain_local(dict(args, device=None) if args.get("device") is True else args, ctx, task_id)


def _values(compiled, ctx, zone) -> dict:
    """What the rules see at that instant: each let's value and each stock's level, pace and run-out (so a bot does not
    have to print values into a reason to find out)."""
    from .relex.evaluator import evaluate_expr
    out = {}
    lets = {}
    for name in (compiled.get("lets") or {}):
        r = evaluate_expr(["var", name], ctx, compiled)
        lets[name] = r.get("value") if "error" not in r else {"error": r["error"]}
    if lets:
        out["lets"] = _readable(lets, zone)
    stocks = {}
    for name in (compiled.get("track") or {}):
        level = evaluate_expr(["stock", name], ctx, compiled).get("value")
        rate = evaluate_expr(["rate", name], ctx, compiled).get("value")
        runout = evaluate_expr(["runout_at", name], ctx, compiled).get("value")
        stocks[name] = {"level": round(level, 1) if isinstance(level, (int, float)) else level,
                        "per_day": round(rate, 2) if isinstance(rate, (int, float)) else rate,
                        "runs_out": fmt_time(int(runout), zone) if isinstance(runout, (int, float)) else None}
    if stocks:
        out["stocks"] = stocks
    return out


def _readable(v, zone):
    """Instants (ms since 1970 in this decade) as local times, durations left as ms."""
    if isinstance(v, (int, float)) and not isinstance(v, bool) and 1.5e12 < v < 2.2e12:
        return fmt_time(int(v), zone)
    if isinstance(v, float):
        return round(v, 3)
    if isinstance(v, dict):
        return {k: _readable(x, zone) for k, x in v.items()}
    if isinstance(v, list):
        return [_readable(x, zone) for x in v[:20]]
    return v


def _explain_local(args, ctx, task_id):
    compiled, base, label = _resolve_spec(args, ctx, task_id)
    if compiled is None:
        return label
    now = int(time.time() * 1000)
    at = parse_at(args.get("at"), now, Zone(base)) if args.get("at") is not None else now
    if at is None:
        return {"ok": False, "error": "bad_args", "detail": "at is \"+2d\", an ISO time or ms"}
    notes = base.pop("_notes", None)
    ctx_ = dict(base, now=at)
    v = evaluate(compiled, ctx_, {"trace": True})
    zone = Zone(base)
    rules = []
    for step in v.get("trace") or []:
        row = {"rule": step.get("rule")}
        if "error" in step:
            row["error"] = step["error"]
        else:
            row["matched"] = step.get("matched")
            row["value"] = step.get("value")
            if step.get("until"):
                row["changes_at"] = fmt_time(step["until"], zone)
        rules.append(row)
    src = {r.get("id"): r for r in compiled.get("rules") or []}
    from .relex.parser import unparse
    for row in rules:
        r = src.get(row["rule"])
        if r is not None and r.get("when") is not None:
            row["when"] = unparse(r["when"])
    seen = _values(compiled, ctx_, zone)
    out = {"ok": True, "target": label, "at": fmt_time(at, zone), "surface": base["surface"], "device": base.get("device"), **seen,
           "verdict": {k: v.get(k) for k in ("show", "by", "rule", "face", "priority", "size", "reason")},
           "until": fmt_time(v["until"], zone) if v.get("until") else "only an input change can alter it",
           "rules": rules, "computed": "in Hermes, from the inputs the server keeps (a device may differ by its pins, place or an event it has not synced)"}
    if notes:
        out["notes"] = notes
    return out


def _timed(items, key, start, zone):
    out = []
    for x in items or []:
        if not isinstance(x, dict):
            continue
        t = parse_at(x.get("at", "now"), start, zone)
        if t is None:
            raise ValueError("at %r is not a time (+10m, an ISO time, ms)" % x.get("at"))
        y = {k: v for k, v in x.items() if k != "at"}
        y["t"] = t
        if key == "events" and isinstance(y.get("props"), dict):
            y["props"] = {k: (parse_at(v, start, zone) if isinstance(v, str) and re.match(r"^[+-]\s*[0-9.]+\s*[smhdw]$", v) else v) for k, v in y["props"].items()}
        if key == "data" and isinstance(y.get("value"), (dict, str)):
            y["value"] = _relative_values(y["value"], start, zone)
        out.append(y)
    return out


def _relative_values(v, start, zone):
    if isinstance(v, str) and re.match(r"^[+-]\s*[0-9.]+\s*[smhdw]$", v):
        return parse_at(v, start, zone)
    if isinstance(v, dict):
        return {k: _relative_values(x, start, zone) for k, x in v.items()}
    return v


def _simulate(args, ctx, task_id):
    compiled, base, label = _resolve_spec(args, ctx, task_id)
    if compiled is None:
        return label
    notes = base.pop("_notes", None)
    zone = Zone(base)
    now = int(time.time() * 1000)
    start = parse_at(args.get("from"), now, zone) if args.get("from") is not None else now
    if start is None:
        return {"ok": False, "error": "bad_args", "detail": "from is \"now\", an ISO time or ms"}
    days = args.get("days", 7)
    try:
        days = float(days)
    except (TypeError, ValueError):
        return {"ok": False, "error": "bad_args", "detail": "days is a number"}
    days = max(0.01, min(120.0, days))
    try:
        run = {"from": start, "to": int(start + days * D), "events": _timed(args.get("events"), "events", start, zone),
               "data": _timed(args.get("data"), "data", start, zone), "state": _timed(args.get("state"), "state", start, zone)}
        expect = []
        for e in args.get("expect") or []:
            t = parse_at(e.get("at"), start, zone)
            if t is None:
                raise ValueError("expect at %r is not a time" % e.get("at"))
            expect.append(dict(e, at=t))
    except ValueError as e:
        return {"ok": False, "error": "bad_args", "detail": str(e)}
    for e in run["events"]:
        e.setdefault("id", "sim:%d:%s" % (e["t"], e.get("type")))
    result = simulate(compiled, base, run, expect or None)
    from .relex.simulator import unread_events
    unread = unread_events(compiled, run["events"])
    if unread:
        result.setdefault("lints", []).append(
            "the run's events %s are not read by any rule, so they change nothing: rules read the names in since(), "
            "count(), happened(), sum(), last(), task() and the stocks; the widget's own views are \"shown\" "
            "(seen_count) and its uses \"tap\", \"open\", \"action\" (used_count, since_used)" % ", ".join('"%s"' % t for t in unread))
    out = {"ok": True, "target": label, "surface": base["surface"], "device": base.get("device"),
           "timeline": render(result, zone), "evaluations": result["evaluations"], "shown_pct": result["shown_pct"],
           "flips": result["flips"]}
    if result.get("lints"):
        out["lints"] = result["lints"]
    if expect:
        out["expectations"] = "%d/%d" % (result["passed"], len(expect))
        failed = [e for e in result["expectations"] if not e["ok"]]
        if failed:
            from .relex.simulator import context_at
            out["failed"] = [dict({"at": fmt_time(e["at"], zone), "want": e["want"], "got": e["got"]},
                                  **_values(compiled, context_at(base, run, e["at"], e.get("surface")), zone)) for e in failed]
            out["guidance"] = "Change the rules (relevance.json or set) until every expectation passes, then push."
    if notes:
        out["notes"] = notes
    if args.get("empty"):
        out["inputs"] = "empty (only the events and data given)"
    else:
        out["inputs"] = "the app's current data, state and log, plus the events and data given"
    return out


def _event(args, ctx, task_id):
    base, token, user, _ = ctx
    app = str(args.get("app") or "").strip()
    typ = str(args.get("type") or "").strip()
    if not app or not typ:
        return {"ok": False, "error": "bad_args", "detail": "app and type are required"}
    record = _apps()._resolve(app, user)
    if record is None:
        return {"ok": False, "error": "app_not_found", "detail": "you have no app %r for this person" % app}
    now = int(time.time() * 1000)
    t = parse_at(args.get("at"), now) if args.get("at") is not None else now
    ev = {"id": "bot:%s:%d" % (typ[:40], t), "t": t, "type": typ}
    if args.get("id"):
        ev["id"] = str(args["id"])
    if isinstance(args.get("props"), dict):
        ev["props"] = args["props"]
    if args.get("widget"):
        ev["widget"] = str(args["widget"])
    status, body = _request("POST", f"{base}{PLUGIN_ROOT}/v1/apps/{record['id']}/events", token, {"events": [ev]}, 30)
    if status != 200:
        return _http_error(status, body)
    rejected = body.get("rejected") or []
    if rejected:
        return {"ok": False, "error": rejected[0].get("error"), "detail": rejected[0].get("detail")}
    return {"ok": True, "app": record["id"], "event": ev, "seq": body.get("seq"), "duplicate": bool(body.get("duplicates"))}


def _state(args, ctx, task_id):
    base, token, user, _ = ctx
    app, key = str(args.get("app") or "").strip(), str(args.get("key") or "").strip()
    if not app or not key or "value" not in args:
        return {"ok": False, "error": "bad_args", "detail": "app, key and value are required (value null deletes)"}
    record = _apps()._resolve(app, user)
    if record is None:
        return {"ok": False, "error": "app_not_found", "detail": "you have no app %r for this person" % app}
    status, body = _request("PUT", f"{base}{PLUGIN_ROOT}/v1/apps/{record['id']}/state/{urllib.parse.quote(key)}", token,
                            {"value": args["value"], "t": int(time.time() * 1000)}, 30)
    if status != 200:
        return _http_error(status, body)
    return {"ok": True, "app": record["id"], "key": key, "applied": body.get("applied"), "etag": body.get("etag")}


def _clear(args, ctx, task_id):
    base, token, user, channel = ctx
    kind, app, widget = _parse_target(args)
    if kind == "hub":
        status, body = _request("PUT", f"{base}{PLUGIN_ROOT}/v1/hub/scenes", token, {"user_id": user, "channel_id": channel, "scenes": None}, 30)
        return {"ok": True, "target": "hub", "cleared": True} if status == 200 else _http_error(status, body)
    if kind == "hub_widget":
        status, body = _request("PATCH", f"{base}{PLUGIN_ROOT}/v1/hub/widgets/{app}", token, {"user_id": user, "channel_id": channel, "relevance": None}, 30)
        return {"ok": True, "target": "hub:" + app, "cleared": True} if status == 200 else _http_error(status, body)
    if kind not in ("widget", "icon") or not app:
        return {"ok": False, "error": "bad_args", "detail": "name the target to clear"}
    record, folder, files, problem = _folder_snapshot(app, task_id, args.get("dir"))
    if problem:
        return {"ok": False, "error": "bad_folder", "detail": problem}
    source = _source(files)
    if kind == "icon":
        source.pop("icon", None)
    else:
        (source.get("widgets") or {}).pop(widget, None)
    from . import app_workspace
    text = json.dumps(source, ensure_ascii=False, indent=2) + "\n"
    app_workspace.execute("write", str(folder), task_id=task_id, files={"relevance.json": base64.b64encode(text.encode()).decode()})
    pushed = _apps().relay_app_push({"app": record["id"] if record else app, "message": "relevance: clear %s" % (widget or "icon")}, task_id=task_id)
    try:
        pushed = json.loads(pushed) if isinstance(pushed, str) else json.loads(pushed.get("text_summary", "{}"))
    except (ValueError, AttributeError):
        pushed = {}
    return {"ok": bool(pushed.get("ok")), "cleared": widget or "icon", "push": {k: pushed.get(k) for k in ("ok", "version", "error", "detail") if pushed.get(k) is not None}}


# ---------- the composed surface (relay_relevance snapshot) ----------

UNITS = {"s": 1, "m": 2, "l": 4}


def _apply_with(inputs, with_, app_id=None, hub=None):
    """Hypothetical inputs (SPEC §8 `with`) over one app's (or Hub widget's) real ones."""
    out = {k: (dict(v) if isinstance(v, dict) else list(v) if isinstance(v, list) else v) for k, v in inputs.items()}
    for e in (with_ or {}).get("events") or []:
        if app_id and e.get("app") == app_id:
            ev = {"id": "with:%s:%s" % (e.get("at"), e.get("type")), "t": e.get("at") or out.get("_at"), "type": e.get("type")}
            for k in ("widget", "props"):
                if e.get(k) is not None:
                    ev[k] = e[k]
            out["events"] = list(out.get("events") or []) + [ev]
    for d in (with_ or {}).get("data") or []:
        if app_id and d.get("app") == app_id and d.get("key"):
            out["data"][d["key"]] = d.get("value")
            out["dataUpdated"][d["key"]] = d.get("at") or out.get("_at")
        if hub and d.get("hub") == hub:
            out["data"] = d.get("value") if isinstance(d.get("value"), dict) else {}
    for st in (with_ or {}).get("state") or []:
        if app_id and st.get("app") == app_id and st.get("key"):
            out["state"][st["key"]] = st.get("value")
    return out


def _compose_text(ctx, task_id, surface, at, with_, device):
    """The bot's own tiles on that surface at that time, composed here from the server's inputs (no picture)."""
    from .relex.evaluator import evaluate_scenes
    base_ctx = {"surface": surface, "device": device["device"], "tz": device.get("tz") or "Europe/Moscow", "now": at}
    tablet = device["device"].get("form") == "tablet"
    verdicts = {}
    order = []
    if surface == "apps":
        for a in _apps()._my_apps(ctx[2]):
            app_id = a["id"]
            head = next((v for v in a.get("versions") or [] if v.get("id") == a.get("head")), {}) or {}
            widgets = [w.get("id") for w in head.get("widgets") or []]
            lock = None
            try:
                _, _, files, problem = _folder_snapshot(app_id, task_id)
                raw = _decode(files or {}, "relevance.json") if not problem else None
                lock = build_lock(raw, None)["lock"] if raw is not None else None
            except Exception:
                lock = None
            inputs = _apply_with(dict(_app_inputs(ctx, app_id), _at=at), with_, app_id=app_id)
            inputs.pop("notes", None)
            inputs.pop("_at", None)
            for wid in widgets:
                spec = ((lock or {}).get("widgets") or {}).get(wid, {}).get("spec")
                v = evaluate(spec, dict(base_ctx, app=app_id, widget=wid, **inputs))
                key = "widget:%s/%s" % (app_id, wid)
                verdicts[key] = v
                order.append(key)
            if head.get("page") is not False and a.get("show_icon") is not False:
                spec = ((lock or {}).get("icon") or {}).get("spec")
                key = "app:" + app_id
                verdicts[key] = evaluate(spec, dict(base_ctx, app=app_id, **inputs))
                order.append(key)
        visible = [k for k in order if verdicts[k]["show"]]
        promoted = sorted([k for k in visible if verdicts[k]["priority"] >= 70], key=lambda k: -verdicts[k]["priority"])[:4 if tablet else 2]
        demoted = [k for k in visible if verdicts[k]["priority"] <= 30 and k not in promoted]
        normal = [k for k in visible if k not in promoted and k not in demoted]
        tiles = [{"target": k, "section": sec, "priority": verdicts[k]["priority"], "size": verdicts[k]["size"], "reason": verdicts[k]["reason"]}
                 for sec, keys in (("promoted", promoted), ("normal", normal), ("demoted", demoted)) for k in keys]
        more = []
    else:
        b, token, user, channel = ctx
        hub, _ = _get(b, token, f"/v1/hub?user_id={urllib.parse.quote(user)}&channel_id={urllib.parse.quote(channel)}")
        widgets = (hub or {}).get("widgets") or []
        scene = None
        if (hub or {}).get("scenes"):
            sdata = {w["slug"]: (w.get("data") if isinstance(w.get("data"), dict) else {}) for w in widgets}
            scene = evaluate_scenes(hub["scenes"], dict(base_ctx, data=sdata))
        sizes = {}
        for w in widgets:
            slug = w["slug"]
            data = w.get("data") if isinstance(w.get("data"), dict) else {}
            inputs = _apply_with({"data": data, "dataUpdated": {k: w.get("updated_at") for k in data}, "state": {}, "events": []}, with_, hub=slug)
            spec = w.get("relevance") if isinstance(w.get("relevance"), dict) and w["relevance"].get("v") == 1 else None
            v = evaluate(spec, dict(base_ctx, **inputs))
            key = "hub:" + slug
            if scene and scene.get("scene") and isinstance(scene.get("slots"), list):
                slots = {sl["widget"]: sl for sl in scene["slots"]}
                if slug not in slots and v["show"] and v["priority"] < 90:
                    v = dict(v, show=False, by="scene", reason="Not part of %s" % scene.get("name"))
                elif slug in slots:
                    v = dict(v, priority=slots[slug].get("priority", scene.get("priority", v["priority"])), size=slots[slug].get("size") or v["size"])
            verdicts[key] = v
            sizes[key] = (w.get("sizes") or [w.get("size") or "s"], w.get("size") or "s")
            order.append(key)
        cands = sorted([k for k in order if verdicts[k]["show"]], key=lambda k: (-verdicts[k]["priority"], order.index(k)))
        capacity, used, tiles, more = (8 if tablet else 6), 0, [], []
        for k in cands:
            allowed, default = sizes[k]
            want = verdicts[k]["size"] if verdicts[k]["size"] in allowed else default
            options = [x for x in ("l", "m", "s") if x in allowed and UNITS[x] <= UNITS.get(want, 1)] or [want]
            fit = next((x for x in options if used + UNITS.get(x, 1) <= capacity), None)
            if fit:
                used += UNITS.get(fit, 1)
                tiles.append({"target": k, "section": "smart", "priority": verdicts[k]["priority"], "size": fit, "reason": verdicts[k]["reason"]})
            else:
                more.append({"target": k, "priority": verdicts[k]["priority"], "size": options[-1]})
    hidden = [{"target": k, "by": verdicts[k]["by"], "reason": verdicts[k]["reason"], "until": verdicts[k]["until"]} for k in order if not verdicts[k]["show"]]
    return {"tiles": tiles, "more": more, "hidden": hidden}


def relevance_snapshot(args, **kw):
    from . import snapshots
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    surface = args.get("surface") or "apps"
    if surface not in ("apps", "hub"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "surface is apps or hub"})
    zone = Zone({"tz": "Europe/Moscow"})
    now = int(time.time() * 1000)
    at = parse_at(args.get("at"), now, zone) if args.get("at") not in (None, "") else None
    if args.get("at") not in (None, "") and at is None:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "at is \"+2d\", an ISO time or ms"})
    app_id = None
    if args.get("app"):
        record = _apps()._resolve(str(args["app"]), ctx[2])
        app_id = record["id"] if record else str(args["app"])
    with_ = _with_arg(args, app_id, at or now, zone)
    dev = {"surface": surface}
    if at is not None:
        dev["at"] = at
    if args.get("theme") in ("light", "dark"):
        dev["theme"] = args["theme"]
    if with_:
        dev["with"] = with_
    result, why = snapshots._phone("relevance_snapshot", dev, ctx[2], kw.get("task_id"), renders=2, older="0.13.1")
    if result is not None:
        image = result.pop("image_base64", None)
        mime = result.pop("image_mime", "image/png")
        if result.get("ok"):
            result["guidance"] = ("Your tiles are drawn, other tiles are grey placeholders. Check that what should show at "
                                  "that time shows, in the right order and size, and that hidden ones say when they return. "
                                  "Do not open the tab or the Hub on the person's phone to look.")
        text = json.dumps(jsonable(result), ensure_ascii=False)
        if image:
            return {"_multimodal": True, "text_summary": text,
                    "content": [{"type": "text", "text": text + "\n\nThe composed %s (rendered offscreen on the person's device) is attached." % ("Apps tab" if surface == "apps" else "Hub")},
                                {"type": "image_url", "image_url": {"url": "data:%s;base64,%s" % (mime, image)}}]}
        return text
    device = _device_ctx(ctx, None)
    try:
        composed = _compose_text(ctx, kw.get("task_id"), surface, at or now, with_, device)
    except Exception as e:
        return json.dumps({"ok": False, "error": "internal", "detail": "%s: %s" % (type(e).__name__, str(e)[:300]), "fallback_reason": why})
    lines = []
    for i, t in enumerate(composed["tiles"]):
        lines.append("%d. %s  %s  %s  %s  %s" % (i + 1, t["target"], t["section"], t["size"] or "-", t["priority"], t["reason"] or ""))
    for t in composed["more"]:
        lines.append("more: %s  %s" % (t["target"], t["priority"]))
    for t in composed["hidden"]:
        lines.append("hidden: %s  (%s) %s%s" % (t["target"], t["by"], t["reason"] or "", ("  · back " + fmt_time(t["until"], Zone({"tz": device.get("tz") or "Europe/Moscow"}))) if t["until"] else ""))
    out = {"ok": True, "picture": None, "computed": "in Hermes from the server's inputs (no device answered: %s)" % why,
           "surface": surface, "at": fmt_time(at or now, Zone({"tz": device.get("tz") or "Europe/Moscow"})),
           "device": device["device"], "lineup": "\n".join(lines) or "(none of your tiles)", **composed,
           "note": "No picture: Hermes does not draw the composed tab or Hub on the Mac. This is the order of your own "
                   "tiles only (other tiles and the person's arrangement are not known here; pins are per device)."}
    return json.dumps(jsonable(out), ensure_ascii=False)


def _snapshot(args, ctx, task_id):
    raw = relevance_snapshot(args, task_id=task_id)
    return raw


ACTIONS = {"check": _check, "set": _set, "get": _get_action, "explain": _explain, "simulate": _simulate,
           "event": _event, "state": _state, "clear": _clear, "snapshot": _snapshot}
# Actions that work without a person's client or the server (on the app folder and given inputs).
OFFLINE = {"check", "explain", "simulate"}


def relay_relevance(args: dict, **kw):
    action = str(args.get("action") or "").strip().lower()
    fn = ACTIONS.get(action)
    if fn is None:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "action is one of %s" % ", ".join(ACTIONS)})
    ctx, error = _ctx()
    if error and action not in OFFLINE:
        return json.dumps(error)
    try:
        out = fn(args, ctx, kw.get("task_id"))
    except Exception as e:  # a bug here must not take the turn down
        out = {"ok": False, "error": "internal", "detail": "%s: %s" % (type(e).__name__, str(e)[:300])}
    if isinstance(out, str) or (isinstance(out, dict) and out.get("_multimodal")):
        return out
    _log_call(action, args, out)
    return json.dumps(jsonable(out), ensure_ascii=False)


def _log_call(action, args, out):
    """RELAY_RELEVANCE_LOG=<file>: one JSON line per call (the campaign counts checker rounds from it)."""
    import os
    path = os.getenv("RELAY_RELEVANCE_LOG")
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps({"t": int(time.time() * 1000), "action": action, "app": args.get("app"), "widget": args.get("widget"),
                                "target": args.get("target"), "ok": bool(isinstance(out, dict) and out.get("ok")),
                                "errors": sum(1 for d in (out.get("diagnostics") or []) if str(d).startswith("error")) if isinstance(out, dict) else 0,
                                "expectations": out.get("expectations") if isinstance(out, dict) else None}) + "\n")
    except OSError:
        pass


_DUR = {"type": ["string", "number"], "description": "a duration: \"4d\", \"90m\" (or ms)"}
_TIMED = {"type": "array", "items": {"type": "object"}}

SCHEMAS = {
    "relay_relevance": _schema(
        "relay_relevance",
        "When each of your widgets shows on the person's devices and how high it ranks (rules every device evaluates "
        "itself). snapshot (surface apps | hub, at?, with?): a picture of the person's Apps tab or Hub as composed at that time, your tiles drawn and others grey, rendered offscreen on their device (a text line-up when no device answers). check: the app folder's relevance.json (or a spec) through the checker; nothing is sent. set: write a "
        "widget's spec (rules or a recipe) into relevance.json, check it and push; target \"hub\" with scenes sets your "
        "Hub scenes; target \"hub:<slug>\" a Hub widget's spec. get: each device's live verdict per target, what the "
        "person pinned, snoozed, asked to see less, and 14 days of views and uses. explain: why a target shows or "
        "hides at an instant, rule by rule. simulate: a timeline over days with events and data you give, and "
        "expectations to test it. event: add an event to the app's log (an order confirmed by email, your own long "
        "job: <name>.started|needs_you|done|failed). state: write the app's synced state. clear: remove a spec. "
        + GUIDANCE,
        {"action": {"type": "string", "enum": list(ACTIONS)},
         "dir": {"type": "string", "description": "check / set / simulate / explain: the app folder, when it is not the workspace's <app>"},
         "app": {"type": "string", "description": "your app's id or slug"},
         "widget": {"type": "string", "description": "the widget id from relay.json (\"icon\" for the app's icon tile)"},
         "target": {"type": "string", "description": "instead of app + widget: \"widget:<app>/<widget>\", \"app:<app>\" (the icon), \"hub:<slug>\" (a Hub widget), \"hub\" (your Hub scenes)"},
         "spec": {"type": "object", "description": "{\"let\"?, \"track\"?, \"rules\": [{id, when, do?: show|hide, priority?: 0-100 or expression, size?: s|m|l, reason?: text with {expressions}, face?}], \"otherwise\"?: {...}, \"group\"?} or {\"recipe\": name, ...params}"},
         "recipe": {"type": "string", "description": "instead of spec: restock, time_window, cooldown, dismissable, until_event, threshold, fresh_only, new_until_seen, chain, exclusive, fade_ignored, habit, deadline, per_device, task_bound, at_place, hub_only_around"},
         "params": {"type": "object", "description": "the recipe's parameters"},
         "scenes": {"type": "array", "items": {"type": "object"}, "description": "target hub: [{id, name, when, priority?, slots: [{widget: <your Hub slug>, size?}]}]"},
         "accept_warnings": {"type": "string", "description": "set: why the checker's warnings do not apply (otherwise warnings refuse the set)"},
         "push": {"type": "boolean", "description": "set: push the app after writing relevance.json (default true)"},
         "at": {"type": ["string", "number"], "description": "explain / event: when: \"+2d\", \"2026-12-08T14:00\" (local), ms; default now"},
         "from": {"type": ["string", "number"], "description": "simulate: the start (default now)"},
         "days": {"type": "number", "description": "simulate: how long (default 7, at most 120)"},
         "events": dict(_TIMED, description="simulate: [{at: \"+10m\", type, props?, widget?}] (props may hold \"+3d\" times)"),
         "data": dict(_TIMED, description="simulate: [{at, key, value}] pushes of the app's data"),
         "state": {"description": "simulate: [{at, key, value}] state writes; state action: unused"},
         "expect": dict(_TIMED, description="simulate: [{at, show?, rule?, priority?, size?, by?, surface?}]: the run becomes a test"),
         "surface": {"type": "string", "enum": ["apps", "hub"], "description": "explain / simulate: where (default apps)"},
         "device": {"type": ["boolean", "string"], "description": "explain: true asks the person's device (its pins, everything it synced; falls back to computing here); explain / simulate: a device's name or id from get, or phone / tablet, to compute here as that device"},
         "theme": {"type": "string", "enum": ["light", "dark"], "description": "snapshot: the theme (default the device's)"},
         "with": {"type": "object", "description": "explain (device) / snapshot: hypothetical inputs {events: [{app?, type, props?, at}], data: [{app?, key, value, at?} | {hub: slug, value}], state: [{app?, key, value}]}; nothing is written to the real log"},
         "empty": {"type": "boolean", "description": "simulate / explain: start from no inputs instead of the app's real ones"},
         "type": {"type": "string", "description": "event: its type"},
         "props": {"type": "object", "description": "event: its props (at most 256 bytes)"},
         "key": {"type": "string", "description": "state: the key"},
         "value": {"description": "state: the value (null deletes)"}},
        ["action"]),
}


def register(ctx) -> None:
    ctx.register_tool(name="relay_relevance", toolset=TOOLSET, schema=SCHEMAS["relay_relevance"], handler=relay_relevance, emoji="🎚️")
