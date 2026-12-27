"""relay_widgets — Telegram-format widgets in the chat (docs/relay-telegram-widgets.md §3.4, §3.5, §3.7, §5).

A widget is one self-contained HTML file (Telegram's widget profile 1, SDK v1) that Relay draws natively inside a
message bubble; the same file works in real Telegram (Bot API 10.4 ``sendWidget``). Only the bot writes its state.

Tools (toolset ``relay_widgets``; plugin 0.10.0, server plugin 0.8.0):

- ``relay_widget_post(html | path, caption, width?, height?, public_data?, chat_data?, allow_queries?, queries?)``:
  ``POST /v2/widgets`` into the current chat (``HERMES_SESSION_CHAT_ID``, as the other tools' ``_target``). ``path``
  is read from the workspace (``$HERMES_HOME/relay_widgets/`` for a relative path). Client-side pre-checks mirror the
  server (32 KB of HTML, no NUL, states of at most 1024 bytes, ``queries`` with ``allow_queries``) and measure the
  zlib level-9 size, warning past 4096 bytes (real Telegram's limit). Returns ``post_id``, ``update_at``,
  ``zlib_bytes``, ``warnings`` and, best effort, the phone's report (a v2 command ``widget_report {post_id,
  wait_ms}``; ``unknown_action`` / ``client_unavailable`` / an old plugin mean no report).
- ``relay_widget_update(post_id, public_data?, chat_data?)``: ``POST /v2/widgets/{post_id}/data`` (absent =
  unchanged, ``""`` = cleared); ``not_modified`` counts as done.

The widget's requests (``TelegramWidget.request``) reach the bot as ``widget_query`` app calls, handled by the worker
in ``agent_bridge.py`` (``ask``: one structured completion that may change the state; ``chat``: an acknowledged tell
into this chat, after which the bot calls ``relay_widget_update``). ``TG_WIDGET_GUIDANCE`` (in
``relay_widget_post``'s description) is what the model knows about writing them.
"""

from __future__ import annotations

import json
import os
import re
import uuid
import zlib
from pathlib import Path

from . import PLUGIN_ROOT, _credentials, _request, _run_v2, _schema, _secret, _session, _target
from . import links

TOOLSET = "relay_widgets"

MAX_HTML_BYTES = 32 * 1024
TG_ZLIB_LIMIT = 4096
MAX_STATE_BYTES = 1024
MAX_RESULT_BYTES = 1024
MAX_REQUEST_DATA_BYTES = 64
MAX_INSTRUCTIONS_CHARS = 4000
REPORT_WAIT_MS = 3000
# The device does not answer widget_report (an older Relay) or is not reachable: no report, nothing to fix.
NO_REPORT_ERRORS = frozenset({"unknown_action", "client_unavailable", "plugin_missing", "http_404", "not_supported",
                              "unsupported_action", "expired", "timeout", "unknown", "interrupted"})

