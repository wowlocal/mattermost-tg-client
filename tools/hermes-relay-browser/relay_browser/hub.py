"""relay_hub_* — small glanceable widgets in the person's Relay Hub (docs/relay-nav-activity-hub.md §5, server plugin
0.13.0).

The Hub is a pull-down panel of read-only tiles (half width × 96 pt, or full width × 96 pt) that bots place for a
person: a build's status, a delivery, the weather, the agent's current task. Each tile is Telegram-format widget HTML
whose values come from ``data`` (the runtime's ``publicData``, JSON ≤ 1024 bytes). The three templates (``stat``,
``progress``, ``list``) are rendered here to HTML that reads its values from ``publicData`` (which mirrors ``fields``),
so an update sends new ``fields`` only and the tile redraws without new HTML; Android draws the templates natively from
``fields``.

Tools (toolset ``relay_apps``):

- ``relay_hub_post(slug, title, template? + fields? | html? + data?, size?, sizes?, link?, visual?, live?, expires_in?,
  stale_after?, relevance?, after_removal?)``: ``POST /v1/hub/widgets`` (create, or replace the same slug).
- ``relay_hub_update(slug, fields? | data?, html?, template?, title?, size?, sizes?, link?, visual?, live?, expires_in?,
  stale_after?, relevance?)``: ``PATCH /v1/hub/widgets/{slug}``; ``fields`` are merged into the current ones (null drops a key).
- ``relay_hub_remove(slug)``: ``DELETE /v1/hub/widgets/{slug}``.
- ``relay_hub_list()``: ``GET /v1/hub?user_id=&channel_id=``: your widgets, whether the person muted you, the slugs they removed.

Live cards (server plugin 0.16.6, feature ``hub_live``; docs/relay-hub-live.md): ``live={app, widget, every?}`` names
an Apps widget of yours as the card's source. The person's phone runs it offscreen, the widget calls
``relay.widget.card(fields)``, and the card's fields (and ``checked_at``) come from those runs.

The picture: ``relay_widget_snapshot(hub=<slug>|"all")`` (snapshots.py).
"""

from __future__ import annotations

import json
import re
import time
import urllib.parse

from . import PLUGIN_ROOT, _credentials, _request, _schema, _target
from . import links

TOOLSET = "relay_apps"

TEMPLATES = ("stat", "progress", "list")
TONES = ("neutral", "ok", "warn", "bad", "info")
STATES = ("ok", "warn", "bad", "info")
TRENDS = ("up", "down", "flat")
SIZES = ("s", "m")
# The Hub's tiles on a 402 pt phone (§5.2): s = half width, m = full width; both 96 pt high.
TILE_POINTS = {"s": (171, 96), "m": (362, 96)}
MAX_HTML_BYTES = 32 * 1024
MAX_DATA_BYTES = 1024
MAX_RELEVANCE_BYTES = 8192  # a compiled relevance spec (plugin 0.13.1; 0.13.0 kept 2 KB of opaque hints)
MAX_SPARK = 12
MAX_STEPS = 6
MAX_ROWS = 4
# Home Screen cards (home_widgets.py, server plugin 0.18.0): lists of up to 8 rows, fields up to 2048 bytes.
HOME_MAX_ROWS = 8
HOME_MAX_FIELDS_BYTES = 2048
MAX_TITLE = 60
SLUG_RE = re.compile(r"^[a-z0-9-]{1,30}$")
# A data update within 2 s of the last one is refused (429): the tool waits once when the wait is this short.
RATE_WAIT_MAX_S = 2.5
OLD_PLUGIN = "the server's Relay plugin is older than 0.13.0 (no Hub): tell the person, or use an Apps widget"
# Live cards: how often the phone checks the source (server plugin 0.16.6: 300 s to 24 h, 900 by default).
LIVE_MIN_S, LIVE_MAX_S, LIVE_DEFAULT_S = 300, 24 * 3600, 900
OLD_PLUGIN_LIVE = ("the server's org.relaychat.browser plugin is older than 0.16.6 (no live Hub cards): update the "
                   "server plugin; until then keep the card current with relay_hub_update")

HUB_GUIDANCE = (
    "The Hub is a band of compact cards in Relay (pulled down on the chat list; a panel of the same cards elsewhere) of "
    "small read-only widgets you place for the person. Each shows as one card, the same on iOS and Android whatever its "
    "size: your optional visual, the title and one bold value line made from the template's fields: stat = value + "
    "unit (no space for %, ‰, °: \"64%\", \"128 мс\"; else value + caption), progress = current step · percent (the "
    "percent from the step when not given; neither: the eta), list = the first row's label · value +N; raw html = the "
    "title alone; caption, delta and tone are not text on the card. Short values go two to a row; a value too long "
    "for half the row takes the whole row, still one line. Keep titles about 18-20 characters; a value up to about "
    "2 × 14 Cyrillic or 2 × 16 Latin characters still reads whole (half a row holds about 20 Latin / 17 Cyrillic, 15 / "
    "13 with a visual); most important fact first, short is better, no prefix, the key number in the value line, one "
    "fact per card. visual (optional; no visual = no slot; there is no avatar, your name is in the card's menu): "
    "{icon: one emoji} when the topic is recognised by a picture (📦 parcel, ✈️ flight, ☀️ weather), {chart: spark} "
    "for a stat's trend (fields.spark), {chart: ring} for a progress percent (or a stat in %), {chart: bars} for a "
    "stat's spark or a list's numeric rows; drawn in the tone's colour; leave it out when the value says it all. "
    "(s = half width × 96 pt, m = full "
    "width × 96 pt only size the html picture relay_widget_snapshot shows.) Use it for something read at a glance, kept current "
    "by your updates, that has an end: a build or deploy status, a number that moves, a task's or a delivery's "
    "progress, the weather today, what you are working on now. Not for anything taller or interactive (that is an "
    "Apps widget, relay_app_push) or for the answer to this message (that is a chat widget or text). Never mirror an "
    "Apps widget into the Hub (a card backed by one with live is its compact projection, not a mirror). Live cards: "
    "for a value the phone can fetch itself (relay.fetch, or relay.browse in the person's session), give the card "
    "live={app, widget, every?}: an Apps widget of yours (widget-only is fine) that fetches on load and in "
    "relay.widget.onRefresh and calls relay.widget.card({...the card's template fields}); the person's phone runs it "
    "and the card shows its value with the time it was checked, and says when the site needs the person. A cron "
    "job with relay_hub_update only for sources only you can reach. The Hub never notifies: if the person must act, send a message as well. One widget per "
    "topic (its slug): update it (relay_hub_update) instead of posting again, and end it when it is over "
    "(expires_in, or relay_hub_remove when done). At most 2-3 widgets of yours unless the person asks for more "
    "(6 per bot is the hard limit). Prefer a template: stat {title, value, unit?, caption?, delta?, trend? up|down|flat, "
    "spark? (<= 12 numbers), tone?}, progress {title, steps? (<= 6 labels), current? (index), percent? 0-100, eta?, "
    "caption?, tone?}, list {title, rows: <= 4 of {label, value?, state? ok|warn|bad|info}}; tone is neutral, ok, warn, "
    "bad or info. Templates make the card's value line on both platforms, and an update sends "
    "only the changed fields. Raw html (Telegram-format widget HTML, values read from TelegramWidget.publicData = your "
    "data) only when no template fits; its card is its title only. Raw html must keep the picture's "
    "bottom-right corner clear (the last 30 px of the bottom 30 px of the 96 px tile): Relay draws your avatar there, "
    "so end the bottom line 30 px from the right. If a write answers muted: "
    "the person muted your Hub widgets (stored, not shown): do not post more or mention it unless they ask. "
    "removed_by_person: they removed that widget; do not bring it back unless they ask for it again (then "
    "after_removal: true). A tap opens link: your chat (default), {post}, {app, path?} or {url} (a web page opens in "
    "Relay's own browser; add open: 'external' only when the person asked for their browser, open: 'app' for a deep "
    "link into an installed app). To look at it, "
    "relay_widget_snapshot(hub=<slug>); never open anything on the phone to check it. "
    "Keep it true: update the same tile from verified status (the CI, the tracker, the person), never from your own "
    "estimate (an ETA that passed is not completion); while the template still fits, relay_hub_update its fields, and "
    "post the same slug again only when the template must change; remove it once the topic is done and the person "
    "knows. ")


# MARK: the templates' HTML (Telegram widget profile 1; values from publicData, which mirrors fields)
#
# Laid out for Telegram's native runtime (twidget, litehtml), checked on the device with hub_snapshot (2026-12-06):
# - every text is one absolutely placed line in a 96 px box (height: 100% resolves to the content's height there, and
#   box-sizing: border-box then cut the last ~18 px off: captions were clipped);
# - two texts on one line are two boxes whose widths the script sets from the texts' lengths (a float under
#   text-overflow draws over the text; a table's column widths set from script are not applied, and its rows sit
#   lower than placed);
# - nothing is measured in script (scrollWidth there is the box's width, not the text's).
# The same file renders the same in WebKit (the Mac fallback).

