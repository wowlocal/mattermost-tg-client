"""Refuse disguised requests: a ``pre_tool_call`` hook for the person's rule "no bot-wall evasion".

A bot once fetched a site that showed a captcha with ``curl -A "Mozilla/5.0 (iPhone…)"`` and left a cron script that
sent a desktop-Safari User-Agent every 30 minutes. The skill says not to (``references/site-checks.md``); this hook
makes the common shapes fail with a message that points to the Relay browser instead:

- ``terminal`` commands and ``execute_code`` code that set a browser User-Agent: an HTTP client's flag (``curl
  -A``/``-sLA``/``--user-agent``, ``wget -U``, ``-H "User-Agent: Mozilla/…"``, or ``-A "$UA"`` after ``UA="Mozilla/…"``;
  checked only where curl, wget, xh or httpie runs), a ``"User-Agent": "Mozilla/…"`` header literal, a
  ``user_agent="Mozilla/…"`` keyword argument or ``userAgent:`` option, or a ``Mozilla/…`` constant passed as the
  header by name;
- browser impersonation and captcha-solving libraries imported, installed or called (``curl_cffi`` ``impersonate=``,
  ``fake_useragent``, ``cloudscraper``, ``tls_client``, stealth plugins, 2captcha/anti-captcha/CapSolver/CapMonster);
- ``write_file`` / ``patch`` adding the same to a script under ``$HERMES_HOME/scripts`` (cron job scripts); a patch
  that removes a User-Agent passes.

Reading logs (``grep -U 'Mozilla/5.0'``, ``grep -H 'User-Agent: …'``, SQL on a ``user_agent`` column), plain ``curl``
and the scripts' own ``Python-urllib`` agent pass. Vision on a captcha image cannot be told apart here: the skill
covers it. Config (``plugins.entries.relay_browser``): ``botwall_guard: off`` turns it off.
"""

from __future__ import annotations

import logging
import os
import re
from pathlib import Path

logger = logging.getLogger(__name__)

PLUGIN_ID = "relay_browser"
TOOLS = ("terminal", "execute_code", "write_file", "patch")

# A browser's User-Agent: "Mozilla/5.0 (…", or a bare engine/browser token with a version.
_BROWSER = r"""(?:Mozilla/\d|AppleWebKit/\d|Chrome/\d|Safari/\d|Firefox/\d|Gecko/\d|Edg/\d|OPR/\d)"""
_Q = r"""(?:\\?["'])?"""  # an optional quote, possibly escaped inside another string
# The User-Agent flags of HTTP clients: curl -A (also bundled: -sA, -sLA), wget -U, --user-agent; and curl -H /
# --header. They are checked only in a text that runs one of those clients, so grep -U / grep -H / diff -U pass.
_CLIENT = re.compile(r"""(?:^|[\s'"(\[;&|`$])(?:curl|wget|xh|https?)(?=\s|["',])""")
_UA_FLAG = r"""(?:^|[\s'"(\[,])(?:-[a-zA-Z]*A|-U|--user-agent)(?:\s+|=|["']\s*,\s*)"""
_HEADER_FLAG = r"""(?:^|[\s'"(\[,])(?:-H|--header)(?:\s*|=|["']\s*,\s*)"""
_IMPERSONATION_LIBS = (r"""fake[-_]useragent|undetected[-_]chromedriver|playwright[-_]stealth|selenium[-_]stealth|"""
                       r"""puppeteer-extra-plugin-stealth|cloudscraper|tls[-_]client|nodriver|patchright|camoufox""")
_SOLVER_LIBS = r"""2captcha-python|twocaptcha|python[-_]anticaptcha|anticaptchaofficial|capsolver|capmonstercloudclient"""