TG_WIDGET_GUIDANCE = (
    "For full Markdown plus interactive controls in ONE post, pass the whole document in markdown (up to 16383 "
    "characters). It appears above the widget, scrolls with the chat and stays unchanged on votes. Keep only the "
    "interactive values in public_data/chat_data. Do not truncate or paginate an abstract to fit state. For a "
    "1–10 rating use markdown plus rating={id,suggested,lang}, without HTML or queries. "

    "Telegram widgets: a widget is ONE self-contained HTML file (inline <style> and <script>, nothing external) "
    "that Relay draws natively inside a message bubble in this chat; the same file works in real Telegram (Bot API "
    "10.4: sendWidget with allow_queries, editMessageWidgetData for the state, answerWidgetQuery for widget_query "
    "updates). It is fixed code plus state: the HTML never changes after posting (to change the code, post a new "
    "widget); only you change the state, with relay_widget_update. So design for change: put everything that may "
    "change later (a poll's question and options, labels, items, totals) in the state, not in the HTML, and draw it "
    "from the state; then a change the person asks for (\"add an option\", \"rename it\") is relay_widget_update on "
    "the same message (read it first with relay_widget_state and pass its update_at as if_update_at), and a new post is only for new code. The caption stays as posted, so it must not list what the state may change. Make accept a pattern that also covers options added later (e.g. \"^vote:[a-z0-9]{1,12}$\"), or give relay_widget_update new queries with the change. Profile 1, strictly (anything outside is silently "
    "removed): no network of any kind (no fetch/XHR/WebSocket, no http(s) images; CSS url() only with data:) and no "
    "navigation; no inputs, forms or keyboard (no input/select/textarea/form/label/contenteditable, no focus): taps, "
    "buttons and pointer events only; nothing scrolls natively inside: overflow:auto/scroll is clipped and "
    "overflow-x:auto does not pan — a horizontal strip needs touch-action: pan-y plus a pointer drag moving the "
    "track with left (not scrollLeft), or use relay_widget_template cards with layout: 'carousel' (it does both); "
    "fit other long content with pages, tabs or 'more' buttons; vertical drags always scroll the chat, and a "
    "horizontal drag without touch-action: pan-y is the chat's swipe (back/reply), so horizontal controls claim "
    "it with touch-action: pan-y; in the posted widget images are inline data: PNG/JPEG/GIF/WebP (inline <svg> elements "
    "are fine): write <img src=\"https://...\"> (or a file in $HERMES_HOME/relay_widgets/) in html and this tool "
    "fetches, shrinks and embeds them — never write base64 bytes yourself; for several items with photos use "
    "relay_widget_template cards instead; fonts only "
    "system-ui, sans-serif, serif, monospace, ui-rounded (no @font-face, no named fonts); no vh units, position: "
    "sticky, :has(), CSS nesting, text-shadow, 3D transforms, alert/confirm/prompt, Worker; at most 16 elements with "
    "a blurred box-shadow, filter or opacity < 1 (mute with colours instead). Size: at most 32 KB of HTML and 4096 "
    "bytes after zlib level 9 (Telegram refuses bigger; the result's zlib_bytes and warnings say): no comments, "
    "short CSS, aim for 3800. Layout: the bubble is 200-600 px wide (design for 320; %, flex, grid), the height "
    "follows the content (auto: 50-600 px, the rest is clipped); width/height 0 = auto (default) or an anchor in CSS "
    "px. html has no background (the bubble shows through: never paint html or body); body's margin is the message "
    "padding (body{margin:0} goes edge to edge); an unstyled <button> looks like the client's own. Colours only from "
    "the theme variables --tg-theme-bg-color, -text-color, -hint-color, -link-color, -button-color, "
    "-button-text-color, -secondary-bg-color, -accent-text-color, -destructive-text-color, -section-separator-color "
    "(prefers-color-scheme follows the chat) so light and dark both work. API: const TW = window.TelegramWidget "
    "(undefined outside a client: check it). TW.colorScheme 'light'|'dark', TW.themeParams. TW.publicData (shared "
    "state: what a forward shows, e.g. poll counts) and TW.chatData (this message in this chat: a board, whose turn, "
    "the same for every member) are strings of up to 1024 bytes or null, JSON by convention (JSON.parse in "
    "try/catch). Write ONE render() that draws everything from both, call it synchronously at load (the widget may "
    "be recreated at any time) and from TW.onEvent('chatDataChanged', render) and "
    "TW.onEvent('publicDataChanged', render); call TW.ready() once the first state is drawn. TW.viewer {id, "
    "username} is who is looking (null where it may not ask you): compare viewer.id with the tg_ids you keep in the "
    "state (a request's from.tg_id is the same number). TW.request(data) asks you: data is a string of 1-64 bytes, "
    "called synchronously in a click handler (one per tap; never after await or from a timer); it resolves {result} "
    "(your text for this viewer, <= 1024 bytes, or null) and rejects with error.code NOT_ALLOWED (no tap, requests "
    "off, a forward), BUSY (one in flight), RATE_LIMITED, TIMEOUT (15 s), FAILED or INVALID_ANSWER: show a pending "
    "state and every failure. The result does not change the state (the edit arrives as the change events; return "
    "the new state in result if the widget needs it at once). Also TW.setResizeAnchor?.('bottom') for content that "
    "grows at the bottom, TW.HapticFeedback.impactOccurred('light'), TW.copyText(text) on a tap, links on a tap: "
    "TW.openLink(url) (https only) or an <a href> opens the page in Relay's own browser, the default; only when the "
    "person asked for their browser or the link is a deep link into an app use relay.openLink(url, {open: "
    "'external'}) (the system browser) or {open: 'app'} (an https universal link into the installed app, e.g. maps, "
    "a store; Relay's browser when there is none): the tool adds that helper, and it works in Telegram too; "
    "localStorage (4 KB) for this viewer's own choices (which option they voted). Requests reach you only with "
    "allow_queries: true and a handler in queries: {mode: 'ask', instructions, accept} answers each tap with one fast "
    "model completion (no tools, no chat, a few seconds) that sees your instructions, the current state, the request "
    "data and who tapped, and returns {result, public_data?, chat_data?}; the new state is written before the answer: "
    "for votes, counters, RSVPs, refreshes. Write instructions as the complete rule, e.g. \"data is vote:N; "
    "public_data is {q,o,v,r}: add 1 to v[N] and 1 to r; result is JSON {v,r}\". {mode: 'chat'}: the tap is answered "
    "null at once and comes into this chat as a message to you (a real turn with your tools and memory); change the "
    "state with relay_widget_update: for games and anything that needs tools. accept: always declare the exact "
    "request data you expect, a list ([\"vote:0\",\"vote:1\"]) or one anchored regex (\"^ttt:[0-8]$\"); other data "
    "never reaches you. Keep a revision r in the shared state, raised on every edit. Skeleton: <style>body{margin:0;"
    "padding:10px 12px}</style><div id=o></div><script>const TW=window.TelegramWidget;function st(){try{return "
    "JSON.parse(TW&&TW.publicData)||{}}catch(e){return{}}}function render(){const s=st();/* draw from s */}"
    "if(TW){TW.onEvent('publicDataChanged',render);TW.onEvent('chatDataChanged',render)}render();TW&&TW.ready()"
    "</script>. Write the HTML yourself and pass it inline in html, with the state inline in public_data / "
    "chat_data: one relay_widget_post call, nothing else. Never use the terminal, a script, write_file or a file to "
    "make, measure or post a widget (each needs the person's approval in the chat and slows the turn): the tool "
    "itself checks the size and the profile and answers zlib_bytes and warnings, so fix and post again if it says so. "
    "The result has the phone's "
    "report when it answers (running, height, errors) and a picture of the widget rendered offscreen: check it, and "
    "fix what it shows by posting a corrected widget. To look again later, relay_widget_snapshot(post_id); never open "
    "anything on the person's phone to look at a widget.")


# MARK: pure checks (mirroring the server)


def utf8_len(text: str) -> int:
    return len(text.encode("utf-8", "surrogatepass"))


def zlib_size(html: str) -> int:
    """The size Telegram's server counts: zlib level 9 (PHP gzcompress($html, 9))."""
    return len(zlib.compress(html.encode("utf-8", "surrogatepass"), 9))


