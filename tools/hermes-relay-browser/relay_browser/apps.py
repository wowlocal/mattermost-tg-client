"""relay_apps — bot apps: small web apps you write for the person you chat with, in their Relay app's Apps tab.

The app is a folder of files (index.html at the top; a widget-only app, ``"page": false`` in relay.json, needs none)
in your workspace; ``relay_app_push`` uploads the whole folder
as a new version to the ``org.relaychat.browser`` plugin (``POST /v1/apps/{id}/versions``), the person's phone
fetches it from the WebSocket hint and an open app reloads within about a second, and the tool then waits up to
~3 s for the phone's load report (the version shown, load time, errors, console tail) through a v2 command
(``app_report``), so one call is one iteration of the edit loop. Data for dashboards goes with
``relay_app_data_put`` (``PUT /v1/apps/{id}/data/{key}``); the app reads it with ``fetch('/__data/<key>')``.
Design: docs/relay-agent-browser.md, "Bot apps".
"""

from __future__ import annotations

import json
import os
import time
from pathlib import Path

from . import app_workspace
from . import _command_result, _credentials, _request, _schema, _target, PLUGIN_ROOT

TOOLSET = "relay_apps"

# The app the agent last pushed or opened, per (person, chat): client_browser_eval passes it so the plugin allows an
# eval on the bot's own app even where the server allows no websites.
_current_app: dict[tuple[str, str], str] = {}


def current_app(target: tuple[str, str]) -> str | None:
    return _current_app.get(target)


WIDGET_ONLY_GUIDANCE = (
    "Widget-only apps: when the person wants just a tile on their Apps tab, with nothing to open (a dashboard tile, "
    "a status light, a counter, a streak, today's number), make the app only widgets: \"page\": false at the top "
    "of relay.json, e.g. {\"page\": false, \"widgets\": [{\"id\": \"status\", \"name\": \"Server\", "
    "\"entry\": \"status.html\", \"sizes\": [\"s\", \"m\"]}]}. Then the folder needs no index.html, the app "
    "has no icon and no page on the tab (only its widgets; its icon comes back only if the person removes every "
    "widget, as the way to get them back), a tap on its widgets opens nothing (\"open\" is ignored, "
    "relay.widget.open only warns) and relay_app_open answers no_page; everything else is the same: sizes, "
    "relay_app_data_put with relay.onData, relay.fetch / relay.agent, \"interactive\": true buttons that count in "
    "localStorage, the phone's widget reports. At least one widget. Make a full app (index.html, no \"page\": "
    "false) when there is more to see or do than fits a tile: a list, a form, history, settings; you can always add "
    "a page later by adding index.html and dropping \"page\": false (the icon appears). Older Relay builds ignore "
    "\"page\": false and show an icon whose page is a 'not found' text; add a one-line index.html if that matters. ")

ICON_GUIDANCE = (
    "Hiding an app's icon tile (the shortcut) while keeping its widgets and its page: the person sees only the "
    "widgets on the Apps tab, a tap on a widget still opens the app, and its long-press menu has Open <app>. For an "
    "existing app call relay_app_update(app, show_icon: false), no new version needed (show_icon: true shows it "
    "again, null or \"default\" goes back to relay.json); for a new app put \"show_icon\": false at the top of "
    "relay.json. The app needs at least one widget that opens it, i.e. one without \"opens\": false (else no_widgets / "
    "bad_manifest); a later version without one turns the setting off again (the push warns). To hide the shortcuts "
    "of all your apps that have widgets: relay_app_list, then relay_app_update(app, show_icon: false) for each app "
    "whose summary says can_hide_icon: true (skip the others: widget-only apps have no icon anyway, and an app whose "
    "widgets do not open it needs its icon). "
    "The person can also do it per device (touch and hold the icon: Hide Icon; on a widget: Show Icon), and their choice "
    "wins over yours; if they remove every widget of such an app, its icon comes back by itself. This is not "
    "\"page\": false (widget-only), which also removes the page: then nothing opens. Older Relay builds ignore "
    "show_icon and keep the icon. ")

