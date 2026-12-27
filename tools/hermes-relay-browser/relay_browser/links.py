"""How a link a bot puts in a widget opens on the person's phone (docs/relay-inline-widgets.md, "Links").

``open`` is one of:

- ``in_app`` (the default; also what a missing or unknown value means): Relay's in-app browser, the one the person
  browses with (never handed to an app that claims the site, never the agent's hidden page);
- ``external``: the system browser;
- ``app``: a deep link or universal link into another app; when no app takes an https link it opens in the in-app
  browser, and a custom scheme no app handles shows the "can't open" error.

Links that are not http(s) (tel:, mailto:, maps:, an app's own scheme) always go to the system, as Telegram does.

Telegram-format widgets can only pass a URL to the client (``TelegramWidget.openLink(url)``, an ``<a href>``), so the
mode rides in the URL's fragment: ``#relay-open=<mode>`` (or ``&relay-open=<mode>`` after a fragment the URL has). The
client strips it before it opens the page, so the site never sees it; a client from before this ignores it (a fragment
is never sent to the server). Hub and Home Screen cards carry ``open`` in their ``link`` object, and the URL gets the
same marker too, so a server plugin from before 0.23 (which keeps only ``url``) still delivers it.
"""
from __future__ import annotations

import re

OPEN_MODES = ("in_app", "external", "app")
DEFAULT_OPEN = "in_app"
MARKER = "relay-open="
# The widget runtime's limit for TelegramWidget.openLink (Telegram's SDK v1 §2.5): the marked URL must fit.
MAX_WIDGET_LINK = 256
# Schemes a card or an app may never open: they run code or read local data in the client.
FORBIDDEN_SCHEMES = frozenset({"javascript", "data", "file", "about", "blob", "vbscript", "content", "intent", "ftp", "ws", "wss"})
_SCHEME = re.compile(r"^([a-zA-Z][a-zA-Z0-9+.-]*):")

OPEN_DESCRIPTION = ("how the link opens: in_app (default: Relay's own browser), external (the system browser: only "
                    "when the person asked for it) or app (a deep link or universal link into another app, e.g. "
                    "maps, a store, a music app; an https one with no such app opens in Relay's browser)")
OPEN_HINT = "open: in_app (default) | external | app"


def scheme(url: str) -> str:
    """The URL's scheme, lowercased ("" when it has none)."""
    m = _SCHEME.match(url or "")
    return m.group(1).lower() if m else ""


def is_web(url: str) -> bool:
    return scheme(url) in ("http", "https")


def parse_open(value) -> tuple[str | None, str | None]:
    """(the mode, None) for a valid ``open`` value, (None, None) when it is absent, (None, problem) otherwise."""
    if value in (None, ""):
        return None, None
    text = str(value).strip().lower().replace("-", "_")
    if text in ("inapp", "in_app_browser", "relay", "internal"):
        text = "in_app"
    if text in ("browser", "system", "system_browser", "safari", "chrome"):
        text = "external"
    if text in ("deeplink", "deep_link", "universal_link"):
        text = "app"
    if text not in OPEN_MODES:
        return None, f"open is one of {', '.join(OPEN_MODES)} (default in_app)"
    return text, None


def split_marker(url: str) -> tuple[str, str | None]:
    """(the URL without the marker, the marked mode or None). An unknown marked value is in_app (still stripped)."""
    if not url or "#" not in url:
        return url, None
    head, _, fragment = url.partition("#")
    parts = fragment.split("&")
    if not parts[-1].startswith(MARKER):
        return url, None
    value = parts[-1][len(MARKER):]
    rest = "&".join(parts[:-1])
    mode = value if value in OPEN_MODES else DEFAULT_OPEN
    return (head + "#" + rest if rest else head), mode


def with_marker(url: str, mode: str | None) -> str:
    """The URL carrying ``mode``: unchanged for in_app (or none), else the marker at the end of its fragment. An earlier
    marker is replaced."""
    url, _ = split_marker(url)
    if mode in (None, DEFAULT_OPEN):
        return url
    if "#" not in url:
        return f"{url}#{MARKER}{mode}"
    return f"{url}{'' if url.endswith('#') else '&'}{MARKER}{mode}"


TELEGRAM_HOSTS = ("t.me", "telegram.me", "telegram.dog")