def trim_utf8(text: str, limit: int = MAX_RESULT_BYTES) -> str:
    """At most ``limit`` bytes of UTF-8, cut on a character boundary (lone surrogates dropped)."""
    data = str(text).encode("utf-8", "ignore")
    if len(data) <= limit:
        return data.decode("utf-8")
    return data[:limit].decode("utf-8", "ignore")


def encode_state(value, name: str) -> tuple[str | None, str | None]:
    """(the state string, error) for a public_data / chat_data argument: None stays absent, "" clears, a JSON value
    other than a string is encoded compactly; at most 1024 bytes of UTF-8 and no NUL."""
    if value is None:
        return None, None
    if not isinstance(value, str):
        try:
            value = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        except (TypeError, ValueError):
            return None, f"{name} must be a string (JSON by convention)"
    if "\x00" in value:
        return None, f"{name} contains a NUL character"
    size = utf8_len(value)
    if size > MAX_STATE_BYTES:
        return None, (f"{name} is {size} bytes of UTF-8; at most {MAX_STATE_BYTES}. "
                      "Put the full fixed text in relay_widget_post(markdown=...) above the controls in one post.")
    return value, None


def check_queries(queries, allow_queries) -> tuple[dict | None, list[str], list[str]]:
    """(normalized queries, errors, warnings)."""
    errors: list[str] = []
    warnings: list[str] = []
    if queries is None:
        if allow_queries:
            errors.append("allow_queries needs queries: {mode: 'ask'|'chat', instructions?, accept?}")
        return None, errors, warnings
    if isinstance(queries, str):
        try:
            queries = json.loads(queries)
        except ValueError:
            return None, ["queries must be an object {mode, instructions?, accept?}"], warnings
    if not isinstance(queries, dict):
        return None, ["queries must be an object {mode, instructions?, accept?}"], warnings
    if allow_queries is False:
        errors.append("queries given but allow_queries is false")
    mode = queries.get("mode")
    if mode not in ("ask", "chat"):
        errors.append("queries.mode must be 'ask' or 'chat'")
    out: dict = {"mode": mode}
    instructions = queries.get("instructions")
    if instructions is not None:
        if not isinstance(instructions, str):
            errors.append("queries.instructions must be a string")
        else:
            out["instructions"] = instructions[:MAX_INSTRUCTIONS_CHARS]
            if len(instructions) > MAX_INSTRUCTIONS_CHARS:
                warnings.append(f"queries.instructions cut to {MAX_INSTRUCTIONS_CHARS} characters")
    elif mode == "ask":
        warnings.append("an ask handler without instructions answers from the state alone: give the full rule")
    accept = queries.get("accept")
    if accept is None:
        warnings.append("no queries.accept: declare the exact request data you expect (a list, or one anchored "
                        "regex like ^vote:[0-5]$)")
    elif isinstance(accept, list):
        bad = [a for a in accept if not isinstance(a, str) or not 1 <= utf8_len(a) <= MAX_REQUEST_DATA_BYTES]
        if bad or not accept:
            errors.append("queries.accept must list request data strings of 1-64 bytes")
        else:
            out["accept"] = accept
    elif isinstance(accept, str):
        if not (accept.startswith("^") and accept.endswith("$")):
            errors.append("queries.accept as a regex must be anchored: ^...$")
        else:
            try:
                re.compile(accept)
            except re.error as e:
                errors.append(f"queries.accept is not a valid regex: {e}")
            out["accept"] = accept
    else:
        errors.append("queries.accept must be a list of strings or one anchored regex string")
    return out, errors, warnings


def _anchor(value, name: str, low: int, errors: list, warnings: list) -> int | None:
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)) or int(value) != value or value < 0:
        errors.append(f"{name} must be a whole number of CSS px, 0 = auto")
        return None
    value = int(value)
    if value and not low <= value <= 600:
        warnings.append(f"{name} {value} is drawn clamped to {low}-600 px")
    return value


def precheck(html: str, caption: str, *, width=None, height=None, public_data=None, chat_data=None,
             allow_queries=None, queries=None) -> dict:
    """The client-side checks of a widget post. {errors, warnings, html_bytes, zlib_bytes, fields}: fields are the
    normalized optional members of the post body."""
    errors: list[str] = []
    warnings: list[str] = []
    fields: dict = {}
    if not isinstance(html, str) or not html.strip():
        errors.append("html is empty: give html or path")
        html = ""
    html_bytes = utf8_len(html)
    if html_bytes > MAX_HTML_BYTES:
        errors.append(f"html is {html_bytes} bytes; at most {MAX_HTML_BYTES} (32 KB)")
    if "\x00" in html:
        errors.append("html contains a NUL character")
    zbytes = zlib_size(html) if html else 0
    if zbytes > TG_ZLIB_LIMIT:
        warnings.append(f"zlib level 9 size is {zbytes} bytes, over Telegram's {TG_ZLIB_LIMIT}: Relay draws it but "
                        "real Telegram would refuse this widget (shorten CSS, drop comments and data: images)")
    if not isinstance(caption, str) or not caption.strip():
        errors.append("caption is required (the text under the widget, the chat list's preview and search)")
    for name, value in (("public_data", public_data), ("chat_data", chat_data)):
        encoded, error = encode_state(value, name)
        if error:
            errors.append(error)
        elif encoded is not None:
            fields[name] = encoded
    w = _anchor(width, "width", 200, errors, warnings)
    h = _anchor(height, "height", 50, errors, warnings)
    if w is not None:
        fields["width"] = w
    if h is not None:
        fields["height"] = h
    if queries is not None and allow_queries is None:
        allow_queries = True  # a handler means requests are wanted
    normalized, q_errors, q_warnings = check_queries(queries, allow_queries)
    errors += q_errors
    warnings += q_warnings
    if allow_queries is not None:
        fields["allow_queries"] = bool(allow_queries)
    if normalized is not None and not q_errors:
        fields["queries"] = normalized
    return {"errors": errors, "warnings": warnings, "html_bytes": html_bytes, "zlib_bytes": zbytes, "fields": fields}