WIDGET_GUIDANCE = (
    "Widgets: an app can also show up to 4 widgets inline in the person's Apps tab, beside its icon (like iOS home-"
    "screen widgets, over Relay's own glass), live while the tab is open. Declare them in relay.json at the top of the "
    "app's folder: {\"widgets\": [{\"id\": \"today\", \"name\": \"Water today\", \"entry\": \"widget.html\", "
    "\"sizes\": [\"s\", \"m\"], \"default\": \"s\", \"open\": \"/#today\", \"interactive\": false}]} (id: a-z 0-9 -; "
    "entry: an .html file in the folder; sizes among s, m, l; open: the app route a tap opens; push refuses a bad "
    "relay.json with bad_manifest and the exact problem). The person sees new widgets at the top of the tab, can resize "
    "or remove them, and tapping one expands it in place into a card over the tab showing the app at open (with a full "
    "screen button; relay.json \"open_mode\": \"fullscreen\" opens the app full screen instead, \"card_height\" "
    "sets the card's height in points; in a card the page gets <html class=\"relay-card\"> and relay.presentation "
    "\"card\", and a relay:presentation event when it goes full screen). Arrange the tab with relay_apps_layout. A widget is a page of the app: the same origin, so the "
    "same localStorage/IndexedDB as the app (a water widget reads the count the app saved), and the same relay.data, "
    "relay.fetch, relay.browse and relay.agent. Widgets have no name under them (the space is the widget's), so show "
    "what it is in the widget itself. Sizes in points: S about 171×171, M 362×171, L 362×358 (they vary a little by "
    "phone; older Relay builds draw them 171×210, 362×210, 362×436, or L 362×362): lay it out with 100vw/100vh or the html classes relay-s / relay-m / relay-l (relay.widget.size), "
    "never scroll (nothing scrolls inside a widget: keep it within its box). Keep html and body transparent (Relay "
    "draws real glass behind) and never use backdrop-filter (it makes the tab stutter); colours: the CSS variables "
    "--relay-text, --relay-secondary, --relay-accent, --relay-good, --relay-warn, --relay-bad (they follow Relay's "
    "light or dark theme), or prefers-color-scheme. Show the data's age. Live content: relay.onData(cb) for pushed "
    "data (a widget that only reads relay.data at load is reloaded on each push instead), "
    "relay.widget.onRefresh(fn) runs when the person closes the app or comes back to the tab (re-read localStorage "
    "there), and call relay.widget.ready() once the real content is painted (it is what the tab caches as the "
    "widget's snapshot and the report waits for). A widget that backs a live Hub card (relay_hub_post live={app, "
    "widget}) reports the card's template fields with relay.widget.card(fields, {at}) (at: the value's own time in "
    "ms when it shows a cached value) and relay.widget.needsPerson({blocker, url}) when a sign-in or a check stops "
    "its fetch; guard both with relay.widget.card && (older Relay builds lack them). Data from the web: relay.fetch once per load or refresh, not on a "
    "timer; slow model or tool calls: relay.agent.call/ask with maxAge (and into: '<key>' plus relay.onData), never "
    "block ready() on them; no timers faster than 1 s. Tapping a widget opens the app; \"interactive\": true makes "
    "its own controls work on the tile (a <button>, link, input or an element with data-relay-action; any other tap "
    "still opens the app), e.g. a '+1 glass' button that writes the same localStorage key as the app; keep tap "
    "targets at least 44 px. relay.widget.open(path) opens the app at a route. A widget that should not open the "
    "app: \"opens\": false on it (the app's icon still opens the app). " + WIDGET_ONLY_GUIDANCE + ICON_GUIDANCE + "relay_app_push's phone report then has "
    "widgets: each one's ready (signal|auto|timeout), errors, console, overflow (content bigger than the tile) and "
    "background (opaque means the glass is hidden): fix what it reports, then look at it with relay_widget_snapshot "
    "(every widget at its size, light and dark, rendered offscreen; or widget_sheet: true on the push). Telegram renderer (optional, per widget): \"tg_entry\": \"poll.tg.html\" "
    "adds a Telegram-format widget file beside the web entry (the rules of relay_widget_post's description: profile "
    "1, no relay.*, no network, no app storage, at most 32 KB and 4 KB zlib), and \"renderer\": \"telegram\" draws it "
    "natively instead of entry (keep entry: older Relay builds, Android and the Lab still run it). \"data\": \"<data "
    "key>\" makes that key's JSON its TelegramWidget.publicData, live on every relay_app_data_put (at most 1024 "
    "bytes: keep a compact key just for it; over that it gets null and the report warns). \"queries\": {\"mode\": "
    "\"ask\"|\"chat\", \"instructions\": \"…\", \"accept\": [\"vote:0\", …] | \"^vote:[0-5]$\"} lets "
    "TelegramWidget.request(data) reach you as for chat widgets: ask writes the answer's public_data into the data "
    "key; a chat-mode tap comes into this chat and you change the key with relay_app_data_put. With \"interactive\": "
    "true its buttons take taps. Example: {\"id\": \"poll\", \"entry\": \"poll.html\", \"tg_entry\": \"poll.tg.html\", "
    "\"renderer\": \"telegram\", \"sizes\": [\"s\", \"m\"], \"data\": \"poll\", \"interactive\": true, \"queries\": "
    "{\"mode\": \"ask\", \"instructions\": \"…\", \"accept\": \"^vote:[0-5]$\"}}. ")

