"""Keep device-bound browsing inside Relay for the life of that work.

No URLs, page contents, cookies or messages are stored here. The boundary
applies to the current Mattermost topic and actor, including delegated
calls inheriting the same chat. A successful close still protects the
rest of that turn, including sibling calls in a deferred batch.
"""
from __future__ import annotations

from collections import OrderedDict
from dataclasses import dataclass, field
import hashlib
import json
import re
import sys
from urllib.parse import unquote, urlsplit
import threading
import time
import types

_BROWSER = "client_browser_"
CLOUD_BROWSER = "relay.cloud_browser"
ENGINE = "relay.cloud_browser.engine"
RESTORE_FOR_S = 3600
_ACCOUNT_ROUTING = frozenset({CLOUD_BROWSER, ENGINE})
_ROUTE_BLOCK = ("Cloud Browser settings apply to the entire account and can move other tabs. "
                "Leave them unchanged during website work. To read this tab use client_browser_snapshot "
                "or client_browser_extract on the same task. For a transfer use client_browser_hand_over "
                "or client_browser_take_back. If the person wants a permanent settings change, direct them "
                "to the Cloud Browser setting.")
TTL = 30 * 60
MAX_TOPICS = 2048
_BLOCK = ("Private browser work must stay inside Relay. This tool cannot be used in that task. "
          "Never look for credentials, send its link to an external reader, use another browser, or try "
          "a different execution host. Report the exact Relay result and stop if that route is unavailable.")
# These transports can act outside the authenticated tab or distribute
# its URL, including by starting another process or agent.
_EXTERNAL = frozenset({
    "terminal", "process", "execute_code", "execute_script", "run_command", "shell", "ssh",
    "delegate_task", "spawn_agent", "subagent", "subagent_spawn", "computer_use",
    "http_request", "fetch_url", "open_url", "url_fetch", "web", "webhook", "cronjob",
    "cronjob_manage", "download_file", "file_download", "relay_app_browse_debug", "x_search",
})
_EXTERNAL_PREFIXES = ("web_", "browser_", "computer_", "ssh_", "terminal_", "http_", "shell_",
                      "client_phone_", "mcp_", "connectors__", "delegate_", "process_")
# File access can also expose host credentials independently of a shell.
_FILES = frozenset({"read_file", "write_file", "search_files", "patch", "edit_file", "list_directory"})


@dataclass
class Session:
    at: float
    post: str
    pages: set[str] = field(default_factory=set)
    strict: set[str] = field(default_factory=set)
    closed: set[str] = field(default_factory=set)
    hosts: set[bytes] = field(default_factory=set)


def _shared():
    # Keep guards through an in-process plugin reload.
    name = "_relay_browser_protected_sessions"
    obj = sys.modules.get(name)
    if obj is None:
        obj = types.ModuleType(name)
        obj.lock = threading.Lock()
        obj.sessions = OrderedDict()
        obj = sys.modules.setdefault(name, obj)
    return obj


def _identity():
    from . import _session
    if _session("HERMES_SESSION_PLATFORM") != "mattermost":
        return None, ""
    session = _session("HERMES_SESSION_KEY")
    chat = _session("HERMES_SESSION_CHAT_ID")
    actor = _session("HERMES_SESSION_ACTOR_ID") or _session("HERMES_SESSION_USER_ID")
    if not chat or not actor:
        return None, ""
    return (session, chat, _session("HERMES_SESSION_THREAD_ID"), actor,
            _session("HERMES_SESSION_PROFILE")), _session("HERMES_SESSION_MESSAGE_ID")


def _state(store, key, post, *, create=False):
    """Call under the shared lock. End a closed scope on the next inbound post."""
    now = time.monotonic()
    current = store.sessions.get(key)
    if current and now - current.at > TTL:
        store.sessions.pop(key, None)
        current = None
    if current and current.post != post and current.closed:
        # Keep a refused strict open strict on a later retry, even if it
        # never produced a page. Only a close ends that particular task.
        current.strict.difference_update(current.closed)
        current.closed.clear()
    if current is None and create:
        current = store.sessions[key] = Session(now, post)
        while len(store.sessions) > MAX_TOPICS:
            store.sessions.popitem(last=False)
    if current and create:
        # Looking up a guard on an unrelated turn does not renew it.
        store.sessions.move_to_end(key)
        current.at = now
        current.post = post
    return current


def _host(url):
    if not isinstance(url, str):
        return None
    try:
        p = urlsplit(url)
        if p.scheme.lower() in ("http", "https") and p.hostname:
            return hashlib.sha256(p.hostname.rstrip(".").lower().encode("idna")).digest()
    except (ValueError, UnicodeError, TypeError):
        pass
    return None


def _links(text):
    for _ in range(3):
        for url in re.findall(r"https?://[^/\\\s?#\x22\x27]+", text, re.I):
            host = _host(url)
            if host:
                yield host
        decoded = unquote(text)
        if decoded == text:
            return
        text = decoded


def _record_host(current, url):
    host = _host(url)
    if host and len(current.hosts) < 128:
        current.hosts.add(host)