def build_post_payload(channel_id: str, caption: str, html: str, fields: dict, root_id: str | None = None) -> dict:
    """The body of ``POST /v2/widgets``."""
    body = {"channel_id": channel_id, "message": caption.strip(), "html": html}
    if root_id:
        body["root_id"] = root_id
    for key in ("width", "height", "public_data", "chat_data", "allow_queries", "queries", "caption_above"):
        if key in fields:
            body[key] = fields[key]
    return body


# MARK: tools


def _workspace() -> Path:
    try:
        from hermes_constants import get_hermes_home
        home = Path(get_hermes_home())
    except Exception:
        home = Path(os.getenv("HERMES_HOME", str(Path.home() / ".hermes")))
    return home / "relay_widgets"


def _read_html(path: str) -> tuple[str | None, str | None, str]:
    """(html, error, the resolved path). Only a file inside ``$HERMES_HOME/relay_widgets/``: a relative path, with no
    ``~``, no absolute path and nothing that resolves outside it (``..``, a symlink out)."""
    root = _workspace().resolve()
    raw = str(path or "").strip()
    if not raw or raw.startswith("~") or Path(raw).is_absolute():
        return None, "path is relative to $HERMES_HOME/relay_widgets/ (no absolute path or ~); or pass html inline", raw
    p = (root / raw).resolve()
    if p != root and root not in p.parents:
        return None, "path must stay inside $HERMES_HOME/relay_widgets/; or pass html inline", raw
    try:
        data = p.read_bytes()
    except OSError as e:
        return None, f"cannot read {p}: {e.strerror or e}", str(p)
    if len(data) > MAX_HTML_BYTES * 4:
        return None, f"{p} is {len(data)} bytes; a widget is at most {MAX_HTML_BYTES}", str(p)
    try:
        return data.decode("utf-8"), None, str(p)
    except UnicodeDecodeError:
        return None, f"{p} is not UTF-8", str(p)


def _context():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _http_error(status: int, body: dict) -> dict:
    if status == 0:
        return {"ok": False, "error": "request_failed", "detail": str(body.get("detail", ""))[:200]}
    # A plugin before 0.8.0 answers its own 404 for an unknown route ({"error": "not_found", "unknown route"}).
    if status == 404 and (not body.get("error") or body.get("error") == "not_found"):
        return {"ok": False, "error": "plugin_missing",
                "detail": "the org.relaychat.browser plugin on this server has no widgets yet (it needs 0.8.0)"}
    return {"ok": False, "error": body.get("error") or f"http_{status}",
            "detail": str(body.get("message") or body.get("detail") or "")[:500]}


def _phone_report(base: str, token: str, user: str, channel: str, post_id: str, wait_ms: int) -> tuple[dict | None, str]:
    """The phone's report of the posted widget (``widget_report``), or (None, why there is none)."""
    timeout_s = max(6.0, wait_ms / 1000 + 5)
    body = {"id": str(uuid.uuid4()), "user_id": user, "channel_id": channel, "action": "widget_report",
            "args": {"post_id": post_id, "wait_ms": wait_ms}, "timeout_ms": int(timeout_s * 1000)}
    try:
        result = _run_v2(base, token, body, timeout_s, "waiting for the phone's widget report")
    except Exception as e:  # a report is best effort: never fail the post over it
        return None, f"report failed: {str(e)[:120]}"
    if result.get("v1"):
        return None, "the server plugin predates v2 commands"
    error = result.get("error")
    if error in NO_REPORT_ERRORS or (result.get("ok") is False and not result.get("widget")):
        return None, str(error or "no report")
    return result, ""


# Diagnostics the phone's widget runtime reports that are not the widget's fault and need no fix: "bridge-ignored:
# ready" is the runtime's own lifecycle call, which Relay's host has no use for (it comes with every widget).
BENIGN_DIAGNOSTICS = frozenset({"bridge-ignored: ready"})


def _is_benign_diagnostic(text) -> bool:
    return " ".join(str(text).split()).lower() in BENIGN_DIAGNOSTICS


def _report_guidance(phone: dict, post_id: str | None = None) -> str | None:
    """One line from the phone's report when something needs fixing (known-benign diagnostics never count)."""
    report = phone.get("widget") if isinstance(phone.get("widget"), dict) else phone
    problems = []
    if report.get("running") is False:
        problems.append("it is not running" + (f" ({report.get('dead_reason') or report.get('deadReason')})"
                                               if report.get("dead_reason") or report.get("deadReason") else ""))
    errors = report.get("errors") or []
    if errors:
        problems.append("errors: " + "; ".join(str(e)[:200] for e in errors[:3]))
    diagnostics = [d for d in report.get("diagnostics") or [] if not _is_benign_diagnostic(d)]
    if diagnostics:
        problems.append("diagnostics: " + "; ".join(str(d)[:160] for d in diagnostics[:3]))
    if not problems:
        return None
    return ("The widget has problems on the phone: " + " | ".join(problems) + ". The HTML of a posted widget never "
            "changes: fix it and post it again with replace: " + (f"\"{post_id}\"" if post_id else "<this post_id>") +
            ", which deletes this broken one, so the chat keeps one card.")