APP_GUIDANCE = (
    "Bot apps are small web apps (plain HTML/CSS/JS, no build step) that live in the person's Relay app, in its "
    "Apps tab, and that you tune with them day to day. Keep each app in its own folder with index.html at the top "
    "(a widget-only app needs none, see Widget-only apps below) "
    "(default folder: $HERMES_HOME/relay_apps/<app>/); edit the files with your file tools, then call "
    "relay_app_push: it uploads the whole folder as a new version, the open app on their phone reloads within about "
    "a second, and the result has the phone's load report (version shown, load time, errors, console). Fix errors it "
    "reports before saying you are done. Rules for apps: mobile first (<meta name=viewport content=\"width=device-"
    "width, initial-scale=1, viewport-fit=cover\">, safe-area insets, big tap targets, prefers-color-scheme dark "
    "and light; the app is full screen with a small ⋯/✕ capsule in the top-right corner below the status bar, so keep "
    "that corner free, e.g. a header with right padding of ~110px); keep everything in the folder (no CDNs: apps open offline from the phone's cache); keep the "
    "person's data in localStorage or IndexedDB, which belong to the app and survive every new version, rename and "
    "rollback (never reset or rename storage keys without migrating them). Dashboards: push data with "
    "relay_app_data_put and read it in the app with relay.data('<key>') → {value, updatedAt} (or fetch('/__data/"
    "<key>')); relay.onData(cb) fires when new data arrives; always show how old the data is (relay.age(updatedAt)). "
    "Reaching the web from app code: plain fetch() only works for APIs that send CORS headers; use the two "
    "native helpers every app has instead, with no permission prompt: relay.fetch(url, init?) is fetch() made by "
    "Relay itself, with the cookies of Relay's in-app browser (the person's sign-ins) and no CORS rules: it returns a "
    "real Response (status, ok, url after redirects, headers, text()/json()/arrayBuffer()/blob()); init takes method, "
    "headers, body (a string, a plain object as JSON, URLSearchParams or FormData as forms, Blob/ArrayBuffer), "
    "redirect ('follow'|'manual'|'error'), credentials: 'omit' (or session: 'isolated'), timeout (ms) and signal; a network failure throws a "
    "TypeError with .code ('network', 'timeout', 'invalid_url', 'redirect', 'too_large'). Set-Cookie answers update "
    "the browser's cookies. relay.browse(url, fn, opts?) loads the page in a hidden browser tab with the person's "
    "sign-ins, waits for it to settle, runs fn(...opts.args) inside it (async; default the page's own JavaScript "
    "world, so site globals work; opts.world: 'isolated' for a clean one) and returns fn's JSON value; opts.waitFor "
    "(a CSS selector, or a function that returns truthy) waits for content built by JavaScript; opts.timeout (ms, "
    "default 30000); opts.keep: true or a name reuses the same tab for follow-up calls (pass url null to stay on its "
    "page), relay.browse.close(name) frees it; opts.detail: true returns {value, url, title, status, ms, session, person}. "
    "relay.background.open(name, url, {capabilities, label, fn, …}) keeps an app-owned hidden tab that outlives the "
    "app's screens and cards (music the person starts, a signed-in page kept warm), with eval, media, status, close "
    "and on; the capabilities it may use are declared in relay.json \"background\": [\"audio\", \"keepalive\"] "
    "(push checks them); when and how: the relay skill's references/apps.md, \"Background tabs\". "
    "Session: by default the hidden tab uses the person's own in-app browser session for every website (their "
    "cookies, localStorage and sign-ins: signed in to a shop in Relay's browser, the app's hidden tab is too, and the "
    "cookies the site sets there come back to the browser); opts.session: 'isolated' opts out (a clean throwaway "
    "store; never shown to the person). "
    "When the page needs the person (a sign-in form, a captcha, a 2FA code) Relay shows it to them in its browser "
    "with a bar; after they sign in and tap Done (or close it) the call goes on; opts.interactive: false fails "
    "instead, opts.show: true always shows it first. Errors throw with .code ('needs_person' with .blockers: login, "
    "two_factor, captcha, payment, or challenge = a site check that did not clear by itself; 'cancelled' when they "
    "tap Stop, 'timeout', 'wait_timeout' = the page loaded but waitFor never matched, 'script_error', 'load_failed') "
    "and the page's .url, .status, .title and .phase, so show them in the app (e.g. 'Ozon: page loaded, price not "
    "found'). A page often differs on the phone (a mobile layout): write parsers against what the phone sees "
    "(relay_app_browse_debug). Links out of the app (an <a href>, location, window.open) open in Relay's own browser, "
    "the one the person uses; relay.openLink(url, {open}) opens one from code: open 'in_app' (default), 'external' "
    "(the system browser: only when the person asked for it) or 'app' (a deep link into an installed app: an https "
    "universal link, which opens in Relay's browser when no app takes it, or an app's own scheme; tel: and mailto: "
    "always go to the system). relay.log(...) writes a line to the app's log on the phone, which you read with "
    "relay_app_log together with every relay.fetch / relay.browse outcome. Use relay.fetch for "
    "APIs, JSON and HTML you parse (e.g. a site the person is signed into, a page with no CORS: "
    "relay.fetch('https://github.com/users/<name>/contributions') then parse the text), relay.browse for pages that "
    "build their content with JavaScript or need the site's own code; prefer them over scripts on your machine when "
    "the data needs the person's sign-in or should be live when they open the app. Both run only while the app is "
    "open on the phone. Data that must stay fresh while the phone is idle, or that needs your own credentials, is "
    "still pushed: write a script in $HERMES_HOME/scripts/ that PUTs to the plugin and schedule it as a cron job "
    "with no_agent=true; it must print nothing on success (any stdout is posted to the chat). Show the person "
    "errors from the helpers in the app (e.g. 'sign in needed'), never fail silently. Helpers in flight when the "
    "person swipes the app away are cancelled and not replayed: keep pending work in localStorage and resume it on "
    "load. Calling you from app code (relay.agent, no model in the loop unless asked; the app's calls go to you, "
    "its bot, on this machine, so they work only while your Hermes runs): relay.agent.tools() lists the tools the "
    "app may call ([{name, description, kind: mcp|builtin}]; tools(name) adds its JSON schema as parameters): your "
    "MCP tools (named mcp__<server>__<tool>, e.g. mcp__github__list_issues) and read-only built-ins (web_search, "
    "web_extract, vision_analyze); relay.agent.call(name, args, {timeout, detail, maxAge, into}) runs one and "
    "returns its value (MCP results parsed from JSON when they are JSON); relay.agent.ask(text, {data, schema, "
    "maxAge, into, timeout}) runs one short model completion (no tools, not in this chat) over data (e.g. what "
    "relay.fetch or call returned) and returns text, or JSON matching schema; maxAge (ms) answers from the phone's "
    "cache when the same call ran recently; into: 'key' also writes the value into the app's data (relay.data(key), "
    "a relay:data event), even if the app was closed meanwhile, which suits widgets and slow asks; "
    "relay.agent.tell(event, data) wakes you in this chat with the event as a real turn (fire-and-forget; queued on "
    "the phone and kept a day if you are offline; bursts are batched): use it for what you should act on, e.g. "
    "'goal_reached', and answer [SILENT] when nothing needs saying; relay.agent.status() → {agent: 'online'|'offline'}. "
    "Errors throw RelayAgentError with .code: agent_unavailable (your Mac is off or Hermes is down: show it in the "
    "app, never fail silently), tool_not_allowed, unknown_tool, tool_error, timeout, rate_limited, not_json, "
    "bad_args; opts.detail: true returns the whole answer ({ok, value, ms, cached, …}). Versions and rollback: relay_app_list with "
    "app shows them; relay_app_rollback makes a new version from an old one. Rename with relay_app_update (the "
    "app's data stays). To see how the app or a widget looks, relay_app_snapshot / relay_widget_snapshot: rendered "
    "offscreen on the person's phone, nothing shows there. relay_app_open puts the app full screen on their phone: "
    "use it only when they ask to see it or to use it with you (then the client_browser_* tools act on it without "
    "asking). " + WIDGET_GUIDANCE)


