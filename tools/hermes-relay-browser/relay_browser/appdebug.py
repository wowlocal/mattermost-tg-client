"""Debugging an app's data refresh on the person's phone (docs/relay-agent-browser.md, "Debugging an app's data
refresh"), without asking them to tap anything:

- ``relay_app_browse_debug(url, app?, wait_for?, fn?, session?, interactive?, timeout_ms?)``: runs a hidden tab
  (``relay.browse``) on the person's phone now, as the app would, and returns a report: the outcome and its code, the
  final URL, HTTP status, title, blockers (a sign-in, a site check), timings per phase, whether ``wait_for`` matched, the
  page's text and console, the session's cookie NAMES and count before and after (never values), and a picture of the
  hidden page (v2 command ``app_browse_debug``, server plugin 0.16.3).
- ``relay_app_log(app, last?, clear?)``: the app's recent ``relay.fetch`` / ``relay.browse`` outcomes on the phone, with
  their codes, and the lines the app wrote with ``relay.log(...)`` (``app_log``).

Both run on the phone only: there is no Mac fallback (the person's session is there).
"""

from __future__ import annotations

import base64
import json
import os
import re
import time
from pathlib import Path

from . import _command_result, _schema
from .snapshots import _context, _resolve_app, _server_supports

TOOLSET = "relay_apps"
OLDER = "0.16.3"
DEFAULT_TIMEOUT_MS = 30000
MAX_TIMEOUT_MS = 120000
KEEP_PICTURES = 30

# What each code means, for the bot reading a report or the log (also in the skill's references/apps.md).
CODES = {
    "ok": "it worked",
    "http_403": "relay.fetch got HTTP 403: often a site's bot wall; relay.browse (a real page in the person's session) may pass where a raw request does not",
    "wait_timeout": "the page loaded but waitFor never matched: read status, title and text — the content the app looks for is not on the page (a layout or parser mismatch), or it appears later",
    "needs_person": "the page needs the person (blockers: login, two_factor, captcha, challenge = a site check that did not clear, payment); with interactive: false the call fails at once; interactive: true shows it to them once",
    "timeout": "the call ran past its timeout (or no hidden page was free: at most 4 at once)",
    "load_failed": "the page did not load (network, DNS, TLS); message has the reason",
    "script_error": "fn threw in the page; message and pageStack have it",
    "not_serializable": "fn returned something JSON cannot carry",
    "cancelled": "the app stopped waiting (closed, reloaded, aborted) or the person tapped Stop",
    "page_crashed": "the hidden page's web process ended",
    "page_frozen": "the page's JavaScript stopped answering",
    "snapshot": "relay.browse in an offscreen snapshot without browse: true",
    "bad_args": "the call itself is wrong (message says what)",
    "session_unsupported": "this phone cannot make an isolated session (Android WebView without profiles)",
}

DEBUG_GUIDANCE = (
    "Debugging an app's data refresh: when an app's relay.fetch / relay.browse does not bring fresh data, do not ask the "
    "person to tap and report. First relay_app_log(app): the phone's recent outcomes with their codes (and your "
    "relay.log lines). Then relay_app_browse_debug(url, app, wait_for: the same waitFor, fn: the same parser) to run the "
    "hidden tab on their phone now and read what it saw: status, title, text, blockers, console, timings, whether "
    "wait_for matched, the session's cookie names (never values), and a picture. Fix the parser against that, push, "
    "and check with relay_app_snapshot(app, browse: true), which lets the page's relay.browse run offscreen. ")


def _debug_dir() -> Path:
    try:
        from hermes_constants import get_hermes_home
        home = Path(get_hermes_home())
    except Exception:
        home = Path(os.getenv("HERMES_HOME", str(Path.home() / ".hermes")))
    return home / "cache" / "relay-browse-debug"


def _save_picture(image_b64: str, app: str, mime: str) -> str | None:
    """Keeps the hidden page's picture on this Mac (to compare runs); returns its path."""
    try:
        folder = _debug_dir()
        folder.mkdir(parents=True, exist_ok=True)
        ext = "png" if "png" in (mime or "") else "jpg"
        name = re.sub(r"[^a-z0-9_-]", "-", (app or "debug").lower())[:40]
        path = folder / f"{name}-{time.strftime('%Y%m%d-%H%M%S')}.{ext}"
        path.write_bytes(base64.b64decode(image_b64))
        # Pictures of the person's pages: keep only the last few.
        for old in sorted(folder.glob("*.*"), key=lambda p: p.stat().st_mtime)[:-KEEP_PICTURES]:
            old.unlink(missing_ok=True)
        return str(path)
    except Exception:
        return None


def _looks_like_function(text: str) -> bool:
    return bool(re.match(r"^\s*(async\b|function\b|\(|[A-Za-z_$][\w$]*\s*=>)", text or ""))