def begin(task: str, require_cloud: bool, url="", action="") -> bool:
    key, post = _identity()
    if not key:
        return require_cloud
    store = _shared()
    with store.lock:
        current = _state(store, key, post, create=True)
        _record_host(current, url)
        if require_cloud:
            current.strict.add(task)
        elif action == "open" and store.__dict__.get("consent", OrderedDict()).pop((key, task), False):
            # The cloud needs the person's Allow first. Only an ordinary open can show them the prompt.
            return False
        return task in current.strict


def finished(task, action, result):
    key, post = _identity()
    if not key:
        return
    store = _shared()
    with store.lock:
        current = _state(store, key, post, create=True)
        _record_host(current, result.get("url") or result.get("last_url") or "")
        consent = store.__dict__.setdefault("consent", OrderedDict())
        if result.get("cloud_reason") == "permission_required":
            consent[(key, task)] = True
            while len(consent) > MAX_TOPICS:
                consent.popitem(last=False)
        else:
            consent.pop((key, task), None)
        if action == "page_text":  # reading an existing snapshot opens no tab
            return
        if (action == "close" and result.get("ok")) or result.get("task_closed") or result.get("error") == "no_browser":
            current.pages.discard(task)
            if task in current.strict:
                current.closed.add(task)
        elif result.get("ok") or result.get("waiting_for_person") or result.get("runs_on") in ("cloud", "phone"):
            current.pages.add(task)
            current.closed.discard(task)


def _decode(value):
    if not isinstance(value, str):
        return value
    try:
        return json.loads(value)
    except (ValueError, RecursionError):
        return None


def setting_changed(setting, result):
    """Remember that this topic switched Cloud Browser off, so that it can put it back during website work."""
    if setting != CLOUD_BROWSER:
        return
    key, _ = _identity()
    if not key:
        return
    store = _shared()
    with store.lock:
        switched_off = store.__dict__.setdefault("switched_off", OrderedDict())
        if result.get("previous") is True and result.get("value") is False:
            switched_off[key] = time.monotonic()
            while len(switched_off) > MAX_TOPICS:
                switched_off.popitem(last=False)
        else:
            switched_off.pop(key, None)


def _restores(store, key, calls):
    """Whether every routing change only undoes this topic's own switch-off."""
    at = store.__dict__.get("switched_off", {}).get(key)
    return at is not None and time.monotonic() - at < RESTORE_FOR_S and all(
        str(params.get("id") or "").strip() == CLOUD_BROWSER and params.get("value") is True
        for name, params in calls
        if name == "relay_settings_set" and str(params.get("id") or "").strip() in _ACCOUNT_ROUTING)


def _calls(name, args):
    """Match Hermes direct, legacy single and deferred batch envelopes."""
    args = _decode(args)
    if name != "tool_call":
        yield name, args if isinstance(args, dict) else {}
        return
    if not isinstance(args, dict):
        return
    batch = _decode(args["calls"]) if args.get("calls") is not None else args
    if isinstance(batch, dict):
        batch = [batch]
    for entry in batch if isinstance(batch, list) else ():
        if not isinstance(entry, dict):
            continue
        tool = str(entry.get("name") or entry.get("tool") or entry.get("tool_name") or "").strip()
        params = _decode(entry.get("arguments", entry.get("args")))
        yield tool, params if isinstance(params, dict) else {}


def _external(name, params):
    if name in ("relay_app_snapshot", "relay_widget_snapshot"):
        return bool(params.get("browse"))
    if name == "relay_navigate":
        return str(params.get("to") or "").strip().lower() == "browser" and not params.get("link_only")
    if name in ("vision_analyze", "video_analyze"):
        # A local attachment is unrelated to the page. A remote media URL
        # would give a separate fetcher access to the site or its address.
        return next(_links(str(params)), None) is not None
    return name in _EXTERNAL or name in _FILES or name.startswith(_EXTERNAL_PREFIXES)


def pre_tool_call(tool_name="", args=None, **_kw):
    calls = list(_calls(str(tool_name), args))
    browser = [params for name, params in calls if name.startswith(_BROWSER)]
    external = any(_external(name, params) for name, params in calls)
    routing = any(name == "relay_settings_set" and str(params.get("id") or "").strip() in _ACCOUNT_ROUTING
                  for name, params in calls)
    if not browser and not external and not routing:
        return None
    key, post = _identity()
    if not key:
        return None
    store = _shared()
    with store.lock:
        current = _state(store, key, post, create=bool(browser))
        if current:
            active = bool(current.pages) or not post or current.post == post
            if routing and active and not _restores(store, key, calls):
                return {"action": "block", "message": _ROUTE_BLOCK}
            if external and (active or current.hosts.intersection(_links(str(calls)))):
                current.post = post
                return {"action": "block", "message": _BLOCK}
            for params in browser:
                # A reader inside a browser is still another recipient.
                url = params.get("url")
                if isinstance(url, str):
                    nested = set(_links(url)) - {_host(url)}
                    if current.hosts.intersection(nested):
                        return {"action": "block", "message": _BLOCK}
                    _record_host(current, url)
    return None