def _reply_mode() -> str:
    """The Mattermost adapter's reply mode, read as it reads it: the profile's ``platforms.mattermost.extra.reply_mode``,
    else ``MATTERMOST_REPLY_MODE``; "off" when neither ("thread": the bot's replies go into the person's thread)."""
    mode = ""
    try:
        from hermes_cli.config import load_config
        extra = ((load_config() or {}).get("platforms") or {}).get("mattermost", {}).get("extra") or {}
        mode = str(extra.get("reply_mode") or "")
    except Exception:
        mode = ""
    return (mode or _secret("MATTERMOST_REPLY_MODE") or "off").strip().lower()


def _thread_root(base: str, token: str, args: dict) -> tuple[str | None, str | None]:
    """(the root_id the widget is posted under, or None for the chat itself; an error). Default: the thread this
    conversation is in when the bot's replies go into threads, as its replies do: ``HERMES_SESSION_THREAD_ID``, else
    the message that started the turn (``HERMES_SESSION_MESSAGE_ID``: in thread mode the adapter anchors its reply to
    a top-level message on that message, which becomes the thread's root).
    ``root_id`` names another thread (a reply's id is resolved to its root); ``thread: false`` posts in the chat."""
    explicit = str(args.get("root_id") or "").strip()
    if args.get("thread") is False and not explicit:
        return None, None
    candidate = explicit
    if not candidate and _reply_mode() == "thread":
        candidate = (_session("HERMES_SESSION_THREAD_ID") or _session("HERMES_SESSION_MESSAGE_ID")).strip()
    if not candidate:
        return None, None
    if not re.fullmatch(r"[A-Za-z0-9]{26}", candidate):
        return None, "root_id must be a post id (26 letters and digits)"
    status, post = _request("GET", f"{base}/api/v4/posts/{candidate}", token, None, timeout_s=10)
    if status != 200:
        if explicit:
            return None, f"cannot read the thread's post {candidate} (HTTP {status})"
        if status == 404:
            return None, None  # the session's thread is gone (deleted): the chat itself
        return candidate, None  # the session's own thread, not readable now: post under it as the adapter does
    return str(post.get("root_id") or candidate), None


# MARK: images in custom HTML (docs/relay-inline-widgets.md): <img src="https://..."> or a workspace path is fetched,
# shrunk and embedded as a data: URI here, so the model writes URLs, never base64 bytes.

_HTML_IMG = re.compile(r"(<img\b[^>]*?\bsrc\s*=\s*)([\"'])(.*?)\2", re.I | re.S)


def resolve_html_images(html: str) -> tuple[str, list[str]]:
    """Replaces remote/workspace image src values with data: URIs within the 32 KB widget budget.
    Returns (html, errors); on an error the html may be partially resolved (it is not posted)."""
    if not isinstance(html, str) or "<img" not in html.lower():
        return html, []
    found = [(m, m.group(3).strip()) for m in _HTML_IMG.finditer(html)]
    pending = [(m, src) for m, src in found
               if src and not src.lower().startswith("data:") and not src.startswith("#")]
    if not pending:
        return html, []
    from . import widget_templates as wt
    rest = len(html.encode("utf-8", "surrogatepass")) - sum(len(src.encode("utf-8")) for m, src in pending)
    available = wt.MAX_HTML_BYTES - rest - 512
    budget = int(available * 3 / 4 / len(pending)) - 32
    if budget < wt.MIN_IMAGE_BYTES:
        return html, [f"html: {len(pending)} image(s) leave {max(available, 0)} bytes in the 32 KB widget: fewer "
                      f"images, smaller markup, or use relay_widget_template cards"]

    def one(pair):
        m, src = pair
        uri, _size, problem = wt.resolve_image(src, budget, wt.IMAGE_MAX_WIDTH)
        return m, src, uri, problem
    if len(pending) > 1:
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=min(len(pending), 6)) as pool:
            results = list(pool.map(one, pending))
    else:
        results = [one(pending[0])]
    errors = []
    for n, (m, src, uri, problem) in enumerate(results, 1):
        if problem:
            errors.append(f"html image {n} ({src[:80]}): {problem}")
    if errors:
        return html, errors
    out = html
    # Replace by offsets from the end so earlier matches stay valid.
    for m, src, uri, _problem in sorted(results, key=lambda x: x[0].start(), reverse=True):
        out = out[:m.start(3)] + uri + out[m.end(3):]
    return out, []