def explain(report: dict) -> str:
    """One line on what the report says to do."""
    outcome = str(report.get("outcome") or "")
    status = report.get("status")
    title = str(report.get("title") or "")[:80]
    blockers = report.get("blockers") or []
    if outcome == "ok":
        if report.get("wait_for_matched") is False:
            return "fn ran; wait_for did not match."
        return "The hidden tab worked on the phone: fn's value is in report.value."
    if outcome == "wait_timeout":
        return (f"The page loaded (HTTP {status}, \"{title}\") but wait_for never matched: the content your parser looks "
                "for is not on the page as the phone sees it (a mobile layout, other selectors, other text). Read "
                "report.text, fix the parser, and run this again with the new wait_for / fn.")
    if outcome == "needs_person":
        if "challenge" in blockers or "captcha" in blockers:
            return ("The site shows a check that did not clear by itself. Do not try to get around it. The app can use "
                    "interactive: true so Relay shows the page to the person once, or refresh from a page they are "
                    "signed into.")
        if "login" in blockers:
            cookies = (report.get("cookies") or {}).get("before") or {}
            return (f"The page asks for a sign-in ({cookies.get('count', 0)} cookie(s) for this site in the person's "
                    "session). The person signs in once in Relay's browser, or the app uses interactive: true.")
        return "The page needs the person: " + ", ".join(blockers)
    return CODES.get(outcome, "See report.message.")


def code_meaning(code: str) -> str:
    if code in CODES:
        return CODES[code]
    if code.startswith("http_"):
        return f"relay.fetch got HTTP {code[5:]}: the site answered with an error (the app sees ok: false)"
    return "see the entry's message"