# Relay draws the bot's avatar over the tile's bottom-trailing corner (iOS RelayHubPanel: 18 pt, 8 pt from the right
# and bottom edges: x from width-26, y 70-88 of 96). Lines that reach into those rows end BADGE_INSET px from the right
# (26 + a 4 px gap), so they ellipsize before it.
BADGE_INSET = 30
BADGE_TOP = 70

_CSS = (
    ":root{--t:var(--tg-theme-text-color,#000);--h:var(--tg-theme-hint-color,#8a8a8e);--ok:#248a3d;--warn:#d68100;"
    "--bad:#d70015;--info:#007aff;--tr:rgba(128,128,128,.25)}"
    "@media(prefers-color-scheme:dark){html:not(.light){--t:var(--tg-theme-text-color,#fff);--h:var(--tg-theme-hint-color,#98989f);"
    "--ok:#30d158;--warn:#ff9f0a;--bad:#ff453a;--info:#0a84ff}}"
    "html.dark{--t:var(--tg-theme-text-color,#fff);--h:var(--tg-theme-hint-color,#98989f);--ok:#30d158;--warn:#ff9f0a;"
    "--bad:#ff453a;--info:#0a84ff}"
    "body{margin:0;-webkit-user-select:none;user-select:none}"
    ".w{position:relative;height:96px;overflow:hidden;font:13px/16px system-ui,sans-serif;color:var(--t);"
    "font-variant-numeric:tabular-nums}"
    ".r,.q{position:absolute;left:12px;right:12px;height:16px;line-height:16px;white-space:nowrap;overflow:hidden;"
    "text-overflow:ellipsis}"
    ".q{left:auto;width:0;text-align:right;font-size:12px;font-weight:600;color:var(--h)}"
    ".h{font-size:13px;font-weight:600;color:var(--h)}"
    ".c{font-size:12px;color:var(--h);right:" + str(BADGE_INSET) + "px}"
    "i{position:absolute;left:12px;display:none;width:7px;height:7px;border-radius:4px}"
)

_JS_COMMON = (
    "const TW=window.TelegramWidget,$=i=>document.getElementById(i),W=()=>Math.max(100,(innerWidth||171)-24),"
    "S=()=>(innerWidth||171)<300,str=v=>v==null?'':String(v),"
    "tn=t=>t=='ok'||t=='warn'||t=='bad'||t=='info'?t:'';"
    "function st(){try{const d=TW&&TW.publicData;return(typeof d=='string'?JSON.parse(d):d)||{}}catch(e){return{}}}"
    "function T(id,v){$(id).textContent=str(v)}"
    # A status dot before the line l (which then starts after it).
    "function dot(d,t,l){t=tn(t);$(d).style.display=t?'block':'none';if(t)$(d).style.background='var(--'+t+')';"
    "$(l).style.left=(t?24:12)+'px'}"
    # A short text r at the right of the line l: its width from its length (at most max of the line), l ends before it.
    # e: the line's right edge (12, or the badge's inset on the bottom rows).
    "function pair(l,r,v,fs,max,e){e=e||12;const s=str(v),w=s?Math.min(Math.ceil(s.length*fs*.62)+4,Math.floor(W()*max)):0;"
    "T(r,s);$(r).style.width=w+'px';$(r).style.right=e+'px';$(l).style.right=(e+(w?w+6:0))+'px'}"
    "function R(){const c=document.documentElement.classList,m=TW&&TW.colorScheme;c.toggle('dark',m=='dark');"
    "c.toggle('light',m=='light');draw(st())}"
)

_JS_BOOT = "if(TW){TW.onEvent('publicDataChanged',R);TW.onEvent('themeChanged',R)}R();TW&&TW.ready&&TW.ready()"

# stat: title (+ delta) | the value (+ the unit beside it when wide) and the spark | the caption (the unit first when
# small).
_STAT = (
    "<style>" + _CSS +
    "#k{top:13px}#t,#d{top:9px}"
    "#v{top:29px;height:34px;line-height:34px;font-weight:700;font-family:ui-rounded,system-ui,sans-serif}"
    "#u{font-size:14px;font-weight:600;color:var(--h)}#c{top:70px}"
    "svg{position:absolute;right:12px;top:33px;width:34%;height:26px;overflow:visible}"
    "@media(min-width:300px){svg{width:40%}}"
    "polyline{fill:none;stroke:var(--sc,var(--info));stroke-width:2;stroke-linejoin:round;stroke-linecap:round;"
    "vector-effect:non-scaling-stroke}"
    "</style>"
    "<div class=w><i id=k></i><div id=t class='r h'></div><div id=d class=q></div>"
    "<div id=v class=r><span id=vv></span><span id=u></span></div>"
    "<svg id=s viewBox='0 0 100 30' preserveAspectRatio=none><polyline id=p /></svg>"
    "<div id=c class='r c'></div></div>"
    "<script>" + _JS_COMMON +
    "function draw(f){T('t',f.title);dot('k',f.tone,'t');const t=tn(f.tone),"
    "tr={up:'\\u25B2 ',down:'\\u25BC ',flat:'\\u25B6 '}[f.trend]||'',dl=f.delta==null&&!tr?'':tr+str(f.delta);"
    "pair('t','d',dl,12,.45);$('d').style.color=t?'var(--'+t+')':'var(--h)';"
    "const n=(Array.isArray(f.spark)?f.spark:[]).map(Number).filter(x=>isFinite(x)).slice(-12),sp=n.length>1,"
    "small=S(),v=str(f.value),u=str(f.unit),s=$('s');s.style.display=sp?'block':'none';"
    "if(sp){const lo=Math.min(...n),hi=Math.max(...n),k=hi-lo||1;"
    "$('p').setAttribute('points',n.map((x,i)=>(i*100/(n.length-1)).toFixed(1)+','+(28-(x-lo)*26/k).toFixed(1)).join(' '));"
    "s.style.setProperty('--sc',t?'var(--'+t+')':'var(--info)')}"
    "const wide=!small&&u,room=W()*(sp?(small?.62:.56):1)-(wide?u.length*8+6:0),"
    "fs=Math.max(15,Math.min(28,Math.floor(room/Math.max(1,v.length*.62)))),e=$('v');"
    "e.style.fontSize=fs+'px';e.style.right=(sp?Math.round(W()*(small?.38:.44))+12:12)+'px';"
    "T('vv',v);T('u',wide?' '+u:'');"
    "T('c',[small?u:'',str(f.caption)].filter(x=>x).join(' \\u00B7 '))}" + _JS_BOOT + "</script>"
)

# progress: title (+ eta when wide) | the step or the percent, and the eta (small) or the counter | the bar | caption.
_PROGRESS = (
    "<style>" + _CSS +
    "#k{top:13px}#t,#e{top:9px}#v{top:29px;height:24px;line-height:24px;font-size:20px;font-weight:700}"
    "#n{top:33px}#c{top:70px}"
    "#g{position:absolute;left:12px;right:12px;top:59px;height:5px}"
    "#g span{position:absolute;top:0;height:5px;border-radius:3px;background:var(--tr)}"
    "#g span.f{background:var(--pc,var(--info))}"
    "</style>"
    "<div class=w><i id=k></i><div id=t class='r h'></div><div id=e class=q></div>"
    "<div id=v class=r></div><div id=n class=q></div>"
    "<div id=g></div><div id=c class='r c'></div></div>"
    "<script>" + _JS_COMMON +
    "function bar(g,l,w,f){const s=document.createElement('span');s.style.left=l+'px';s.style.width=Math.max(0,w)+'px';"
    "if(f)s.className='f';g.appendChild(s)}"
    "function draw(f){T('t',f.title);dot('k',f.tone,'t');T('c',f.caption);const t=tn(f.tone),small=S(),g=$('g'),"
    "steps=Array.isArray(f.steps)?f.steps.slice(0,6):[],p=Number(f.percent),hasP=f.percent!=null&&isFinite(p);"
    "let v='',cnt='';if(steps.length){const c=Math.max(0,Math.min(steps.length-1,Number(f.current)||0));"
    "v=steps[c];cnt=hasP?Math.round(p)+'%':(c+1)+'/'+steps.length}else if(hasP)v=Math.round(p)+'%';"
    "T('v',v);pair('t','e',small?'':f.eta,12,.45);pair('v','n',small?(str(f.eta)||cnt):cnt,12,.55);"
    "g.textContent='';g.style.setProperty('--pc',t?'var(--'+t+')':'var(--info)');g.style.display=steps.length||hasP?'block':'none';"
    "const w=W();if(steps.length){const n=steps.length,sw=(w-3*(n-1))/n,c=Math.max(0,Math.min(n-1,Number(f.current)||0));"
    "steps.forEach((_,i)=>bar(g,Math.round(i*(sw+3)),Math.round(sw),i<=c))}"
    "else if(hasP){bar(g,0,w,false);bar(g,0,Math.round(w*Math.max(0,Math.min(100,p))/100),true)}}" + _JS_BOOT + "</script>"
)