def relay_widget_post(args: dict, **_kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    args = dict(args or {})
    markdown = args.get("markdown")
    if markdown is not None:
        if not isinstance(markdown, str) or not markdown.strip() or "\x00" in markdown:
            return json.dumps({"ok": False, "error": "bad_args", "detail": "markdown must be nonempty text without NUL"})
        heading = args.get("caption")
        if heading is not None and not isinstance(heading, str):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "caption must be text"})
        heading = (heading or "").strip()
        args["caption"] = (heading + "\n\n" if heading and heading != markdown.strip() else "") + markdown
        if len(args["caption"]) > 16383:
            return json.dumps({"ok": False, "error": "bad_args", "detail": "The Markdown post exceeds 16383 characters. Nothing was posted."})
    if args.get("rating") is not None:
        if markdown is None or any(k in args for k in ("path", "html", "public_data", "chat_data", "allow_queries", "queries")):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "Use rating with markdown. Relay supplies the controls, state and handler."})
        from . import ratings
        try:
            args.update(ratings.prepare(args["rating"], user))
        except ValueError as exc:
            return json.dumps({"ok": False, "error": "bad_args", "detail": str(exc)})
        args["_report"] = False
        args.setdefault("snapshot", False)
    html = args.get("html")
    source = None
    if args.get("path"):
        if html:
            return json.dumps({"ok": False, "error": "bad_args", "detail": "give html or path, not both"})
        html, problem, source = _read_html(str(args["path"]))
        if problem:
            return json.dumps({"ok": False, "error": "bad_path", "detail": problem})
    html, image_errors = resolve_html_images(html or "")
    if image_errors:
        return json.dumps({"ok": False, "error": "bad_widget", "detail": "; ".join(image_errors),
                           "warnings": []}, ensure_ascii=False)
    # relay.openLink(url, {open}) in the widget: the helper that carries open to Relay (links.py) goes in with it.
    html, helper = links.add_open_link_helper(html or "")
    checked = precheck(html, args.get("caption") or "", width=args.get("width"), height=args.get("height"),
                       public_data=args.get("public_data"), chat_data=args.get("chat_data"),
                       allow_queries=args.get("allow_queries"), queries=args.get("queries"))
    if checked["errors"]:
        return json.dumps({"ok": False, "error": "bad_widget", "detail": "; ".join(checked["errors"]),
                           "html_bytes": checked["html_bytes"], "zlib_bytes": checked["zlib_bytes"],
                           "warnings": checked["warnings"]}, ensure_ascii=False)
    if markdown is not None:
        checked["fields"]["caption_above"] = True
    body = build_post_payload(channel, args["caption"], html, checked["fields"])
    if markdown is not None:
        body["message"] = args["caption"]  # leading spaces can be a Markdown code block
    root_id, problem = _thread_root(base, token, args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    if root_id:
        body["root_id"] = root_id
    # The turn's progress block goes first (Hermes posts it at its next flush): wait for it briefly.
    try:
        from .progress import wait_for_progress_post
        from . import _session
        wait_for_progress_post(_session("HERMES_SESSION_KEY"))
    except Exception:
        pass
    status, answer = _request("POST", f"{base}{PLUGIN_ROOT}/v2/widgets", token, body, timeout_s=30)
    if status not in (200, 201):
        out = _http_error(status, answer)
        out["warnings"] = checked["warnings"]
        return json.dumps(out, ensure_ascii=False)
    post_id = answer.get("post_id")
    warnings = list(checked["warnings"]) + [w for w in (answer.get("warnings") or []) if w not in checked["warnings"]]
    result = {"ok": True, "post_id": post_id, "update_at": answer.get("update_at"), "html_bytes": checked["html_bytes"],
              "zlib_bytes": answer.get("zlib_bytes", checked["zlib_bytes"]), "warnings": warnings}
    if source:
        result["path"] = source
    if helper:
        result["link_helper"] = "added relay.openLink (it opens the link through TelegramWidget.openLink with its open mode)"
    result["thread"] = root_id or None  # the thread it went into (None: the chat itself)
    if "queries" in checked["fields"]:
        result["queries"] = checked["fields"]["queries"]["mode"]
    if args.get("_report") is False:  # a template card: its gate and its QA'd renderer stand in for the report
        phone, why = None, "not asked: a template card"
    else:
        phone, why = (None, "no post id") if not post_id else _phone_report(base, token, user, channel, post_id,
                                                                           REPORT_WAIT_MS)
    result["phone"] = phone
    if phone is None:
        if args.get("_report") is not False:
            result["phone_note"] = f"no report from the phone ({why})"
    else:
        guidance = _report_guidance(phone, post_id)
        if guidance:
            result["guidance"] = guidance
    if post_id and args.get("replace"):
        result.update(_replace_old(base, token, channel, str(args["replace"]).strip(), post_id))
    if post_id and args.get("snapshot") is not False:
        # How it looks (docs/relay-widget-snapshot.md): booted offscreen on the phone, or on this Mac; never opened.
        return _with_snapshot(result, post_id)
    return json.dumps(result, ensure_ascii=False)


def _replace_old(base: str, token: str, channel: str, old: str, new: str) -> dict:
    """``replace``: delete the bot's earlier widget post that the new one replaces (a fix of its code, a corrected
    card), so the chat keeps one card instead of a broken one above the right one (vitalik review 2026-12-21: three
    copies of one card, «верная — нижняя»). Only the bot's own widget in this chat; anything else is left alone."""
    if not re.fullmatch(r"[A-Za-z0-9]{26}", old) or old == new:
        return {"replaced": None, "replace_note": "replace must be the post_id of your earlier widget in this chat"}
    status, post = _request("GET", f"{base}/api/v4/posts/{old}", token, None, timeout_s=10)
    if status != 200:
        return {"replaced": None, "replace_note": f"the earlier widget {old} could not be read (HTTP {status}): left as is"}
    status_me, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=10)
    props = post.get("props") or {}
    if (status_me != 200 or post.get("user_id") != me.get("id") or post.get("channel_id") != channel
            or not any(k in props for k in ("relay_widget", "tg_widget"))):
        return {"replaced": None, "replace_note": f"{old} is not your widget in this chat: left as is"}
    from . import ratings
    for key in ("relay_widget", "tg_widget"):
        card = props.get(key)
        if isinstance(card, dict) and ratings.state_of(card) is not None:
            return {"replaced": None, "replace_note": "Rating posts keep the item's original answer. Post the next item separately."}
    if not post.get("root_id") and int(post.get("reply_count") or 0) > 0:
        # deleting a root deletes its thread: the replies of the person (or of others in a group) would go with it
        return {"replaced": None, "replace_note": f"{old} has replies in its thread: left as is"}
    status, _ = _request("DELETE", f"{base}/api/v4/posts/{old}", token, None, timeout_s=10)
    if status not in (200, 204):
        return {"replaced": None, "replace_note": f"the earlier widget {old} could not be deleted (HTTP {status})"}
    return {"replaced": old}