def relay_app_browse_debug(args: dict, **kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    args = dict(args or {})
    url = str(args.get("url") or "").strip()
    if not re.match(r"^https?://[^/\s]+", url):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "url is the absolute http(s) address the app browses"})
    session = str(args.get("session") or "shared").strip().lower()
    if session not in ("shared", "isolated"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "session is shared (the person's browser session, default) or isolated"})
    device_args: dict = {"url": url, "session": session, "interactive": bool(args.get("interactive")),
                         "screenshot": args.get("screenshot") is not False}
    app_arg = str(args.get("app") or "").strip()
    if app_arg:
        app, _, problem = _resolve_app(app_arg, user)
        if problem:
            return json.dumps(problem)
        device_args["app"] = app["id"]
    wait_for = args.get("wait_for")
    if isinstance(wait_for, str) and wait_for.strip():
        device_args["wait_for"] = wait_for.strip()
    fn = args.get("fn")
    if isinstance(fn, str) and fn.strip():
        if not _looks_like_function(fn):
            # A bare expression ("document.title") is returned; a body with its own return is kept as it is.
            body = fn if re.search(r"\breturn\b", fn) else "return (" + fn.strip().rstrip(";") + ");"
            fn = "async function () {\n" + body + "\n}"
        device_args["fn"] = fn
    try:
        timeout_ms = int(args.get("timeout_ms") or DEFAULT_TIMEOUT_MS)
    except (TypeError, ValueError):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "timeout_ms is a number of milliseconds"})
    timeout_ms = max(1000, min(MAX_TIMEOUT_MS, timeout_ms))
    device_args["timeout_ms"] = timeout_ms
    supported, why = _server_supports("app_browse_debug", OLDER)
    if not supported:
        return json.dumps({"ok": False, "error": "unsupported", "detail": why})
    started = time.monotonic()
    # interactive: the person may take minutes; otherwise the run's own timeout plus the claim and the picture.
    budget = 900 if device_args["interactive"] else timeout_ms / 1000 + 30
    result = _command_result("app_browse_debug", device_args, timeout_s=budget, caller_task_id=kw.get("task_id"))
    result["tool_ms"] = int((time.monotonic() - started) * 1000)
    image = result.pop("image_base64", None)
    mime = result.pop("image_mime", "image/jpeg")
    report = result.get("report") if isinstance(result.get("report"), dict) else None
    if report is not None:
        result["meaning"] = explain(report)
        if report.get("outcome"):
            result["code_meaning"] = code_meaning(str(report["outcome"]))
    elif result.get("error") == "unknown_action":
        result["detail"] = "the person's Relay app is older and has no app_browse_debug; ask them to update Relay"
    if image:
        saved = _save_picture(image, device_args.get("app") or "debug", mime)
        if saved:
            result["picture_saved"] = saved
    text = json.dumps(result, ensure_ascii=False)
    if image:
        return {"_multimodal": True, "text_summary": text,
                "content": [{"type": "text", "text": text + "\n\nThe hidden page as the phone saw it is attached."},
                            {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{image}"}}]}
    return text


def relay_app_log(args: dict, **kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    args = dict(args or {})
    app, _, problem = _resolve_app(str(args.get("app") or ""), user)
    if problem:
        return json.dumps(problem)
    supported, why = _server_supports("app_log", OLDER)
    if not supported:
        return json.dumps({"ok": False, "error": "unsupported", "detail": why})
    device_args: dict = {"app": app["id"]}
    try:
        device_args["last"] = max(1, min(50, int(args.get("last") or 20)))
    except (TypeError, ValueError):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "last is a number (1-50)"})
    if args.get("clear"):
        device_args["clear"] = True
    if args.get("live") and not args.get("clear"):
        device_args["live"] = True
        if args.get("picture"):
            device_args["picture"] = True
    result = _command_result("app_log", device_args, timeout_s=40, caller_task_id=kw.get("task_id"))
    entries = result.get("entries") if isinstance(result.get("entries"), list) else []
    codes = sorted({str(e.get("code")) for e in entries if e.get("kind") != "log" and e.get("code") not in (None, "ok")})
    if codes:
        result["codes"] = {c: code_meaning(c) for c in codes}
    if result.get("error") == "unknown_action":
        result["detail"] = "the person's Relay app is older and has no app_log; ask them to update Relay"
    image = result.pop("image_base64", None)
    mime = result.pop("image_mime", "image/jpeg")
    if args.get("live") and not args.get("clear") and result.get("ok"):
        tiles = result.get("tiles")
        if not isinstance(tiles, list):
            result["live_note"] = ("this Relay app reports no live tile state (it is older than the live view): "
                                   "the entries above are all there is")
        else:
            result["live_note"] = LIVE_NOTE
    if image:
        saved = _save_picture(image, app["id"], mime)
        if saved:
            result["picture_saved"] = saved
        text = json.dumps(result, ensure_ascii=False)
        return {"_multimodal": True, "text_summary": text,
                "content": [{"type": "text", "text": text + "\n\nThe tile as the person sees it is attached."},
                            {"type": "image_url", "image_url": {"url": f"data:{mime};base64,{image}"}}]}
    return json.dumps(result, ensure_ascii=False)


# How to read `tiles` (relay_app_log live: true, Relay app rc-4+): the person's own view of the app's tiles.
LIVE_NOTE = ("tiles: what the person sees of each of your app's tiles now. shows: live (the page runs), picture (the "
             "last picture; picture_taken_ago_s says how old, its code is not running) or nothing; text is the live "
             "page's rendered text; errors and console are its own. A tile that shows a picture or an error is not "
             "done: say what it shows, not what your test harness showed.")


SCHEMAS = {
    "relay_app_browse_debug": _schema(
        "relay_app_browse_debug",
        "Run a hidden tab (relay.browse) on the person's phone now, as your app would, and get a diagnostic report: "
        "outcome code, final URL, HTTP status, title, blockers (login, captcha, challenge = a site check), timings per "
        "phase, whether wait_for matched, fn's value, the page's visible text and console, the session's cookie names "
        "and count before and after (never values), and a picture of the hidden page. Nothing shows on the person's "
        "screen (unless interactive: true and the page needs them). Use it before asking the person to tap anything "
        "when an app's refresh fails. " + DEBUG_GUIDANCE,
        {"url": {"type": "string", "description": "The address the app browses"},
         "app": {"type": "string", "description": "Your app's id (or name): the run uses its session and is written to its log (relay_app_log)"},
         "wait_for": {"type": "string", "description": "The app's waitFor: a CSS selector, or a function's source (e.g. the parser itself)"},
         "fn": {"type": "string", "description": "The app's fn (its source): what it reads from the page; its value comes back in report.value"},
         "session": {"type": "string", "enum": ["shared", "isolated"], "description": "shared (default): the person's in-app browser session (cookies, sign-ins); isolated: a clean store"},
         "interactive": {"type": "boolean", "description": "Default false. true: if the page needs the person (sign-in, a check), Relay shows it to them once"},
         "timeout_ms": {"type": "integer", "description": "The browse's timeout (default 30000, at most 120000)"}},
        ["url"]),
    "relay_app_log": _schema(
        "relay_app_log",
        "Your app's recent native helper activity on the person's phone: the last relay.fetch / relay.browse outcomes "
        "(kind, origin app/widget/snapshot/debug, or card/card-tap for a live Hub card's run, URL without its query, HTTP "
        "status, code, ms, blockers, page title, message), its background tabs' opens, evals, media and closes (kind "
        "background, with why a tab closed) and the lines the app wrote with relay.log(...), oldest first, with what each failing code means. "
        "Read it first when an app's data does not refresh. " + DEBUG_GUIDANCE,
        {"app": {"type": "string", "description": "Your app's id (or name)"},
         "last": {"type": "integer", "description": "How many entries (default 20, at most 50)"},
         "clear": {"type": "boolean", "description": "Empty the log (e.g. before a test run)"},
         "live": {"type": "boolean", "description": "Also what the person sees of your app's tiles now (tiles: on "
                  "screen, live or a picture and how old, the live page's text, its errors): check it before you say "
                  "a tile is made or fixed"},
         "picture": {"type": "boolean", "description": "With live: a picture of one of your tiles as the person "
                     "sees it (only your app's tile, never the rest of their screen)"}},
        ["app"]),
}

TOOLS = (
    ("relay_app_browse_debug", relay_app_browse_debug, "🩺"),
    ("relay_app_log", relay_app_log, "📜"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