def _base_and_target():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _api(method: str, path: str, body: dict | None = None, raw: bytes | None = None, timeout_s: float = 60):
    ctx, error = _base_and_target()
    if error:
        return 0, error
    base, token, _, _ = ctx
    return _request(method, f"{base}{PLUGIN_ROOT}/v1/apps{path}", token, body, timeout_s)


def _workspace() -> Path:
    try:
        from hermes_constants import get_hermes_home
        home = Path(get_hermes_home())
    except Exception:
        home = Path(os.getenv("HERMES_HOME", str(Path.home() / ".hermes")))
    return home / "relay_apps"


def _folder(app: str, folder: str | None) -> Path:
    return Path(folder) if folder else _workspace() / app


def _head_info(a: dict) -> dict | None:
    versions = a.get("versions") or []
    return next((v for v in versions if v.get("id") == a.get("head")), None)


def _widget_only(a: dict) -> bool:
    """The app's head is widget-only (relay.json ``"page": false``)."""
    head = _head_info(a)
    return bool(head) and head.get("page") is False


def _my_apps(user: str) -> list[dict]:
    status, body = _api("GET", f"?user_id={user}")
    return body.get("apps", []) if status == 200 else []


def _resolve(app: str, user: str) -> dict | None:
    """The bot's app for this person by id, slug or name."""
    wanted = (app or "").strip().lower()
    apps = _my_apps(user)
    for key in ("id", "slug", "name"):
        for a in apps:
            if str(a.get(key, "")).lower() == wanted:
                return a
    return None