def _with_snapshot(result: dict, post_id: str):
    from . import snapshots
    shot = snapshots.relay_widget_snapshot({"post_id": post_id, "theme": "both"})
    if not isinstance(shot, dict):
        try:
            result["snapshot"] = {k: v for k, v in json.loads(shot).items() if k in ("ok", "error", "detail", "fallback_reason", "guidance")}
        except ValueError:
            pass
        return json.dumps(result, ensure_ascii=False)
    summary = json.loads(shot.get("text_summary") or "{}")
    result["snapshot"] = {k: summary.get(k) for k in ("ok", "error", "rendered_on", "approximate", "fallback_reason", "widget", "image_size", "guidance")
                          if summary.get(k) is not None}
    text = json.dumps(result, ensure_ascii=False)
    image = next((c for c in shot.get("content") or [] if c.get("type") == "image_url"), None)
    content = [{"type": "text", "text": text + "\n\nHow the widget looks (rendered offscreen"
                + (" on the bot's Mac, approximate" if summary.get("approximate") else " on the person's phone")
                + ", light and dark) is attached: check it against what the person asked for."}]
    if image:
        content.append(image)
    return {"_multimodal": True, "text_summary": text, "content": content}


def relay_widget_update(args: dict, **_kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    base, token, _, _ = ctx
    args = dict(args or {})
    post_id = str(args.get("post_id") or "").strip()
    if not re.fullmatch(r"[A-Za-z0-9]{8,64}", post_id):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "post_id (from relay_widget_post) is required"})
    body: dict = {}
    for name in ("public_data", "chat_data"):
        if name in args and args[name] is not None:
            encoded, problem = encode_state(args[name], name)
            if problem:
                return json.dumps({"ok": False, "error": "data_too_large" if "bytes" in problem else "bad_args",
                                   "detail": problem})
            body[name] = encoded
    if args.get("if_update_at") is not None:
        try:
            body["if_update_at"] = int(args["if_update_at"])
        except (TypeError, ValueError):
            return json.dumps({"ok": False, "error": "bad_args", "detail": "if_update_at is the update_at you read"})
    if args.get("queries") is not None:
        queries, errors, _ = check_queries(args["queries"], True)
        if errors:
            return json.dumps({"ok": False, "error": "bad_widget", "detail": "; ".join(errors)})
        body["queries"] = queries
    if not (set(body) - {"if_update_at"}):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "give public_data, chat_data (\"\" clears) and/or queries"})
    status, answer = _request("POST", f"{base}{PLUGIN_ROOT}/v2/widgets/{post_id}/data", token, body, timeout_s=20)
    if status == 200:
        return json.dumps({"ok": True, "post_id": post_id, "update_at": answer.get("update_at"),
                           "updated": sorted(body), "handler_updated": bool(answer.get("handler_updated"))})
    if status == 409 and answer.get("error") == "not_modified":
        return json.dumps({"ok": True, "post_id": post_id, "unchanged": True,
                           "note": "the state was already this: nothing changed"})
    if status == 409 and answer.get("error") == "stale":
        # Changed since you read it (a vote): the fresh state, to apply your change to it and retry in one step.
        fresh, _ = _read_state(base, token, post_id)
        return json.dumps({"ok": False, "error": "stale", "post_id": post_id, "current": fresh,
                           "detail": "the widget changed since if_update_at: apply your change to current and call "
                                     "relay_widget_update again with its update_at"}, ensure_ascii=False)
    out = _http_error(status, answer)
    out["post_id"] = post_id
    if out["error"] == "not_author":
        out["detail"] = out["detail"] or "only the bot that posted the widget changes its state"
    return json.dumps(out, ensure_ascii=False)


def _read_state(base: str, token: str, post_id: str) -> tuple[dict | None, dict | None]:
    """(the widget's state as relay_widget_state answers it, or an error answer)."""
    status, post = _request("GET", f"{base}/api/v4/posts/{post_id}", token, None, timeout_s=15)
    if status != 200:
        return None, _http_error(status, post)
    prop = (post.get("props") or {}).get("relay_widget")
    if not isinstance(prop, dict):
        return None, {"ok": False, "error": "not_widget", "detail": "that post carries no widget"}
    _, me = _request("GET", f"{base}/api/v4/users/me", token, None, timeout_s=15)
    if me.get("id") and post.get("user_id") != me.get("id"):
        return None, {"ok": False, "error": "not_author", "detail": "only your own widgets"}
    html = prop.get("html") or ""
    return {"ok": True, "post_id": post_id, "caption": post.get("message", ""), "update_at": post.get("update_at"),
            "public_data": prop.get("public_data"), "chat_data": prop.get("chat_data"),
            "allow_queries": bool(prop.get("allow_queries")), "html_bytes": len(html.encode("utf-8"))}, None


def relay_widget_state(args: dict, **_kw):
    ctx, error = _context()
    if error:
        return json.dumps(error)
    base, token, _, _ = ctx
    post_id = str((args or {}).get("post_id") or "").strip()
    if not re.fullmatch(r"[A-Za-z0-9]{8,64}", post_id):
        return json.dumps({"ok": False, "error": "bad_args", "detail": "post_id (from relay_widget_post) is required"})
    state, error = _read_state(base, token, post_id)
    if state:
        # The path to a correction goes through here (the dev-bot check of replace: the agent read the old card, then
        # posted the fixed one beside it and said the old one «нельзя отредактировать»).
        state["to_correct"] = (f"its data: relay_widget_update; its code or a template card: post the corrected one "
                               f"with replace: \"{post_id}\" (this one is deleted, the chat keeps one card)")
    return json.dumps(state or error, ensure_ascii=False)