def runtime_length(url: str) -> int:
    """The length the widget runtime checks (Links.cpp checkLink): ASCII as is, every other character as its UTF-8
    bytes percent-encoded (3 characters a byte)."""
    return sum(1 if ord(c) < 0x80 else 3 * len(c.encode("utf-8", "surrogatepass")) for c in url)


def widget_link(url: str, mode: str | None) -> tuple[str | None, str | None]:
    """The URL a Telegram-format widget hands ``TelegramWidget.openLink`` for ``mode``, or the problem: https only (the
    runtime's rule), not a Telegram host (openLink refuses them), at most 256 characters as the runtime counts them,
    with the marker."""
    m = re.match(r"^https://([^/?#@\s:]+)", url or "", re.I)
    if not m:
        return None, "a widget's link is an https:// URL (tel:, mailto: and app schemes cannot open from a widget)"
    host = m.group(1).lower()
    if any(host == h or host.endswith("." + h) for h in TELEGRAM_HOSTS):
        return None, "a widget cannot open t.me / telegram.me links (the runtime refuses them)"
    marked = with_marker(url, mode)
    if runtime_length(marked) > MAX_WIDGET_LINK:
        return None, (f"the link is longer than {MAX_WIDGET_LINK} characters as the widget runtime counts them "
                      "(each non-ASCII character as its percent-encoded bytes)"
                      + (", with its open marker" if marked != url else ""))
    return marked, None


def card_link_url(url: str, mode: str | None) -> tuple[str | None, str | None, str | None]:
    """(the URL to store, the mode to store, problem) for a Hub or Home Screen card's ``{url, open}``. http(s) takes any
    mode (the URL gets the marker for older servers); another scheme opens in its app (open app or none)."""
    url = (url or "").strip()
    base, marked = split_marker(url)
    mode = mode or marked
    kind = scheme(base)
    if not kind:
        return None, None, "link.url is an absolute URL: https://…, or tel:, mailto:, an app's scheme with open: app"
    if kind in FORBIDDEN_SCHEMES:
        return None, None, f"link.url: {kind}: links cannot open from a card"
    if kind in ("http", "https"):
        if not re.match(r"^https?://[^/?#\s]+", base, re.I):
            return None, None, "link.url must be an http(s) address with a host"
        return with_marker(base, mode), mode, None
    if mode in ("in_app", "external"):
        return None, None, f"link.url: a {kind}: link opens in its app, not a browser: give open: app (or leave open out)"
    return base, "app", None


def strip_for_report(link: dict | None) -> dict | None:
    """A stored card link as the tools report it: the URL without the marker, the mode as ``open``."""
    if not isinstance(link, dict) or not link.get("url"):
        return link
    url, marked = split_marker(link["url"])
    out = dict(link)
    out["url"] = url
    mode = link.get("open") or marked
    if mode and mode != DEFAULT_OPEN:
        out["open"] = mode
    else:
        out.pop("open", None)
    return out


# The helper a custom Telegram-format widget gets when its HTML calls relay.openLink (relay_widget_post): the same call
# as in Relay's apps, made of TelegramWidget.openLink and the marker. It works in Telegram too (the marker is a
# fragment Telegram leaves alone).
OPEN_LINK_HELPER = (
    "<script>window.relay=window.relay||{};relay.openLink=function(u,o){var m=o&&o.open,T=window.TelegramWidget;"
    "u=String(u);var h=u.indexOf('#');if(h>=0&&m)u=u.slice(0,h)+u.slice(h).replace(/([#&])relay-open=[^&#]*$/,'');"
    "if(m==='external'||m==='app'){var i=u.indexOf('#');u+=(i<0?'#':i===u.length-1?'':'&')+'relay-open='+m}"
    "T&&T.openLink&&T.openLink(u)}</script>")
_CALLS_HELPER = re.compile(r"\brelay\s*\.\s*openLink\s*\(")


def add_open_link_helper(html: str) -> tuple[str, bool]:
    """``html`` with the relay.openLink helper before its first script when the widget calls it (and does not define
    it); (html, whether it was added)."""
    if not _CALLS_HELPER.search(html or "") or re.search(r"\brelay\s*\.\s*openLink\s*=", html):
        return html, False
    at = re.search(r"<script\b", html, re.I)
    if at is None:
        return OPEN_LINK_HELPER + html, True
    return html[:at.start()] + OPEN_LINK_HELPER + html[at.start():], True