# list: title | up to four rows of a status dot, a label and a value. Every value ends BADGE_INSET px from the right
# (rows 3-4 reach the avatar's rows; rows 1-2 follow so the value column stays one straight edge).
_ROW_TOPS = (27, 43, 59, 75)
_LIST = (
    "<style>" + _CSS +
    "#k{top:12px}#t{top:8px}.l{font-size:12.5px}.l~i{width:6px;height:6px;border-radius:3px}"
    + "".join(f"#a{n},#b{n}{{top:{top}px}}#i{n}{{top:{top + 5}px}}" for n, top in enumerate(_ROW_TOPS)) +
    "</style>"
    "<div class=w><i id=k></i><div id=t class='r h'></div>"
    + "".join(f"<div id=a{n} class='r l'></div><i id=i{n}></i><div id=b{n} class=q></div>" for n in range(len(_ROW_TOPS))) +
    "</div>"
    "<script>" + _JS_COMMON +
    "function draw(f){T('t',f.title);dot('k',f.tone,'t');const rows=(Array.isArray(f.rows)?f.rows:[]).slice(0,4);"
    "for(let n=0;n<4;n++){const r=rows[n]||{};T('a'+n,r.label);dot('i'+n,r.state,'a'+n);pair('a'+n,'b'+n,r.value,12,.45," + str(BADGE_INSET) + ")}}"
    + _JS_BOOT + "</script>"
)

TEMPLATE_HTML = {"stat": _STAT, "progress": _PROGRESS, "list": _LIST}


def render_template(template: str) -> str:
    """The template's widget HTML. It is the same for every widget of that template (the values come from
    publicData), so a fields update never needs new HTML; only a change of template does."""
    if template not in TEMPLATE_HTML:
        raise ValueError(f"template is one of {', '.join(TEMPLATES)}")
    return TEMPLATE_HTML[template]


# MARK: lenient arguments


def _json_arg(value):
    """A JSON object/list passed as a string is decoded; anything else is returned as is."""
    if isinstance(value, str):
        text = value.strip()
        if text[:1] in ("{", "["):
            try:
                return json.loads(text)
            except ValueError:
                return value
    return value


def compact(value) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def utf8_len(text: str) -> int:
    return len(text.encode("utf-8", "surrogatepass"))


_DURATION = re.compile(r"^\s*(\d+(?:\.\d+)?)\s*(s|sec|secs|seconds?|m|min|mins|minutes?|h|hr|hrs|hours?|d|days?|w|weeks?)?\s*$", re.I)
_UNIT_S = {"s": 1, "m": 60, "h": 3600, "d": 86400, "w": 604800}


def parse_duration(value, name: str) -> tuple[int | None, str | None]:
    """Seconds from a number or a string like "90", "45m", "2h", "1d"; None when absent."""
    if value is None or value == "":
        return None, None
    if isinstance(value, bool):
        return None, f"{name} is seconds (or like 30m, 2h, 1d)"
    if isinstance(value, (int, float)):
        seconds = int(value)
    else:
        match = _DURATION.match(str(value))
        if not match:
            return None, f"{name} is seconds (or like 30m, 2h, 1d), not {value!r}"
        unit = (match.group(2) or "s").lower()[0]
        seconds = int(float(match.group(1)) * _UNIT_S[unit])
    if seconds < 0:
        return None, f"{name} cannot be negative"
    return seconds, None


def parse_size(value) -> tuple[str | None, str | None]:
    if value in (None, ""):
        return None, None
    size = str(value).strip().lower()
    size = {"small": "s", "half": "s", "medium": "m", "wide": "m", "full": "m"}.get(size, size)
    if size not in SIZES:
        return None, "size is s (half width) or m (full width)"
    return size, None


def parse_sizes(value) -> tuple[list | None, str | None]:
    if value in (None, ""):
        return None, None
    value = _json_arg(value)
    items = value if isinstance(value, list) else str(value).replace(",", " ").split()
    out = []
    for item in items:
        size, problem = parse_size(item)
        if problem:
            return None, "sizes are s and/or m"
        if size and size not in out:
            out.append(size)
    return out or None, None


def parse_link(value) -> tuple[dict | None, str | None]:
    """{chat: true} | {post} | {app, path?} | {url, open?}; also "chat", a URL, "post:<id>", "app:<id>[/path]".

    open (links.py): in_app (default, Relay's browser), external (the system browser) or app (a deep link into another
    app). An https URL with external or app also carries it in its fragment, for a server plugin before 0.23; a URL
    that is not http(s) (tel:, mailto:, an app's scheme) opens in its app."""
    if value in (None, ""):
        return None, None
    value = _json_arg(value)
    if isinstance(value, dict):
        out = {k: value[k] for k in ("chat", "post", "app", "path", "url") if value.get(k) not in (None, "", False)}
        mode, problem = links.parse_open(value.get("open"))
        if problem:
            return None, f"link.{problem}"
        if mode and "url" not in out:
            return None, "link.open goes with link.url"
        if "url" in out:
            url, mode, problem = links.card_link_url(str(out["url"]), mode)
            if problem:
                return None, problem
            out["url"] = url
            if mode and mode != links.DEFAULT_OPEN:
                out["open"] = mode
        return out or {"chat": True}, None
    text = str(value).strip()
    if text.lower() in ("chat", "dm", "this chat"):
        return {"chat": True}, None
    kind, _, rest = text.partition(":")
    if kind == "post" and rest:
        return {"post": rest.strip()}, None
    if kind == "app" and rest and not rest.startswith("//"):
        app, slash, path = rest.strip().partition("/")
        return ({"app": app, "path": "/" + path} if slash else {"app": app}), None
    if links.scheme(text):
        return parse_link({"url": text})
    return None, ("link is chat (default), a URL, post:<post id>, app:<app id>[/path], or "
                  "{chat|post|app,path|url, open?}")


# The card's visual (server plugin 0.16.4): a chart drawn on the device from these templates' fields.
VISUAL_CHARTS = {"spark": ("stat",), "bars": ("stat", "list"), "ring": ("progress", "stat")}
VISUAL_SHAPE = ('visual is {"icon": "<one emoji>"}, {"chart": "spark" | "bars" | "ring"}, the shorthand "spark", '
                '"bars", "ring" or an emoji, or null / "none" to drop it')
CLEAR = object()


def parse_visual(value) -> tuple[object, str | None]:
    """The card's visual: {icon} | {chart}; CLEAR for null / "none"; None when absent; or the problem."""
    if value is None:
        return None, None
    if isinstance(value, str) and value.strip().lower() in ("", "none", "null", "off"):
        return (CLEAR if value.strip() else None), None
    value = _json_arg(value)
    if isinstance(value, str):
        text = value.strip()
        value = {"chart": text.lower()} if text.lower() in VISUAL_CHARTS else {"icon": text}
    if not isinstance(value, dict) or len(value) != 1:
        return None, VISUAL_SHAPE
    if "icon" in value:
        icon = str(value["icon"] or "").strip()
        keycap = "\u20e3" in icon  # 1️⃣: a digit, then U+FE0F U+20E3
        if (not icon or len(icon) > 8 or re.search(r"[A-Za-z]", icon) or (not keycap and re.search(r"[0-9]", icon))
                or any(ch.isalpha() and not 0x2100 <= ord(ch) <= 0x214F for ch in icon)):
            return None, "visual.icon is one emoji or symbol (at most 8 code points), not text"
        return {"icon": icon}, None
    if "chart" in value:
        chart = str(value["chart"] or "").strip().lower()
        if chart not in VISUAL_CHARTS:
            return None, "visual.chart is spark, bars or ring"
        return {"chart": chart}, None
    return None, VISUAL_SHAPE


def _check_visual(visual, template: str | None) -> str | None:
    if isinstance(visual, dict) and "chart" in visual and template not in VISUAL_CHARTS[visual["chart"]]:
        need = " or ".join(VISUAL_CHARTS[visual["chart"]])
        return (f'visual {{"chart": "{visual["chart"]}"}} is drawn from the {need} template\'s fields '
                f'(this widget is {template or "raw html"}): use an icon, another chart, or none')
    return None