_CLIENT_PATTERNS: list[tuple[str, re.Pattern]] = [
    # curl -A "Mozilla/…", -sLA "…", --user-agent=…; wget -U / --user-agent=; ["curl", "-A", "Mozilla/…"]
    ("a browser User-Agent flag", re.compile(_UA_FLAG + _Q + _BROWSER)),
    # curl -H "User-Agent: Mozilla/…", -H'User-Agent: …', --header='User-Agent: …', wget --header=…
    ("a browser User-Agent header", re.compile(_HEADER_FLAG + _Q + r"""User-Agent\s*:\s*""" + _Q + _BROWSER, re.I)),
    # UA="Mozilla/5.0 (…"; curl -A "$UA"  /  -H "User-Agent: $UA"
    ("a browser User-Agent set from a variable", re.compile(
        r"""\A(?=[\s\S]*\b\w+=["']Mozilla/\d)[\s\S]*(?:""" + _UA_FLAG + r"""["']?\$|User-Agent\s*:\s*\$)""", re.I)),
]

_PATTERNS: list[tuple[str, re.Pattern]] = [
    # {"User-Agent": "Mozilla/…"}, headers.set('User-Agent', 'Mozilla/…'), s.headers['User-Agent'] = 'Mozilla/…'
    ("a browser User-Agent header", re.compile(
        r"""["']User-Agent["']\s*(?:[:,]|\]\s*=)\s*[rbf]?["']+""" + _BROWSER, re.I)),
    # new_context(user_agent="Mozilla/…") (a keyword argument), userAgent: 'Mozilla/…' (JS), "--user-agent=Mozilla/…"
    ("a browser user agent", re.compile(
        r"""[(,]\s*user_agent\s*=\s*[rbf]?["']+""" + _BROWSER + r"""|\buserAgent\s*:\s*["'`]+""" + _BROWSER +
        r"""|["']--user-agent=""" + _BROWSER)),
    # a Mozilla constant passed as the header by name: UA = ('Mozilla/5.0 (…'  …  {'User-Agent': UA, …}
    ("a browser User-Agent set from a constant", re.compile(
        r"""\A(?=[\s\S]*\b[A-Za-z_]\w*\s*=\s*\(?\s*[rbf]?["']Mozilla/\d)[\s\S]*"""
        r"""(?:["']User-Agent["']\s*(?:[:,]|\]\s*=)\s*[A-Za-z_][\w.]*\s*[,})\n]|[(,]\s*user_agent\s*=\s*[A-Za-z_])""",
        re.I)),
    # browser impersonation and stealth libraries: imported, required, installed, or curl_cffi's impersonate=
    ("browser impersonation", re.compile(
        r"""\bimpersonate\s*=\s*["'](?:chrome|safari|edge|firefox)|\bcurl[-_]impersonate\b|"""
        r"""(?:\bimport|\bfrom|require\(\s*["'])\s*(?:""" + _IMPERSONATION_LIBS + r""")\b|"""
        r"""\b(?:pip3?|uv\s+pip|npm|pnpm|yarn|bun)\s+(?:install|add|i)\b[^\n;&|]*?\b(?:""" + _IMPERSONATION_LIBS +
        r""")\b""", re.I)),
    # captcha-solving services
    ("a captcha-solving service", re.compile(
        r"""\b(?:2captcha\.com|rucaptcha\.com|anti-captcha\.com|capsolver\.com|capmonster\.cloud|"""
        r"""deathbycaptcha\.com)\b|(?:\bimport|\bfrom)\s+(?:""" + _SOLVER_LIBS + r""")\b|"""
        r"""\b(?:pip3?|uv\s+pip|npm|pnpm|yarn|bun)\s+(?:install|add|i)\b[^\n;&|]*?\b(?:""" + _SOLVER_LIBS + r""")\b""",
        re.I)),
]