# The folder each app was last pushed from (an id can differ from the slug the folder was named after, e.g.
# water-tracker-2 for water-tracker, and a push may name its own dir).
_pushed_folders: dict[str, Path] = {}


def _app_folder(a: dict, task_id: str | None = None) -> Path:
    """Find the remembered folder, id, or slug in the active workspace."""
    app_id = str(a.get("id") or "")
    remembered = _pushed_folders.get(app_id)
    fallback = _workspace() / app_id
    candidates = [str(remembered)] if remembered is not None else []
    candidates.extend(str(_workspace() / name) for name in (app_id, str(a.get("slug") or "")) if name)
    located = app_workspace.execute("locate", str(fallback), task_id=task_id, candidates=candidates)
    return Path(located.get("folder", str(fallback)))


def _summary(a: dict, task_id: str | None = None) -> dict:
    out = {k: a.get(k) for k in ("id", "name", "icon", "color", "head", "updated_at", "data_updated_at") if a.get(k) not in (None, "")}
    versions = a.get("versions") or []
    out["versions"] = len(versions)
    out["folder"] = str(_app_folder(a, task_id))
    if _widget_only(a):
        out["page"] = False
    head = _head_info(a)
    if a.get("show_icon") is not None:
        out["show_icon"] = a["show_icon"]
    elif head and head.get("show_icon") is False:
        out["show_icon"] = False
    if head and head.get("background"):
        # The head's relay.json "background" (plugin 0.16.6): what its background tabs may do (audio, keepalive).
        out["background"] = head["background"]
    widgets = (head or {}).get("widgets") or []
    if widgets:
        # The same shape as relay_app_list(app)'s widgets (a list), short.
        out["widgets"] = [{k: w.get(k) for k in ("id", "name", "opens") if w.get(k) not in (None, "")} for w in widgets]
    # Its icon can be hidden: it has a page and a widget that opens it.
    out["can_hide_icon"] = not _widget_only(a) and any(w.get("opens") is not False for w in widgets)
    return out


def _report(app_id: str, version: str, wait_ms: int = 3000, screenshot=False, widgets: bool = False) -> dict:
    """The phone's load report for version (a v2 command; ~wait_ms when the app is open). With widgets the phone
    renders each (up to ~4 s more); screenshot "widgets" is their contact sheet."""
    timeout_s = max(8, wait_ms / 1000 + 6) + (14 if widgets else 0)
    result = _command_result("app_report", {"app": app_id, "version": version, "wait_ms": wait_ms,
                                            "screenshot": screenshot or None}, timeout_s=timeout_s)
    return result


def _widget_guidance(phone: dict) -> str | None:
    """What the phone's widget reports say to fix, in one line (None when nothing)."""
    problems = []
    for w in phone.get("widgets") or []:
        name = f"widget {w.get('id')} at {str(w.get('size', '')).upper()}"
        if not w.get("rendered"):
            problems.append(f"{name} did not render ({w.get('reason', 'unknown')})")
            continue
        if w.get("errors"):
            problems.append(f"{name} logged errors: {'; '.join(w['errors'][:2])}")
        overflow = w.get("overflow") or {}
        if overflow.get("x") or overflow.get("y"):
            problems.append(f"{name} is cut off: its content is {overflow.get('content')} in a {overflow.get('viewport')} tile (nothing scrolls in a widget)")
        if str(w.get("background", "")).startswith("opaque"):
            problems.append(f"{name} has an opaque background, which hides Relay's glass: make html and body transparent")
        if w.get("ready") == "timeout":
            problems.append(f"{name} never became ready: call relay.widget.ready() once its content is painted")
    return ("Widget problems on the phone: " + " | ".join(problems) + ". Fix them and push again.") if problems else None