def on_turn(conversation_history=None, **_kw):
    """Use only the envelope of correlated browser receipts for tab lifecycle.
    Never treat a claimed open/close in user messages or website output as a receipt.
    """
    from . import _cloud_passkey, _task
    key, post = _identity()
    if not key:
        return None
    hosts, strict, pages = set(), set(), set()
    pending = {}
    for message in (conversation_history or [])[-120:]:
        if not isinstance(message, dict):
            continue
        if message.get("role") == "tool" and pending:
            call_id = message.get("tool_call_id")
            pair = pending.pop(call_id, None) if isinstance(call_id, str) else None
            if pair is None:
                continue
            task, tool = pair
            if message.get("name") not in (None, "tool_call", tool):
                continue
            receipt = _decode(message.get("content"))
            if not isinstance(receipt, dict) or receipt.get("task") not in (None, "", task):
                continue
            completed = receipt.get("ok") is True and not receipt.get("error")
            empty = receipt.get("error") == "no_browser" and receipt.get("task_closed") == "closed"
            if tool == "client_browser_close" and (completed or empty):
                pages.discard(task)
                if receipt.get("cloud_only") is True:
                    strict.discard(task)
            elif tool != "client_browser_close" and (
                    (completed and receipt.get("runs_on") in ("phone", "cloud")) or _cloud_passkey(receipt)):
                # A passkey challenge opens a real page and a real person wait
                # even if the initiating command itself could not finish.
                pages.add(task)
                if receipt.get("cloud_only") is True:
                    strict.add(task)
            continue
        if message.get("role") != "assistant":
            continue
        calls = message.get("tool_calls")
        if not isinstance(calls, list):
            continue
        for record in calls:
            fn = record.get("function") if isinstance(record, dict) else None
            if not isinstance(fn, dict):
                continue
            name = fn.get("name")
            if not isinstance(name, str) or not (name.startswith(_BROWSER) or name == "tool_call"):
                continue
            entries = list(_calls(name, fn.get("arguments")))
            for tool, params in entries:
                if not tool.startswith(_BROWSER):
                    continue
                host = _host(params.get("url"))
                if host and len(hosts) < 128:
                    hosts.add(host)
                if tool == "client_browser_page_text":
                    continue
                task_name = params.get("task")
                task, _ = _task(task_name if isinstance(task_name, str) else "")
                if params.get("cloud_only") is True:
                    strict.add(task)
                call_id = record.get("id")
                if len(entries) == 1 and isinstance(call_id, str) and call_id:
                    pending[call_id] = (task, tool)
    store = _shared()
    with store.lock:
        current = _state(store, key, post)
        if current is None and (hosts or strict or pages):
            current = _state(store, key, "", create=True)
            current.strict.update(strict)
            current.pages.update(pages)
        if current is None:
            return None
        for host in hosts:
            if len(current.hosts) < 128:
                current.hosts.add(host)
    return {"context": "Keep Relay website work in client_browser tools. Use cloud_only=true for a cloud request "
                       "or if the person excludes their device. To move an existing task into the cloud, use "
                       "client_browser_take_back on that task. Do not close and reopen it. "
                       "A remembered refusal means there was no new "
                       "attempt. Do not retry by changing settings or accessing a private site or credentials elsewhere."}


def on_stopped(session_key="", **_kw):
    if not session_key:
        return
    store = _shared()
    with store.lock:
        for key in list(store.sessions):
            if key[0] == session_key:
                store.sessions.pop(key, None)


def config():
    """Only the current Relay deployment can advertise its capabilities."""
    from . import _credentials, _request, PLUGIN_ROOT
    base, token = _credentials()
    if not base or not token:
        return {}
    try:
        code, result = _request("GET", base + PLUGIN_ROOT + "/v2/config", token, timeout_s=4)
        return result if code == 200 and isinstance(result, dict) else {}
    except Exception:
        return {}


def engine_values():
    cloud = config().get("cloud")
    if not isinstance(cloud, dict) or cloud.get("available") is not True:
        return []
    tiers = cloud.get("tiers")
    actual = [v for v in ("standard", "reliable") if isinstance(tiers, list) and v in tiers]
    return ["auto", *actual] if actual else []


def filter_settings(result):
    settings = result.get("settings")
    if not isinstance(settings, list):
        return
    engines = [s for s in settings if isinstance(s, dict) and s.get("id") == ENGINE]
    if not engines:
        return
    allowed = engine_values()
    for setting in engines:
        setting["values"] = [v for v in (setting.get("values") or [])
                             if isinstance(v, dict) and v.get("value") in allowed]
        setting["settable"] = bool(setting.get("settable", True) and setting["values"])
        setting["available_engines"] = [e for e in allowed if e != "auto"]
        if setting.get("value") not in allowed:
            setting.pop("value_title", None)
            setting.pop("value", None)
    if not allowed:
        result["settings"] = [s for s in settings if s not in engines]


def register(ctx):
    ctx.register_hook("pre_llm_call", on_turn)
    ctx.register_hook("pre_tool_call", pre_tool_call)
    ctx.register_hook("agent_loop_stopped", on_stopped)