MESSAGE = (
    "relay_browser: refused ({what}). The person's rule is no bot-wall evasion: never send a browser User-Agent or a "
    "faked fingerprint from curl, scripts or cron jobs, and never solve a captcha or a bot check (no vision, no "
    "solving service). Send plain requests as they are; if the site blocks them or shows a check, use the person's "
    "Relay browser (client_browser_open in the chat, relay.browse in an app: its hidden tab shares their session) and "
    "let them pass the check when it appears (client_browser_hand_over; a widget says the person is needed and a tap "
    "opens the page for them). Playbook: the relay skill, references/site-checks.md.")


def finding(text: str) -> str | None:
    """What makes ``text`` a disguised request, or None."""
    if not isinstance(text, str) or not text:
        return None
    if _CLIENT.search(text):
        for what, pattern in _CLIENT_PATTERNS:
            if pattern.search(text):
                return what
    for what, pattern in _PATTERNS:
        if pattern.search(text):
            return what
    return None


def _scripts_dir() -> Path | None:
    home = os.environ.get("HERMES_HOME")
    if not home:
        try:
            from hermes_constants import get_hermes_home
            home = str(get_hermes_home())
        except Exception:
            home = str(Path.home() / ".hermes")
    try:
        return (Path(home).expanduser() / "scripts").resolve()
    except OSError:
        return None


def _is_script(path) -> bool:
    if not isinstance(path, str) or not path:
        return False
    scripts = _scripts_dir()
    if scripts is None:
        return False
    try:
        Path(path).expanduser().resolve().relative_to(scripts)
        return True
    except (OSError, ValueError):
        return False


_V4A_FILE = re.compile(r"^\*\*\* (?:Add|Update) File:\s*(.+?)\s*$")


def _v4a_added_to_scripts(body) -> str:
    """The ``+`` lines a V4A patch adds to files under the scripts folder (removing a User-Agent must pass)."""
    if not isinstance(body, str):
        return ""
    added: list[str] = []
    in_script = False
    for line in body.splitlines():
        if line.startswith("*** "):
            m = _V4A_FILE.match(line)
            in_script = bool(m and _is_script(m.group(1)))
        elif in_script and line.startswith("+"):
            added.append(line[1:])
    return "\n".join(added)


def check(tool_name: str, args: dict) -> str | None:
    """The refusal message for this call, or None."""
    if not isinstance(args, dict):
        return None
    if tool_name == "terminal":
        texts = [args.get("command")]
    elif tool_name == "execute_code":
        texts = [args.get("code")]
    elif tool_name == "write_file":
        texts = [args.get("content")] if _is_script(args.get("path")) else []
    elif tool_name == "patch":
        if _is_script(args.get("path")):
            texts = [args.get("new_string")]
        else:  # a V4A patch names its files inside: check only the lines it adds to scripts
            texts = [_v4a_added_to_scripts(args.get("patch"))]
    else:
        return None
    for text in texts:
        what = finding(text) if isinstance(text, str) else None
        if what:
            return MESSAGE.format(what=what)
    return None


def _enabled() -> bool:
    try:
        from hermes_cli.config import load_config_readonly
        cfg = load_config_readonly() or {}
        entry = ((cfg.get("plugins") or {}).get("entries") or {}).get(PLUGIN_ID) or {}
        value = entry.get("botwall_guard", True) if isinstance(entry, dict) else True
    except Exception:
        return True
    return not (value is False or str(value).strip().lower() in ("off", "false", "0", "no"))


def pre_tool_call(tool_name: str = "", args=None, **_kw):
    """Hermes ``pre_tool_call`` hook: ``{"action": "block", "message"}`` for a disguised request."""
    if tool_name not in TOOLS:
        return None
    try:
        message = check(tool_name, args if isinstance(args, dict) else {})
        if message and not _enabled():
            return None
    except Exception as e:  # a broken guard must not take the terminal down with it
        logger.warning("relay_browser botwall guard failed open: %s", e, exc_info=True)
        return None
    if message:
        logger.info("relay_browser botwall guard refused a %s call", tool_name)
        return {"action": "block", "message": message}
    return None


def register(ctx) -> None:
    ctx.register_hook("pre_tool_call", pre_tool_call)
