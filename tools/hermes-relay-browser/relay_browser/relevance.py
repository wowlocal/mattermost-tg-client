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
    "back. 50 is normal, 70+ promoted, 90+ only for something that needs the person now. A widget with no spec is "
    "always shown. Reference: skills/relay/references/relevance.md.")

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


def _folder_snapshot(app: str, task_id=None):
    """(app record or None, folder, files) for an app id or slug."""
    from . import app_workspace
    apps = _apps()
    user, _, _ = _target()
    record = apps._resolve(app, user) if user else None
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
    record, folder, files, problem = _folder_snapshot(app, task_id)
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
    record, folder, files, problem = _folder_snapshot(app, task_id)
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
        record, folder, files, problem = _folder_snapshot(app, task_id)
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


def _explain(args, ctx, task_id):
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
    out = {"ok": True, "target": label, "at": fmt_time(at, zone), "surface": base["surface"], "device": base.get("device"),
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
    out = {"ok": True, "target": label, "surface": base["surface"], "device": base.get("device"),
           "timeline": render(result, zone), "evaluations": result["evaluations"], "shown_pct": result["shown_pct"],
           "flips": result["flips"]}
    if result.get("lints"):
        out["lints"] = result["lints"]
    if expect:
        out["expectations"] = "%d/%d" % (result["passed"], len(expect))
        failed = [e for e in result["expectations"] if not e["ok"]]
        if failed:
            out["failed"] = [{"at": fmt_time(e["at"], zone), "want": e["want"], "got": e["got"]} for e in failed]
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
    record, folder, files, problem = _folder_snapshot(app, task_id)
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


ACTIONS = {"check": _check, "set": _set, "get": _get_action, "explain": _explain, "simulate": _simulate,
           "event": _event, "state": _state, "clear": _clear}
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
    return json.dumps(jsonable(out), ensure_ascii=False)


_DUR = {"type": ["string", "number"], "description": "a duration: \"4d\", \"90m\" (or ms)"}
_TIMED = {"type": "array", "items": {"type": "object"}}

SCHEMAS = {
    "relay_relevance": _schema(
        "relay_relevance",
        "When each of your widgets shows on the person's devices and how high it ranks (rules every device evaluates "
        "itself). check: the app folder's relevance.json (or a spec) through the checker; nothing is sent. set: write a "
        "widget's spec (rules or a recipe) into relevance.json, check it and push; target \"hub\" with scenes sets your "
        "Hub scenes; target \"hub:<slug>\" a Hub widget's spec. get: each device's live verdict per target, what the "
        "person pinned, snoozed, asked to see less, and 14 days of views and uses. explain: why a target shows or "
        "hides at an instant, rule by rule. simulate: a timeline over days with events and data you give, and "
        "expectations to test it. event: add an event to the app's log (an order confirmed by email, your own long "
        "job: <name>.started|needs_you|done|failed). state: write the app's synced state. clear: remove a spec. "
        + GUIDANCE,
        {"action": {"type": "string", "enum": list(ACTIONS)},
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
         "device": {"type": "string", "description": "explain / simulate: a device's name or id from get, or phone / tablet"},
         "empty": {"type": "boolean", "description": "simulate / explain: start from no inputs instead of the app's real ones"},
         "type": {"type": "string", "description": "event: its type"},
         "props": {"type": "object", "description": "event: its props (at most 256 bytes)"},
         "key": {"type": "string", "description": "state: the key"},
         "value": {"description": "state: the value (null deletes)"}},
        ["action"]),
}


def register(ctx) -> None:
    ctx.register_tool(name="relay_relevance", toolset=TOOLSET, schema=SCHEMAS["relay_relevance"], handler=relay_relevance, emoji="🎚️")