_STATE = {"type": "string", "description": "At most 1024 bytes of UTF-8, JSON by convention (a JSON object is "
                                           "encoded for you); \"\" clears it"}

SCHEMAS = {
    "relay_widget_post": _schema(
        "relay_widget_post",
        "Post a custom interactive HTML widget into the chat when no template fits (relay_widget_post): a "
        "Telegram-format widget drawn natively in the message bubble; returns the phone's report and a picture. "
        + TG_WIDGET_GUIDANCE,
        {"html": {"type": "string", "description": "The widget's whole HTML, inline (the normal way: write it here "
                                                   "directly; no terminal or file needed)"},
         "path": {"type": "string", "description": "Rarely needed: an existing widget file to post instead of html "
                                                   "(relative to $HERMES_HOME/relay_widgets/)"},
         "markdown": {"type": "string", "description": "Full fixed Markdown body ABOVE the widget in the same post. Up to 16383 characters, outside the 1024-byte state. Use instead of caption for long documents."},
         "rating": {"type": "object", "description": "Built-in single-recipient 1–10 rating. Use with markdown instead of html. Saves the actual score in chat_data on the post before acknowledging it.",
                    "properties": {"id": {"type": "string", "description": "Stable item id"},
                                   "suggested": {"type": "integer", "minimum": 1, "maximum": 10},
                                   "lang": {"type": "string", "enum": ["ru", "en"]}},
                    "required": ["id", "suggested"]},
         "caption": {"type": "string", "description": "The message text under the widget or an optional heading before markdown (the chat list's "
                                                      "preview, search, and what other clients show). It cannot change "
                                                      "later: name the widget and how to use it (\"Lunch poll: tap to "
                                                      "vote\"), never its options, items or counts, which change"},
         "width": {"type": "integer", "description": "Width anchor in CSS px; 0 = the bubble's width (default)"},
         "height": {"type": "integer", "description": "Height anchor in CSS px; 0 = the content's height, 50-600 (default)"},
         "public_data": dict(_STATE, description="Initial shared state (TelegramWidget.publicData). " + _STATE["description"]),
         "chat_data": dict(_STATE, description="Initial chat state (TelegramWidget.chatData). " + _STATE["description"]),
         "allow_queries": {"type": "boolean", "description": "Let TelegramWidget.request() reach you (needs queries)"},
         "root_id": {"type": "string", "description": "Post into this thread (its root post's id, or any reply's). "
                                                  "Default: the thread this conversation is in, where your replies go"},
         "thread": {"type": "boolean", "description": "false: post in the chat itself even when this conversation is "
                                                 "in a thread (default true)"},
         "snapshot": {"type": "boolean", "description": "Attach a picture of the posted widget, rendered offscreen in "
                                                   "light and dark (default true)"},
         "replace": {"type": "string", "description": "The post_id of your earlier widget in this chat that this one "
                                                  "replaces (its code was broken or its card wrong): it is deleted "
                                                  "once this one is up, so the chat keeps one card. Data changes "
                                                  "stay relay_widget_update"},
         "queries": {"type": "object", "description": "The handler of the widget's requests",
                     "properties": {
                         "mode": {"type": "string", "enum": ["ask", "chat"],
                                  "description": "ask: a fast completion over your instructions that may change "
                                                 "the state; chat: the tap comes into this chat as a message to you"},
                         "instructions": {"type": "string", "description": "ask: the complete rule for answering "
                                                                            "and changing the state"},
                         "accept": {"description": "The exact request data you expect: a list of strings, or one "
                                                   "anchored regex string ^...$"}},
                     "required": ["mode"]}},
        []),
    "relay_widget_update": _schema(
        "relay_widget_update",
        "Change a widget you posted (relay_widget_post) in place: every viewer's widget redraws from the new state "
        "at once (chatDataChanged / publicDataChanged), the HTML stays, the message is not marked edited. Use it for "
        "every change the person asks for that the state can carry (add or rename an option, reset or correct counts, "
        "new data): never post a second widget for that. Give the whole new value of each state you change; omit one "
        "to keep it, \"\" clears it. When the change needs new request data (a new option's vote), also give "
        "queries with the new accept (and instructions if the rule changes): it replaces the handler.",
        {"post_id": {"type": "string", "description": "The widget's post_id"},
         "public_data": dict(_STATE, description="The new shared state. " + _STATE["description"]),
         "chat_data": dict(_STATE, description="The new chat state. " + _STATE["description"]),
         "queries": {"type": "object", "description": "Optional: the widget's new request handler (mode, "
                                                      "instructions, accept), replacing the one it was posted with"},
         "if_update_at": {"type": "integer", "description": "The update_at from relay_widget_state: refused as stale "
                                                            "(with the fresh state) if the widget changed since"}},
        ["post_id"]),
    "relay_widget_state": _schema(
        "relay_widget_state",
        "Read a widget you posted as it is now (votes and edits change it after you post): caption, public_data, "
        "chat_data, update_at, allow_queries, html size. Read it before relay_widget_update and pass its update_at as "
        "if_update_at. Never use the terminal or the API to read a widget.",
        {"post_id": {"type": "string", "description": "The widget's post_id (from relay_widget_post)"}},
        ["post_id"]),
}

TOOLS = (
    ("relay_widget_post", relay_widget_post, "🧩"),
    ("relay_widget_update", relay_widget_update, "🔁"),
    ("relay_widget_state", relay_widget_state, "🔎"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