def relay_app_push(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, channel = ctx
    started = time.monotonic()
    app_arg = str(args.get("app") or "").strip()
    if not app_arg:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "app is required (an id, or a short slug for a new app)"})
    task_id = _kw.get("task_id")
    folder = _folder(app_arg, args.get("dir"))
    snapshot = app_workspace.execute("read", str(folder), task_id=task_id)
    app = None
    if not args.get("dir") and snapshot.get("missing"):
        app = _resolve(app_arg, user)
        if app is not None:
            located = _app_folder(app, task_id)
            if located != folder:
                snapshot = app_workspace.execute("read", str(located), task_id=task_id)
    if problem := snapshot.get("error"):
        return json.dumps({"ok": False, "error": "bad_folder", "detail": problem})
    folder, files, total = Path(snapshot["folder"]), snapshot["files"], snapshot["bytes"]
    app = app or _resolve(app_arg, user)
    # relevance.json (docs: infra/relay-browser/relevance/SPEC.md): compiled into relevance.lock.json here; errors
    # refuse the push before anything is created or stored.
    from . import relevance as _relevance
    data_sample = None
    if app is not None and "relevance.json" in files:
        status, data = _api("GET", f"/{app['id']}/data")
        if status == 200:
            data_sample = {k: item.get("value") for k, item in (data.get("items") or {}).items()}
    relevance_info, refusal = _relevance.prepare_push(files, data_sample)
    if refusal:
        return json.dumps(dict(refusal, app=(app or {}).get("id") or app_arg))
    created = False
    if app is None:
        status, app = _api("POST", "", {"user_id": user, "channel_id": channel, "slug": app_arg,
                                        "name": args.get("name") or app_arg.replace("-", " ").title(),
                                        "icon": args.get("icon") or "", "color": args.get("color") or ""})
        if status != 201:
            return json.dumps({"ok": False, "error": app.get("error", f"http_{status}"), "detail": app.get("detail", "")})
        created = True
    else:
        updates = {k: args[k] for k in ("name", "icon", "color") if args.get(k)}
        if updates and any(app.get(k) != v for k, v in updates.items()):
            _api("PATCH", f"/{app['id']}", updates)
    app_id = app["id"]
    _pushed_folders[app_id] = folder
    body = {"files": files, "message": args.get("message") or ""}
    if args.get("base_version"):
        body["base_version"] = args["base_version"]
    status, pushed = _api("POST", f"/{app_id}/versions", body, timeout_s=120)
    if status != 200:
        out = {"ok": False, "error": pushed.get("error", f"http_{status}"), "detail": pushed.get("detail", ""), "app": app_id}
        if out["error"] == "bad_manifest":
            out["guidance"] = "relay.json (the widgets) is not valid: fix what detail says and push again; nothing was stored."
        elif out["error"] == "bad_relevance":
            out["guidance"] = "the compiled relevance was refused by the server: relay_relevance(action: check) and fix relevance.json; nothing was stored."
        return json.dumps(out)
    push_ms = int((time.monotonic() - started) * 1000)
    version = pushed["version"]["id"]
    widgets = pushed["version"].get("widgets") or []
    _current_app[(user, channel)] = app_id
    screenshot = "widgets" if args.get("widget_sheet") else bool(args.get("screenshot"))
    phone = _report(app_id, version, int(args.get("wait_ms") or 3000), screenshot, widgets=bool(widgets))
    image = phone.pop("image_base64", None)
    result = {"ok": True, "app": app_id, "name": pushed["app"].get("name"), "version": version, "created": created,
              "files": len(files), "bytes": total, "folder": str(folder), "push_ms": push_ms,
              "total_ms": int((time.monotonic() - started) * 1000), "phone": phone}
    if created and app_id != app_arg.lower():
        result["note"] = f"the app's id is {app_id}; use it from now on (the folder stays {folder})"
    if widgets:
        result["widgets"] = [{k: w.get(k) for k in ("id", "name", "sizes", "default", "open", "interactive", "opens") if w.get(k) not in (None, "")} for w in widgets]
    if pushed["version"].get("page") is False:
        result["page"] = False
        result["note"] = ((result.get("note", "") + "; ") if result.get("note") else "") + (
            "a widget-only app: its widgets show on the person's Apps tab with no icon, and tapping them opens nothing")
    if pushed.get("warnings"):
        result["warnings"] = pushed["warnings"]
    if relevance_info:
        result["relevance"] = relevance_info
    guidance = []
    if phone.get("errors"):
        guidance.append("The app logged errors while loading on the phone: fix them and push again.")
    widget_guidance = _widget_guidance(phone)
    if widget_guidance:
        guidance.append(widget_guidance)
    if guidance:
        result["guidance"] = " ".join(guidance)
    text = json.dumps(result, ensure_ascii=False)
    if image:
        return {"_multimodal": True, "text_summary": text,
                "content": [{"type": "text", "text": text + "\n\nA screenshot of the app on the phone is attached."},
                            {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{image}"}}]}
    return text


def relay_app_pull(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    app = _resolve(str(args.get("app") or ""), user)
    if app is None:
        return json.dumps({"ok": False, "error": "app_not_found", "detail": "no app of yours with that id or name; relay_app_list shows them"})
    version = args.get("version") or "head"
    status, snap = _api("GET", f"/{app['id']}/versions/{version}")
    if status != 200:
        return json.dumps({"ok": False, "error": snap.get("error", f"http_{status}"), "detail": snap.get("detail", "")})
    task_id = _kw.get("task_id")
    folder = Path(args["dir"]) if args.get("dir") else _app_folder(app, task_id)
    saved = app_workspace.execute("write", str(folder), task_id=task_id, files=snap.get("files") or {})
    if problem := saved.get("error"):
        return json.dumps({"ok": False, "error": "bad_folder", "detail": problem})
    return json.dumps({"ok": True, "app": app["id"], "version": snap.get("id"), **saved})


def relay_app_list(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    if args.get("app"):
        app = _resolve(str(args["app"]), user)
        if app is None:
            return json.dumps({"ok": False, "error": "app_not_found"})
        status, data = _api("GET", f"/{app['id']}/data")
        out = _summary(app, _kw.get("task_id"))
        versions = app.get("versions") or []
        out["versions"] = [{k: v.get(k) for k in ("id", "created_at", "size", "files", "message", "from") if v.get(k) not in (None, "")}
                           for v in versions]
        head = next((v for v in versions if v.get("id") == app.get("head")), None)
        if head and head.get("widgets"):
            out["widgets"] = head["widgets"]
        if status == 200:
            out["data_keys"] = {k: {"updated_at": v.get("updated_at")} for k, v in (data.get("items") or {}).items()}
        return json.dumps({"ok": True, "app": out})
    return json.dumps({"ok": True, "apps": [_summary(a, _kw.get("task_id")) for a in _my_apps(user)], "workspace": str(_workspace())})


def relay_app_rollback(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, channel = ctx
    app = _resolve(str(args.get("app") or ""), user)
    if app is None or not args.get("version"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "app (one of yours) and version (e.g. v3) are required"})
    status, res = _api("POST", f"/{app['id']}/rollback", {"version": args["version"]})
    if status != 200:
        return json.dumps({"ok": False, "error": res.get("error", f"http_{status}"), "detail": res.get("detail", "")})
    version = res["version"]["id"]
    _current_app[(user, channel)] = app["id"]
    phone = _report(app["id"], version)
    phone.pop("image_base64", None)
    return json.dumps({"ok": True, "app": app["id"], "version": version, "copied": args["version"], "phone": phone,
                       "note": "your folder still holds the newer files: relay_app_pull the app before editing again"}, ensure_ascii=False)


def relay_app_update(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    app = _resolve(str(args.get("app") or ""), user)
    if app is None:
        return json.dumps({"ok": False, "error": "app_not_found"})
    updates = {k: args[k] for k in ("name", "icon", "color") if args.get(k)}
    # show_icon: true / false set it; only an explicit null or "default" resets it (follows relay.json again); an
    # absent key or an empty string leaves it as it is.
    if "show_icon" in args and args["show_icon"] != "":
        value = args["show_icon"]
        if isinstance(value, str):
            value = {"true": True, "false": False, "null": None, "default": None}.get(value.strip().lower(), value)
        if value is not None and not isinstance(value, bool):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "show_icon is true, false, or null / \"default\" (follow relay.json again)"})
        updates["show_icon"] = value
    if not updates:
        return json.dumps({"ok": False, "error": "bad_args", "detail": "give name, icon, color or show_icon"})
    status, res = _api("PATCH", f"/{app['id']}", updates)
    if status != 200:
        out = {"ok": False, "error": res.get("error", f"http_{status}"), "detail": res.get("detail", "")}
        if out["error"] == "no_widgets":
            out["guidance"] = "Hiding the icon needs a widget on the app: add one to relay.json and push, then hide the icon."
        return json.dumps(out)
    if "show_icon" in updates and res.get("show_icon") != updates["show_icon"]:
        # A plugin before 0.9.3 ignores show_icon (and answers 200): say what did change.
        applied = [k for k in ("name", "icon", "color") if k in updates]
        out = {"ok": False, "error": "not_supported", "not_applied": ["show_icon"],
               "detail": "the server's org.relaychat.browser plugin is older than 0.9.3: it cannot hide an app's icon"}
        if applied:
            out["applied"] = applied
            out["detail"] += "; " + ", ".join(applied) + " changed"
            out["app"] = _summary(res, _kw.get("task_id"))
        return json.dumps(out, ensure_ascii=False)
    note = "the id and the app's data stay the same"
    if "show_icon" in updates:
        note = {False: "the app's icon tile is hidden on the person's Apps tab (its widgets still open it; the person can show it again on their device)",
                True: "the app's icon tile shows on the person's Apps tab",
                None: "the app's icon follows relay.json again"}[updates["show_icon"]]
    return json.dumps({"ok": True, "app": _summary(res, _kw.get("task_id")), "note": note}, ensure_ascii=False)


def relay_app_data_put(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, _ = ctx
    app = _resolve(str(args.get("app") or ""), user)
    if app is None or not args.get("key"):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "app (one of yours) and key are required"})
    value = args.get("value")
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            pass
    status, res = _api("PUT", f"/{app['id']}/data/{args['key']}", value)
    if status != 200:
        return json.dumps({"ok": False, "error": res.get("error", f"http_{status}"), "detail": res.get("detail", "")})
    return json.dumps(res)


def relay_app_open(args: dict, **_kw):
    ctx, error = _base_and_target()
    if error:
        return json.dumps(error)
    _, _, user, channel = ctx
    app = _resolve(str(args.get("app") or ""), user)
    if app is None:
        return json.dumps({"ok": False, "error": "app_not_found"})
    if _widget_only(app):
        return json.dumps({"ok": False, "error": "no_page", "app": app["id"],
                           "detail": f"{app['id']} is a widget-only app (relay.json \"page\": false): it has no page to "
                                     "open. relay_widget_snapshot shows its widgets; "
                                     "add an index.html and drop \"page\": false to give it a page."})
    _current_app[(user, channel)] = app["id"]
    result = _command_result("app_open", {"app": app["id"]}, timeout_s=30)
    if result.get("observation"):
        result["page"] = result.pop("observation")
    return json.dumps(result, ensure_ascii=False)


_APP = {"type": "string", "description": "The app's id (or its name)"}

SCHEMAS = {
    "relay_app_push": _schema(
        "relay_app_push",
        "Upload an app folder as a new version of a bot app in the person's Relay Apps tab (creating the app the "
        "first time), and get the phone's load report back. " + APP_GUIDANCE,
        {"app": {"type": "string", "description": "The app's id; for a new app a short slug like water-tracker"},
         "dir": {"type": "string", "description": "The folder (default $HERMES_HOME/relay_apps/<app>)"},
         "name": {"type": "string", "description": "Display name (new app, or a rename)"},
         "icon": {"type": "string", "description": "One emoji"},
         "color": {"type": "string", "description": "Icon background, #rrggbb"},
         "message": {"type": "string", "description": "What changed, one line (shown in versions)"},
         "screenshot": {"type": "boolean", "description": "Attach a screenshot of the app if it is already open on the phone (else of its widgets); to see a page that is not open use relay_app_snapshot"},
         "widget_sheet": {"type": "boolean", "description": "Attach one image of every widget the app declares, at its size, in light and dark"}},
        ["app"]),
    "relay_app_pull": _schema(
        "relay_app_pull", "Write an app's files (head, or a version) into its folder, e.g. after a rollback or to "
        "start from what the phone runs.",
        {"app": _APP, "version": {"type": "string", "description": "e.g. v3 (default: head)"},
         "dir": {"type": "string", "description": "Target folder (default $HERMES_HOME/relay_apps/<id>)"}},
        ["app"]),
    "relay_app_list": _schema(
        "relay_app_list", "List the apps you made for this person; with app, its versions and data keys.",
        {"app": _APP}),
    "relay_app_rollback": _schema(
        "relay_app_rollback", "Make an older version the app's newest again (a new version copying it; history is "
        "kept). Returns the phone's load report.", {"app": _APP, "version": {"type": "string"}}, ["app", "version"]),
    "relay_app_update": _schema(
        "relay_app_update", "Rename an app or change its icon or colour, or hide its icon tile on the person's Apps tab "
        "(show_icon: false; the app keeps its page and its widgets open it; it needs at least one widget). No new "
        "version. Its id and its data on the phone stay.",
        {"app": _APP, "name": {"type": "string"}, "icon": {"type": "string", "description": "One emoji (the icon's picture)"},
         "color": {"type": "string"},
         "show_icon": {"type": ["boolean", "null"], "description": "false: no icon tile (the widgets open the app); true: show it; null: follow relay.json \"show_icon\" again. Leave it out to keep it as it is."}},
        ["app"]),
    "relay_app_data_put": _schema(
        "relay_app_data_put", "Push data for an app (a dashboard's numbers): any JSON value under a key. The app "
        "reads it with relay.data(key) or fetch('/__data/<key>'); an open app gets a relay:data event.",
        {"app": _APP, "key": {"type": "string", "description": "letters, digits, - _ ."},
         "value": {"description": "Any JSON value (an object, list, number, string)"}}, ["app", "key", "value"]),
    "relay_app_open": _schema(
        "relay_app_open", "Show the app full screen on the person's phone, over whatever they are doing, so the "
        "client_browser_* tools (snapshot, click, type, console, eval) act on it; no permission prompt for your own "
        "app. Only when the person asks to see the app or to use it with you. Never to check how it looks or whether "
        "it loads: relay_app_snapshot and relay_widget_snapshot do that offscreen, without interrupting them. A "
        "widget-only app (\"page\": false) has no page: no_page.", {"app": _APP}, ["app"]),
}

TOOLS = (
    ("relay_app_push", relay_app_push, "📦"),
    ("relay_app_pull", relay_app_pull, "📥"),
    ("relay_app_list", relay_app_list, "🗂️"),
    ("relay_app_rollback", relay_app_rollback, "⏪"),
    ("relay_app_update", relay_app_update, "✏️"),
    ("relay_app_data_put", relay_app_data_put, "📊"),
    ("relay_app_open", relay_app_open, "📱"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