def _number(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return value
    try:
        text = str(value).strip().replace(",", ".")
        return float(text) if "." in text else int(text)
    except (TypeError, ValueError):
        return None


def infer_template(fields: dict) -> str | None:
    if not isinstance(fields, dict):
        return None
    if "rows" in fields:
        return "list"
    if "steps" in fields or "percent" in fields or "current" in fields or "eta" in fields:
        return "progress"
    if "value" in fields:
        return "stat"
    return None


def _row(item) -> dict | None:
    if isinstance(item, dict):
        out = {k: item[k] for k in ("label", "value", "state") if item.get(k) not in (None, "")}
        return out if out.get("label") not in (None, "") else None
    if isinstance(item, (list, tuple)) and item:
        out = {"label": str(item[0])}
        if len(item) > 1 and item[1] not in (None, ""):
            out["value"] = item[1]
        if len(item) > 2 and item[2]:
            out["state"] = str(item[2])
        return out
    if isinstance(item, str) and item.strip():
        label, sep, value = item.partition(":")
        return {"label": label.strip(), "value": value.strip()} if sep and value.strip() else {"label": item.strip()}
    return None


def normalize_fields(template: str, fields, title: str | None = None, *, home: bool = False) -> tuple[dict | None, str | None]:
    """The template's fields, cleaned (numbers from numeric strings, the title filled in from the widget's) and
    checked against the caps (spark <= 12, steps <= 6, rows <= 4, <= 1024 bytes as JSON); or the problem.

    home: a Home Screen card's fields (home_widgets.py; server plugin 0.18.0): also the note and scoreboard templates,
    lists of up to 8 rows (none is fine), at most 2048 bytes, and the title is not filled in (the card's is the
    default)."""
    if home and template in ("note", "scoreboard"):
        from .home_widgets import normalize_home_fields
        return normalize_home_fields(template, fields)
    fields = _json_arg(fields)
    if not isinstance(fields, dict):
        return None, "fields is an object (the template's values)"
    f = {k: v for k, v in fields.items() if v is not None}
    max_rows = HOME_MAX_ROWS if home else MAX_ROWS
    if title and not home and not f.get("title"):
        f["title"] = title
    tone = f.get("tone")
    if tone is not None:
        tone = str(tone).strip().lower()
        if tone not in TONES:
            return None, "tone is " + ", ".join(TONES)
        f["tone"] = tone
    for key in ("title", "unit", "caption", "eta"):
        if key in f and not isinstance(f[key], str):
            f[key] = str(f[key])
    if template == "stat":
        if f.get("value") in (None, ""):
            return None, "a stat needs fields.value (the number or short text shown big)"
        if not isinstance(f["value"], (str, int, float)) or isinstance(f["value"], bool):
            f["value"] = str(f["value"])
        if "delta" in f and not isinstance(f["delta"], (str, int, float)):
            f["delta"] = str(f["delta"])
        if "trend" in f:
            trend = str(f["trend"]).strip().lower()
            if trend not in TRENDS:
                return None, "trend is up, down or flat"
            f["trend"] = trend
        if "spark" in f:
            spark = _json_arg(f["spark"])
            if isinstance(spark, str):
                spark = spark.replace(",", " ").split()
            if not isinstance(spark, list):
                return None, "spark is a list of up to 12 numbers"
            numbers = [_number(x) for x in spark]
            if any(n is None for n in numbers):
                return None, "spark is a list of numbers"
            if len(numbers) > MAX_SPARK:
                return None, f"spark has {len(numbers)} numbers; at most {MAX_SPARK} (keep the newest)"
            f["spark"] = numbers
    elif template == "progress":
        if "steps" in f:
            steps = _json_arg(f["steps"])
            if isinstance(steps, str):
                steps = [s.strip() for s in re.split(r"[,>→|]", steps) if s.strip()]
            if not isinstance(steps, list):
                return None, "steps is a list of up to 6 short labels"
            if len(steps) > MAX_STEPS:
                return None, f"steps has {len(steps)} labels; at most {MAX_STEPS}"
            f["steps"] = [str(s) for s in steps]
        if "current" in f:
            current = _number(f["current"])
            if not isinstance(current, int) and not (isinstance(current, float) and current.is_integer()):
                return None, "current is the index of the current step (0 for the first)"
            current = int(current)
            if current < 0 or (f.get("steps") and current >= len(f["steps"])):
                return None, f"current is 0 to {len(f.get('steps') or [1]) - 1} (an index into steps)"
            f["current"] = current
        if "percent" in f:
            percent = f["percent"]
            if isinstance(percent, str):
                percent = percent.strip().rstrip("%")
            percent = _number(percent)
            if percent is None or not 0 <= percent <= 100:
                return None, "percent is a number from 0 to 100"
            f["percent"] = percent
    elif template == "list":
        rows = _json_arg(f.get("rows"))
        if isinstance(rows, dict):
            rows = [{"label": k, "value": v} for k, v in rows.items()]
        if not isinstance(rows, list) or (not rows and not home):
            return None, f"a list needs fields.rows: up to {max_rows} of {{label, value?, state? ok|warn|bad|info}}"
        if len(rows) > max_rows:
            return None, f"rows has {len(rows)} rows; at most {max_rows} (show the most important, or a stat with a caption)"
        out = []
        for index, item in enumerate(rows):
            row = _row(item)
            if row is None:
                return None, f"rows[{index}] needs a label"
            row["label"] = str(row["label"])
            if "value" in row and not isinstance(row["value"], (str, int, float)):
                row["value"] = str(row["value"])
            if "state" in row:
                state = str(row["state"]).strip().lower()
                if state not in STATES:
                    return None, f"rows[{index}].state is ok, warn, bad or info"
                row["state"] = state
            out.append(row)
        f["rows"] = out
    else:
        return None, ("template is stat, progress, list, note or scoreboard" if home else "template is stat, progress or list")
    limit = HOME_MAX_FIELDS_BYTES if home else MAX_DATA_BYTES
    size = utf8_len(compact(f))
    if size > limit:
        return None, f"fields are {size} bytes as JSON; at most {limit} (shorten labels and captions)"
    return f, None


def _data_arg(value) -> tuple[object, str | None]:
    value = _json_arg(value)
    size = utf8_len(compact(value))
    if size > MAX_DATA_BYTES:
        return None, f"data is {size} bytes as JSON; at most {MAX_DATA_BYTES}"
    return value, None


def _relevance_arg(value) -> tuple[dict | None, str | None]:
    """A relevance spec (rules or a recipe, as in relay_relevance; skills/relay/references/relevance.md), compiled here:
    the Hub record carries the compiled spec, which every device evaluates. An already compiled spec passes."""
    value = _json_arg(value)
    if not isinstance(value, dict):
        return None, "relevance is a spec object: {\"rules\": [...], \"otherwise\": {...}} or {\"recipe\": ...}"
    from .relevance import compile_for_hub
    compiled, problem = compile_for_hub(value)
    if problem:
        return None, problem
    if utf8_len(compact(compiled)) > MAX_RELEVANCE_BYTES:
        return None, f"the compiled relevance is over {MAX_RELEVANCE_BYTES} bytes: fewer or shorter rules"
    return compiled, None


def _meta_args(args: dict, payload: dict) -> str | None:
    """title, size, sizes, link, stale_after, expires_in / expires_at, relevance into the payload; the problem."""
    if args.get("title") not in (None, ""):
        title = " ".join(str(args["title"]).split())
        if len(title) > MAX_TITLE:
            return f"title is at most {MAX_TITLE} characters"
        payload["title"] = title
    size, problem = parse_size(args.get("size"))
    if problem:
        return problem
    if size:
        payload["size"] = size
    sizes, problem = parse_sizes(args.get("sizes"))
    if problem:
        return problem
    if sizes:
        payload["sizes"] = sizes
        if size and size not in sizes:
            return "size must be one of sizes"
    link, problem = parse_link(args.get("link"))
    if problem:
        return problem
    if link:
        payload["link"] = link
    stale, problem = parse_duration(args.get("stale_after"), "stale_after")
    if problem:
        return problem
    if stale is not None:
        payload["stale_after"] = stale
    expires, problem = parse_duration(args.get("expires_in"), "expires_in")
    if problem:
        return problem
    if expires is not None:
        payload["expires_in"] = expires
    if args.get("expires_at") not in (None, ""):
        at = _number(args["expires_at"])
        if at is None:
            return "expires_at is ms since 1970 (prefer expires_in)"
        payload["expires_at"] = int(at if at > 1e11 else at * 1000)
    if args.get("relevance") not in (None, ""):
        relevance, problem = _relevance_arg(args["relevance"])
        if problem:
            return problem
        payload["relevance"] = relevance
    if "visual" in args:
        visual, problem = parse_visual(args["visual"])
        if problem:
            return problem
        if visual is CLEAR:
            payload["visual"] = None
        elif visual is not None:
            payload["visual"] = visual
    return None


LIVE_SHAPE = ('live is {"app": "<your app id>", "widget": "<its widget id in relay.json>", "every": "15m"} (every: '
              '5m to 24h, default 15m), the shorthand "<app>/<widget>", or null / "none" to unbind it')


def parse_live(value) -> tuple[object, str | None]:
    """A live card's source {app, widget, every?} (every: seconds, or "15m", "1h"); CLEAR for null / "none"; None when
    absent; or the problem."""
    if value is None:
        return None, None
    if isinstance(value, str) and value.strip().lower() in ("", "none", "null", "off", "false"):
        return (CLEAR if value.strip() else None), None
    value = _json_arg(value)
    if isinstance(value, str):
        app, sep, widget = value.strip().partition("/")
        if not sep:
            app, sep, widget = value.strip().partition(":")
        value = {"app": app, "widget": widget} if sep else None
    if not isinstance(value, dict):
        return None, LIVE_SHAPE
    app = str(value.get("app") or "").strip()
    widget = str(value.get("widget") or "").strip()
    if not app or not widget or re.search(r"[/:\s]", app) or len(app) > 64:
        return None, LIVE_SHAPE
    if not SLUG_RE.match(widget):
        return None, "live.widget is a widget id from the app's relay.json (1-30 of a-z, 0-9, -)"
    out = {"app": app, "widget": widget}
    every, problem = parse_duration(value.get("every"), "live.every")
    if problem:
        return None, problem
    if every is not None:
        if not LIVE_MIN_S <= every <= LIVE_MAX_S:
            return None, "live.every is how often the phone checks the source: 5m to 24h (default 15m)"
        out["every"] = every
    return out, None


def _live_hint(live: dict) -> str:
    return (f"Live: the card shows your fields until a phone runs the widget {live.get('widget')} of the app "
            f"{live.get('app')}, which must call relay.widget.card({{...the card's template fields}}) on load and in "
            "relay.widget.onRefresh (guard it: relay.widget.card && relay.widget.card(...), older Relay builds lack it). "
            "relay_hub_list shows when a phone last checked it (checked_at).")


def _slug(args: dict) -> tuple[str | None, str | None]:
    raw = str(args.get("slug") or "").strip().lower()
    slug = re.sub(r"[^a-z0-9-]+", "-", raw).strip("-")[:30]
    if not slug or not SLUG_RE.match(slug):
        return None, "slug is the widget's id for its topic (1-30 of a-z, 0-9, -), e.g. build, delivery, weather"
    return slug, None


def build_post(args: dict) -> tuple[dict | None, str | None]:
    """The POST /v1/hub/widgets body (without user_id / channel_id) from the tool's arguments, or the problem."""
    args = dict(args or {})
    slug, problem = _slug(args)
    if problem:
        return None, problem
    title = " ".join(str(args.get("title") or "").split())
    if not title:
        return None, "title is required: what the widget is about (also what Android shows for raw html)"
    payload: dict = {"slug": slug, "title": title}
    template = str(args.get("template") or "").strip().lower() or None
    fields = _json_arg(args.get("fields"))
    html = args.get("html")
    if html and template:
        return None, "give a template with fields, or raw html with data, not both"
    if html and fields is not None:
        return None, "fields go with a template (stat, progress or list); raw html takes data"
    if template and args.get("data") is not None:
        return None, "a template widget's values are its fields (data is for raw html): send fields"
    if not html and not template and fields is not None:
        template = infer_template(fields)
        if not template:
            return None, "fields need a template: stat, progress or list"
    if template:
        if template not in TEMPLATES:
            return None, "template is stat, progress or list"
        if fields is None:
            return None, f"the {template} template needs fields"
        fields, problem = normalize_fields(template, fields, title)
        if problem:
            return None, problem
        payload.update({"template": template, "fields": fields, "html": render_template(template)})
    elif html:
        html = str(html)
        if utf8_len(html) > MAX_HTML_BYTES:
            return None, f"html is {utf8_len(html)} bytes; at most {MAX_HTML_BYTES}"
        payload["html"] = html
        if args.get("data") is not None:
            data, problem = _data_arg(args["data"])
            if problem:
                return None, problem
            payload["data"] = data
    else:
        return None, "give template + fields (preferred: stat, progress or list) or html + data"
    problem = _meta_args(args, payload)
    if problem:
        return None, problem
    if payload.get("visual") is None:
        payload.pop("visual", None)  # a new widget without a visual simply has none
    problem = _check_visual(payload.get("visual"), template)
    if problem:
        return None, problem
    live, problem = parse_live(args.get("live"))
    if problem:
        return None, problem
    if isinstance(live, dict):
        if not template:
            return None, ("live needs a template card (stat, progress or list): the source widget writes its fields, "
                          "raw html has none")
        payload["live"] = live
    if "size" not in payload and "sizes" not in payload:
        payload["size"] = "m" if template == "list" else "s"
        payload["sizes"] = ["s", "m"]
    if args.get("after_removal"):
        payload["after_removal"] = True
    return payload, None


def build_update(args: dict, current: dict | None) -> tuple[dict | None, str | None]:
    """The PATCH body (without user_id / channel_id): fields merged into the widget's current ones (a key set to null
    is dropped), new html only when the template changes; or the problem."""
    args = dict(args or {})
    current = current or {}
    payload: dict = {}
    template = str(args.get("template") or "").strip().lower() or None
    current_template = current.get("template") or None
    fields = _json_arg(args.get("fields"))
    if template and template not in TEMPLATES:
        return None, "template is stat, progress or list"
    if args.get("html") and fields is not None and not template:
        return None, "fields go with a template; raw html takes data"
    if args.get("data") is not None and not args.get("html") and (template or current_template):
        # A template widget's values are its fields (Android draws them; iOS reads them as publicData).
        if fields is not None:
            return None, "give fields (template widgets) or data (raw html widgets), not both"
        data = _json_arg(args.get("data"))
        if not isinstance(data, dict):
            return None, "this is a template widget: send fields (an object of the keys that change), not data"
        fields = data
        args.pop("data")
    title_arg = " ".join(str(args.get("title") or "").split())
    if title_arg and (template or current_template) and not args.get("html"):
        # The tile draws fields.title: a new title changes it too, unless fields.title is given.
        fields = dict(fields or {})
        fields.setdefault("title", title_arg)
    if args.get("html"):
        if template:
            return None, "give a template with fields, or raw html, not both"
        html = str(args["html"])
        if utf8_len(html) > MAX_HTML_BYTES:
            return None, f"html is {utf8_len(html)} bytes; at most {MAX_HTML_BYTES}"
        payload["html"] = html
        if current_template:
            payload["template"] = ""  # raw html from now on
            current_template = None
    if fields is not None:
        if not isinstance(fields, dict):
            return None, "fields is an object (only the keys you change; null drops one)"
        use = template or current_template or infer_template(fields)
        if not use:
            return None, "this widget has no template (raw html): send data instead of fields, or a template"
        base = dict(current.get("fields") or {}) if use == current_template else {}
        for key, value in fields.items():
            if value is None:
                base.pop(key, None)
            else:
                base[key] = value
        merged, problem = normalize_fields(use, base, args.get("title") or current.get("title"))
        if problem:
            return None, problem
        payload["fields"] = merged
        if use != current_template:
            payload["template"] = use
            payload["html"] = render_template(use)
    elif template and template != current_template:
        return None, f"changing to the {template} template needs its fields"
    if args.get("data") is not None:
        if fields is not None:
            return None, "give fields (template widgets) or data (raw html widgets), not both"
        data, problem = _data_arg(args["data"])
        if problem:
            return None, problem
        payload["data"] = data
    problem = _meta_args(args, payload)
    if problem:
        return None, problem
    final_template = payload.get("template", current.get("template")) or None
    if payload.get("visual") is not None:
        problem = _check_visual(payload["visual"], final_template)
        if problem:
            return None, problem
    elif "visual" not in payload and final_template != (current.get("template") or None) and _check_visual(current.get("visual"), final_template):
        payload["visual"] = None  # the new template cannot draw the old chart: drop it rather than show nothing
    if "relevance" in args and (args["relevance"] is None or str(args["relevance"]).strip().lower() in ("null", "none")):
        payload["relevance"] = None  # drop the widget's relevance: always a candidate again
    if "live" in args:
        live, problem = parse_live(args["live"])
        if problem:
            return None, problem
        if live is CLEAR or args["live"] is None:
            payload["live"] = None  # unbind (null or "none"): the card keeps its last fields and is static again
        elif isinstance(live, dict):
            if not final_template:
                return None, ("live needs a template card (stat, progress or list): the source widget writes its "
                              "fields, raw html has none")
            payload["live"] = live
    if not payload:
        return None, "nothing to change: give fields (or data), or title, size, link, visual, live, expires_in, stale_after"
    return payload, None


# MARK: the plugin


def _ctx():
    user, channel, error = _target()
    if error:
        return None, {"ok": False, "error": "no_client", "detail": error}
    base, token = _credentials()
    if not base or not token:
        return None, {"ok": False, "error": "not_configured", "detail": "MATTERMOST_URL / MATTERMOST_TOKEN are not set"}
    return (base, token, user, channel), None


def _error(status: int, body: dict, slug: str | None = None) -> dict:
    """A refusal as the model should read it."""
    body = body if isinstance(body, dict) else {}
    code = body.get("error") or (f"http_{status}" if status else "request_failed")
    out = {"ok": False, "status": status, "error": code, "detail": body.get("detail", "")}
    if status == 404 and body.get("detail") in (None, "", "unknown route"):
        return {"ok": False, "error": "not_supported", "detail": OLD_PLUGIN}
    if code == "removed_by_person":
        out["removed_until"] = body.get("removed_until")
        out["detail"] = ("The person removed this widget from their Hub. Do not post it again or mention it unless they "
                         "ask for it; if they did ask, call relay_hub_post again with after_removal: true.")
    elif code == "hub_full":
        out["your_slugs"] = body.get("slugs") or []
        out["detail"] = (body.get("detail") or "the Hub is full") + (
            ". Update one of your widgets (relay_hub_update) or remove one that is over (relay_hub_remove); "
            "keep to 2-3 widgets unless the person asks for more.")
    elif code == "rate_limited":
        out["retry_after"] = body.get("retry_after")
        out["detail"] = ("At most one data update per 2 s per widget: send only the newest value, after retry_after "
                         "seconds (the Hub is read at a glance; skip intermediate values).")
    elif code == "stale":
        out["data_rev"] = body.get("data_rev")
    elif code == "hub_widget_not_found":
        out["detail"] = f"you have no Hub widget {slug or ''} for this person: relay_hub_post it first (relay_hub_list shows yours)"
    elif code == "bot_not_allowed":
        out["detail"] = "this server does not let you place widgets (its WidgetBots setting); tell the person"
    elif code == "unknown_app":
        out["detail"] = ((body.get("detail") or "live.app is not one of your apps") +
                         ". The card's source is an app you made for this person (relay_app_list shows them).")
    elif code == "unknown_widget":
        out["widgets"] = body.get("widgets") or []
        out["detail"] = ((body.get("detail") or "the app has no such widget") +
                         ". Use one of its widget ids, or add the widget to relay.json and relay_app_push first.")
    return out


# The server plugin's features (GET /v2/config), per server: a feature it has is remembered for a few minutes; one it
# lacks is asked again next time (the server plugin may have been updated meanwhile).
FEATURES_TTL_S = 300.0
_FEATURES: dict[str, float] = {}


def _server_has(base: str, token: str, feature: str) -> tuple[bool, str]:
    """(True, "") when the server plugin lists the feature; else (False, why). An unreachable server is a no: an older
    plugin would drop the field silently."""
    key = base + " " + feature
    at = _FEATURES.get(key)
    if at is not None and time.monotonic() - at < FEATURES_TTL_S:
        return True, ""
    status, config = _request("GET", f"{base}{PLUGIN_ROOT}/v2/config", token, None, 10)
    features = config.get("features") if status == 200 and isinstance(config, dict) else None
    if isinstance(features, list) and feature in features:
        _FEATURES[key] = time.monotonic()
        return True, ""
    if status == 200 or status == 404:
        return False, ""
    return False, f"could not read the server plugin's features (/v2/config: {'no answer' if not status else f'HTTP {status}'}); try again"


def _live_refusal(base: str, token: str) -> dict | None:
    ok, why = _server_has(base, token, "hub_live")
    if ok:
        return None
    if why:
        return {"ok": False, "error": "server_unreachable", "detail": why + " (live cards need server plugin 0.16.6)"}
    return {"ok": False, "error": "not_supported", "detail": OLD_PLUGIN_LIVE}


def _with_rate_retry(send) -> tuple[int, dict]:
    """send() once more after a short 429 (the 2 s coalescing): the newest value goes through."""
    status, body = send()
    if status == 429 and isinstance(body, dict):
        wait = body.get("retry_after")
        try:
            wait = float(wait)
        except (TypeError, ValueError):
            wait = None
        if wait is not None and 0 <= wait <= RATE_WAIT_MAX_S:
            time.sleep(wait + 0.05)
            status, body = send()
    return status, body


def _written(body: dict, extra: dict | None = None) -> dict:
    widget = body.get("widget") or {}
    out = {"ok": True, "id": widget.get("id"), "slug": widget.get("slug"), "visible": body.get("visible"),
           "muted": body.get("muted"), "data_rev": widget.get("data_rev"), "html_rev": widget.get("html_rev"),
           "size": widget.get("size")}
    if widget.get("template"):
        out["template"] = widget["template"]
    if widget.get("expires_at"):
        out["expires_at"] = widget["expires_at"]
    if widget.get("live"):
        out["live"] = widget["live"]
    if body.get("warning"):
        out["warning"] = body["warning"]
    if extra:
        out.update(extra)
    if body.get("muted"):
        out["note"] = ("The person muted your Hub widgets: this is stored but not shown. Do not post more or mention it "
                       "unless they ask.")
    elif body.get("not_modified"):
        out["note"] = "nothing changed (the same values)"
    return out


def _shows_now(out: dict, widget: dict, ctx) -> None:
    """``visible`` that tells the truth about the widget's own relevance rules (owner report 2026-12-21: a rain card
    with ``otherwise: hide`` answered ``visible: true`` while it was dry). The server only says "stored, not muted, not
    expired"; the devices decide with the spec. Here the compiled spec runs against the stored data at the server's
    clock, in the zone of the person's most recent device, as the devices will (relevance SPEC §4: a hide hides with
    Smart Hub on or off). Inputs only a device has (place, the person's choices) can still differ."""
    spec = widget.get("relevance")
    if not isinstance(spec, dict) or spec.get("v") != 1:
        return
    try:
        from .relex import evaluate
        base, token, user, _ = ctx
        status, rel = _request("GET", f"{base}{PLUGIN_ROOT}/v1/relevance?user_id={urllib.parse.quote(user)}", token, None, 10)
        devices = sorted(((rel or {}).get("devices") or []) if status == 200 and isinstance(rel, dict) else [],
                         key=lambda d: -float(d.get("reported_at") or 0))
        latest = devices[0] if devices else {}
        if isinstance(latest.get("device"), dict):  # the person's route nests it; the bot's (?user_id=) is flat
            latest = latest["device"]
        device = {k: latest.get(k) for k in ("form", "platform") if latest.get(k)} or {"form": "phone", "platform": "ios"}
        data = widget.get("data") if isinstance(widget.get("data"), dict) else {}
        at = float(widget.get("updated_at") or 0) or None
        v = evaluate(spec, {"surface": "hub", "device": device, "tz": latest.get("tz") or "Europe/Moscow",
                            "now": time.time() * 1000, "data": data, "dataUpdated": {k: at for k in data} if at else {},
                            "state": {}, "events": []})
    except Exception as e:  # never fail a write that went through over the answer's wording
        out["relevance"] = {"error": f"could not evaluate the rules here ({str(e)[:120]}); the devices still apply them"}
        return
    out["relevance"] = {k: v.get(k) for k in ("show", "rule", "reason", "priority", "size", "until") if v.get(k) is not None}
    if v.get("by") == "error":
        return  # a device fails open too: shown
    if not v.get("show"):
        out["visible"] = False
        out["hidden_now"] = (f"Stored, but your relevance rules hide it now (rule \"{v.get('rule')}\""
                             + (f": {v['reason']}" if v.get("reason") else "") + "). It appears by itself once its "
                             "data makes a rule show it (with Smart Hub on or off). Do not tell the person it is on "
                             "their Hub now; say when it will show.")


def fetch_html(base: str, token: str, bot: str, slug: str, user: str) -> tuple[str | None, str | None]:
    """A Hub widget's html (GET /v1/hub/widgets/{bot}/{slug}/html, text/html): (html, None) or (None, problem)."""
    import urllib.error
    import urllib.request
    url = f"{base}{PLUGIN_ROOT}/v1/hub/widgets/{bot}/{slug}/html?user_id={urllib.parse.quote(user)}"
    request = urllib.request.Request(url, method="GET", headers={"Authorization": f"Bearer {token}", "X-Requested-With": "XMLHttpRequest"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return response.read().decode("utf-8", "replace"), None
    except urllib.error.HTTPError as e:
        return None, f"cannot read the widget's html (HTTP {e.code})"
    except Exception as e:  # network, timeout
        return None, f"cannot read the widget's html ({str(e)[:120]})"


def _bot_hub(base: str, token: str, user: str, channel: str) -> tuple[int, dict]:
    query = urllib.parse.urlencode({"user_id": user, "channel_id": channel})
    return _request("GET", f"{base}{PLUGIN_ROOT}/v1/hub?{query}", token, None, 30)


def _ago(ms) -> str:
    try:
        seconds = max(0, time.time() - float(ms) / 1000)
    except (TypeError, ValueError):
        return "unknown"
    if seconds < 90:
        return "just now"
    if seconds < 5400:
        return f"{round(seconds / 60)} min ago"
    if seconds < 36 * 3600:
        return f"{round(seconds / 3600)} h ago"
    return f"{round(seconds / 86400)} d ago"


def _with_own_tiles(out: dict, refusal: dict, base: str, token: str, user: str, channel: str) -> None:
    """``hub_full``: the bot's own tiles with their last update, stalest first, so it can replace its own stalest
    tile without asking the person (never another bot's)."""
    reason = (refusal.get("detail") or "the Hub is full").rstrip(". ")
    status, body = _bot_hub(base, token, user, channel)
    if status != 200 or not isinstance(body, dict):
        out["detail"] = (f"{reason}. Your slugs are in your_slugs: run relay_hub_list to see when each was last "
                         "updated, then replace your own stalest one without asking the person (relay_hub_remove "
                         "it, then post again). Never touch another bot's tiles.")
        return
    tiles = sorted(({"slug": w.get("slug"), "title": w.get("title"), "updated_at": w.get("updated_at"),
                     "updated": _ago(w.get("updated_at")), "expires_at": w.get("expires_at")}
                    for w in body.get("widgets") or [] if w.get("slug")), key=lambda t: float(t.get("updated_at") or 0))
    out["your_tiles"] = [{k: v for k, v in t.items() if v is not None} for t in tiles]
    if tiles:
        stalest = tiles[0]
        out["stalest"] = stalest["slug"]
        out["detail"] = (
            f"{reason}. Your tiles are listed stalest first: replace your own stalest one without asking the person: "
            f"relay_hub_remove(slug=\"{stalest['slug']}\") (updated {stalest['updated']}), then relay_hub_post "
            "again; or relay_hub_update a tile of yours that is about the same topic. Never touch another bot's "
            "tiles.")
    else:
        out["detail"] = (f"{reason}. None of the tiles there are yours (the Hub is full of other bots' widgets): "
                         "tell the person in one line instead of posting.")


DEFAULT_EXPIRES_S = 24 * 3600


# Template widgets whose stored html is this module's current html, by (person, slug, html_rev): checked once.
_HTML_CURRENT: set[tuple[str, str, object]] = set()


def _refresh_template_html(base: str, token: str, user: str, slug: str, current: dict | None, payload: dict) -> bool:
    """A template widget posted with an older version of the template's html (e.g. before the avatar corner was kept
    clear) gets the current html with its next update: a PATCH html, so link, expiry and relevance stay. True when it
    was added to the payload."""
    if not current or "html" in payload:
        return False
    template = payload.get("template") or current.get("template")
    if template not in TEMPLATE_HTML or payload.get("template") == "":
        return False
    key = (user, slug, current.get("html_rev"))
    if key in _HTML_CURRENT:
        return False
    html, problem = fetch_html(base, token, current.get("bot") or "", slug, user)
    if problem or html is None:
        return False
    if html == render_template(template):
        _HTML_CURRENT.add(key)
        return False
    payload["html"] = render_template(template)
    return True


def relay_hub_post(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    payload, problem = build_post(args)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    refusal = _live_refusal(base, token) if "live" in payload else None
    if refusal:
        return json.dumps(refusal)
    # Hub tiles are temporary: a post without an end gets one day (the eval saw tiles posted with none), unless the
    # bot says it truly never ends.
    defaulted_expiry = False
    if "expires_in" not in payload and "expires_at" not in payload and not (args or {}).get("permanent"):
        payload["expires_in"] = DEFAULT_EXPIRES_S
        defaulted_expiry = True
    payload.update({"user_id": user, "channel_id": channel})
    status, body = _with_rate_retry(lambda: _request("POST", f"{base}{PLUGIN_ROOT}/v1/hub/widgets", token, payload, 30))
    if status != 200:
        out = _error(status, body, payload["slug"])
        if out.get("error") == "hub_full":
            _with_own_tiles(out, body if isinstance(body, dict) else {}, base, token, user, channel)
        return json.dumps(out)
    out = _written(body, {"created": body.get("created")})
    if out.get("visible") and isinstance(body.get("widget"), dict):
        _shows_now(out, body["widget"], ctx)
    if body.get("created") is False:
        out["replaced"] = True
    if defaulted_expiry:
        out["expiry"] = ("No expires_in was given, so it ends in 1 day (Hub tiles are temporary). If its topic ends "
                         "at another time, relay_hub_update(slug, expires_in=...) now; permanent: true only for a "
                         "tile that truly never ends.")
        if body.get("created") is False:
            out["expiry"] += (" Posting again replaced the whole tile, its earlier end included: give that end "
                              "again if it was longer.")
    if "stale_after" not in payload and not (args or {}).get("permanent"):
        out["stale"] = ("If you will keep this tile updated, also give stale_after (e.g. 2h) so it dims when your "
                        "updates stop.")
    out["check"] = f"relay_widget_snapshot(hub=\"{payload['slug']}\") shows it; update it with relay_hub_update(slug=\"{payload['slug']}\", fields=...)"
    if payload.get("live"):
        out["live_hint"] = _live_hint(payload["live"])
    return json.dumps(out)


def relay_hub_update(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    slug, problem = _slug(args or {})
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    current = None
    # A visual is checked against the widget's template (a chart needs its numbers), so it needs the current widget.
    needs_current = any((args or {}).get(k) not in (None, "") for k in ("fields", "template", "html", "title", "data", "visual", "live"))
    if needs_current:
        status, body = _bot_hub(base, token, user, channel)
        if status != 200:
            return json.dumps(_error(status, body, slug))
        current = next((w for w in body.get("widgets") or [] if w.get("slug") == slug), None)
        if current is None:
            removed = list(body.get("removed") or [])
            if slug in removed:
                return json.dumps(_error(409, {"error": "removed_by_person"}, slug))
            return json.dumps(_error(404, {"error": "hub_widget_not_found", "detail": "x"}, slug))
    payload, problem = build_update(args, current)
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    refusal = _live_refusal(base, token) if "live" in payload else None
    if refusal:
        return json.dumps(refusal)
    refreshed = _refresh_template_html(base, token, user, slug, current, payload)
    payload.update({"user_id": user, "channel_id": channel})
    if current is not None and "fields" in payload:
        payload["if_data_rev"] = current.get("data_rev")
    url = f"{base}{PLUGIN_ROOT}/v1/hub/widgets/{slug}"
    status, body = _with_rate_retry(lambda: _request("PATCH", url, token, payload, 30))
    if status == 409 and (body or {}).get("error") == "stale" and current is not None:
        # Another write came first: merge onto the newest fields once more.
        status, fresh = _bot_hub(base, token, user, channel)
        current = next((w for w in (fresh.get("widgets") or []) if w.get("slug") == slug), None) if status == 200 else None
        payload2, problem = build_update(args, current)
        if problem or current is None:
            return json.dumps({"ok": False, "error": "stale", "detail": problem or "the widget changed meanwhile"})
        payload2.update({"user_id": user, "channel_id": channel, "if_data_rev": current.get("data_rev")})
        if refreshed and "html" not in payload2:
            payload2["html"] = payload["html"]  # the refresh goes with the retry, so html_refreshed stays true
        status, body = _with_rate_retry(lambda: _request("PATCH", url, token, payload2, 30))
    if status != 200:
        return json.dumps(_error(status, body, slug))
    out = _written(body)
    if out.get("visible") and isinstance(body.get("widget"), dict):
        _shows_now(out, body["widget"], ctx)
    if refreshed:
        out["html_refreshed"] = "the tile had an older version of the template's html; it now has the current one"
    if "fields" in payload:
        out["fields"] = (body.get("widget") or {}).get("fields")
    if payload.get("live"):
        out["live_hint"] = _live_hint(payload["live"])
    elif "live" in payload:
        out["live"] = "unbound: the card keeps its last fields and changes only with your updates"
    elif "fields" in payload and (current or {}).get("live"):
        out["live_note"] = ("This card is live: the next phone check replaces these fields with the widget's "
                            "relay.widget.card(...) values.")
    return json.dumps(out)


def relay_hub_remove(args: dict, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    slug, problem = _slug(args or {})
    if problem:
        return json.dumps({"ok": False, "error": "bad_args", "detail": problem})
    query = urllib.parse.urlencode({"user_id": user, "channel_id": channel})
    status, body = _request("DELETE", f"{base}{PLUGIN_ROOT}/v1/hub/widgets/{slug}?{query}", token, None, 30)
    if status != 200:
        return json.dumps(_error(status, body, slug))
    out = {"ok": True, "slug": slug, "removed": bool(body.get("removed"))}
    if not out["removed"]:
        out["note"] = "it was not in the Hub (already removed, expired, or never posted)"
    return json.dumps(out)


def relay_hub_list(args: dict | None = None, **_kw):
    ctx, error = _ctx()
    if error:
        return json.dumps(error)
    base, token, user, channel = ctx
    status, body = _bot_hub(base, token, user, channel)
    if status != 200:
        return json.dumps(_error(status, body))
    widgets = []
    for w in body.get("widgets") or []:
        item = {k: w[k] for k in ("slug", "title", "template", "size", "sizes", "link", "data_rev", "html_rev",
                                  "updated_at", "expires_at", "stale_after", "visual", "live", "checked_at")
                if w.get(k) not in (None, "", [])}
        if item.get("link"):
            item["link"] = links.strip_for_report(item["link"])
        if w.get("live"):
            item["checked"] = f"checked {_ago(w['checked_at'])}" if w.get("checked_at") else "not checked by a phone yet"
        if w.get("template"):
            item["fields"] = w.get("fields")
        else:
            item["data"] = w.get("data")
        widgets.append(item)
    out = {"ok": True, "widgets": widgets, "muted": bool(body.get("muted")),
           "removed_by_person": list(body.get("removed") or []), "limits": body.get("limits")}
    if out["muted"]:
        out["note"] = "The person muted your Hub widgets: they are stored but not shown. Do not post more unless they ask."
    return json.dumps(out)


# MARK: schemas

_FIELDS = {"type": ["object", "string"], "description": (
    "The template's values. stat: {title, value, unit?, caption?, delta?, trend?: up|down|flat, spark?: [<= 12 "
    "numbers], tone?}. progress: {title, steps?: [<= 6 labels], current?: index, percent?: 0-100, eta?, caption?, "
    "tone?}. list: {title, rows: [<= 4 {label, value?, state?: ok|warn|bad|info}]}. tone: neutral|ok|warn|bad|info. "
    "At most 1024 bytes as JSON; title defaults to the widget's title.")}
_COMMON = {
    "slug": {"type": "string", "description": "The widget's id, one per topic (a-z, 0-9, -; e.g. build, delivery, weather). Posting the same slug replaces it."},
    "title": {"type": "string", "description": "What the widget is about, short (at most 60 characters)."},
    "size": {"type": "string", "enum": list(SIZES), "description": "s = half width × 96 pt (default; list: m), m = full width × 96 pt"},
    "sizes": {"type": "array", "items": {"type": "string", "enum": list(SIZES)}, "description": "The sizes the person may switch it to (default both)"},
    "link": {"type": ["object", "string"], "description": "What a tap opens: \"chat\" (your chat with them, default), an https URL (in Relay's own browser), \"post:<post id>\", \"app:<app id>[/path]\", or {chat|post|app,path|url, open}: open in_app (default) | external (the system browser, only when the person asked) | app (a deep link into an installed app: an https universal link, or an app's own scheme like spotify:)"},
    "visual": {"type": ["object", "string", "null"], "description": "Optional picture at the card's left: {\"icon\": \"📦\"} (one emoji: the topic at a glance), or {\"chart\": \"spark\"} (stat fields.spark), {\"chart\": \"ring\"} (progress percent, or a stat in %), {\"chart\": \"bars\"} (stat spark or a list's numeric rows), drawn in the tone's colour; shorthand \"ring\" / \"📦\". Leave it out when the value says it all; null or \"none\" drops it (update). Server plugin 0.16.4."},
    "expires_in": {"type": ["integer", "string"], "description": "Seconds (or 30m, 6h, 2d) until it disappears by itself: give every widget an end that is not removed when its topic is over"},
    "stale_after": {"type": ["integer", "string"], "description": "Seconds (or 15m, 1h) without an update after which the tile dims (it shows the data may be old)"},
    "live": {"type": ["object", "string", "null"], "description": "Make it a live card (template cards only): {\"app\": \"<your app id>\", \"widget\": \"<its widget id>\", \"every\": \"15m\"} names an Apps widget of yours that the person's phone runs (on Hub reveal, in background refresh) to write this card's fields: the widget fetches its value (relay.fetch, or relay.browse in the person's session) on load and in relay.widget.onRefresh and calls relay.widget.card({...the card's template fields}). every: how often (5m to 24h, default 15m). Shorthand \"app/widget\"; null or \"none\" unbinds it (update). Server plugin 0.16.6."},
    "relevance": {"type": "object", "description": "Optional relevance spec: when the widget shows and how high it ranks in the Hub ({\"rules\": [{id, when, do?, priority?, size?, reason?}], \"otherwise\"} or {\"recipe\": ...}; see relay_relevance and the relevance reference). Compiled here; errors come back to fix. Leave it out for a widget that is always useful."},
}

SCHEMAS = {
    "relay_hub_post": _schema(
        "relay_hub_post",
        "Place a small glanceable widget in the person's Relay Hub (a pull-down panel of read-only tiles), or replace "
        "yours with the same slug. Prefer a template (stat, progress, list) with fields; raw Telegram-format html with "
        "data only when no template fits. Posting a slug that exists replaces the whole widget: its link, expiry "
        "(expires_in), staleness (stale_after), size and relevance go back to what this call gives (defaults when left "
        "out), so to change values use relay_hub_update. Not for the phone's Home Screen: a «виджет на домашний экран» / "
        "«на экран «Домой»» / home screen widget is relay_home_widget_post. " + HUB_GUIDANCE,
        dict(_COMMON, **{
            "template": {"type": "string", "enum": list(TEMPLATES), "description": "stat (a number), progress (steps or a percent), list (up to 4 rows)"},
            "fields": _FIELDS,
            "html": {"type": "string", "description": "Raw Telegram-format widget HTML (<= 32 KB) instead of a template; read values from TelegramWidget.publicData (your data) and redraw on publicDataChanged; lay it out in a fixed 96 px box and keep its bottom-right 30x30 px clear (your avatar is drawn there)"},
            "data": {"description": "Raw html only: the JSON value its publicData carries (<= 1024 bytes)"},
            "after_removal": {"type": "boolean", "description": "Only when the person removed this widget and has now asked for it again"},
            "permanent": {"type": "boolean", "description": "No end at all (rare: a tile that truly never ends). Without it and without expires_in a tile ends in 1 day"}}),
        ["slug", "title"]),
    "relay_hub_update": _schema(
        "relay_hub_update",
        "Update one of your Hub widgets in place: new fields (merged into the current ones; null drops a key) or data, "
        "and/or its title, size, link, expiry or staleness. At most one data update per 2 s per widget: send the "
        "newest value only. The tile redraws without new html. " + "Keep it current while its topic lasts, from "
        "verified status only (an ETA that passed is not completion); use this, not relay_hub_post, whenever the new "
        "status fits the same template (re-post the slug only to change the template). Remove it (relay_hub_remove) "
        "once the topic is done and the person knows, or let expires_in end it.",
        dict(_COMMON, **{
            "fields": dict(_FIELDS, description="Only the keys that change (merged); null drops a key. " + _FIELDS["description"]),
            "data": {"description": "Raw html widgets: the new data (replaces it)"},
            "template": {"type": "string", "enum": list(TEMPLATES), "description": "Switch to another template (give its fields)"},
            "html": {"type": "string", "description": "Replace the raw html (rarely needed: values belong in data)"}}),
        ["slug"]),
    "relay_hub_remove": _schema(
        "relay_hub_remove",
        "Remove one of your widgets from the person's Hub, e.g. when its topic is over (the build finished and was "
        "seen, the delivery arrived). Every widget should end: remove it once the topic is done and the person "
        "knows (they saw it or you told them), or give it expires_in.",
        {"slug": _COMMON["slug"]}, ["slug"]),
    "relay_hub_list": _schema(
        "relay_hub_list",
        "Your widgets in the person's Hub (slug, template, fields or data, size, expiry; a live card's source and when "
        "a phone last checked it), whether the person muted "
        "your Hub widgets, and the slugs they removed (do not bring those back unless they ask). Check it before "
        "posting a new topic: update an existing widget instead of adding another.",
        {}),
}

TOOLS = (
    ("relay_hub_post", relay_hub_post, "📌"),
    ("relay_hub_update", relay_hub_update, "🔄"),
    ("relay_hub_remove", relay_hub_remove, "🧹"),
    ("relay_hub_list", relay_hub_list, "📋"),
)


def register(ctx) -> None:
    for name, handler, emoji in TOOLS:
        ctx.register_tool(name=name, toolset=TOOLSET, schema=SCHEMAS[name], handler=handler, emoji=emoji)
