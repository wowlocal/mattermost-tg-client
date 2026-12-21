"""The HTML of the inline widget templates (widget_templates.py): one function per template, data in, one
self-contained Telegram-format widget file out (profile 1: no network, no inputs, no inner scroll; theme variables
only, so light and dark both work). Data arrives validated against the template's schema.

Static templates draw everything here, in Python, as plain HTML/CSS (inline SVG for charts and diagrams): nothing
runs but the ready call, so they render the same in Relay's native runtime (twidget), in real Telegram and in the Mac
preview. Live parts draw from the widget's state (public_data) with a small script, so the bot or a tap can change
them in place: the progress and choice templates, and the action buttons any other template may carry.

Every renderer returns (body_html, extra_css, script_or_None).
"""

from __future__ import annotations

import html as _html
import json
import math
import re
import textwrap

# MARK: shared look

# The shared look comes from the one design system (widget_design.py): tokens, colours, status marks, components.
# Status colours mean status only (genui-principles VIS-2), and status is never shown by colour alone: a mark
# (✓ ! ✕ + −) goes with it.
from . import links  # noqa: E402
from . import widget_design as D  # noqa: E402

BASE_CSS = D.BASE_CSS

READY_SCRIPT = "window.TelegramWidget&&TelegramWidget.ready()"

WORDS = {
    "en": {"before": "Before", "after": "After", "added": "added", "removed": "removed", "changed": "changed",
           "done": "Done", "running": "In progress", "failed": "Failed", "waiting": "Waiting", "paused": "Paused",
           "todo": "To do", "skipped": "Skipped", "target": "Target", "total": "Total",
           "other": "Or answer in the chat", "sent": "Sent. Waiting for the reply", "sending": "Sending…",
           "answered": "Answered", "vote": "votes", "eta": "left", "closed": "Closed",
           "failed_send": "Could not send: tap again or answer in the chat",
           "not_here": "Answer in the chat: taps do not reach the bot here", "of": "of", "lines": "lines",
           "updated": "Updated", "files": "files", "now": "you are here", "chosen": "Chosen", "reset": "Reset", "thousand": "k",
           "million": "M", "billion": "B"},
    "ru": {"before": "Было", "after": "Стало", "added": "добавлено", "removed": "удалено", "changed": "изменено",
           "done": "Готово", "running": "Выполняется", "failed": "Ошибка", "waiting": "Ожидает", "paused": "Пауза",
           "todo": "Дальше", "skipped": "Пропущено", "target": "Цель", "total": "Итого",
           "other": "Или ответь в чате", "sent": "Отправлено. Жду ответа", "sending": "Отправляю…",
           "answered": "Ответ получен", "vote": "голосов", "eta": "осталось", "closed": "Закрыто",
           "failed_send": "Не отправилось: нажми ещё раз или ответь в чате",
           "not_here": "Ответь в чате: здесь нажатия не доходят до бота", "of": "из", "lines": "строк",
           "updated": "Обновлено", "files": "файлов", "now": "ты здесь", "chosen": "Выбрано", "reset": "Сбросить", "thousand": "тыс.",
           "million": "млн", "billion": "млрд"},
}

# The words a template's own text is in: the data's prose fields (titles, labels, notes), not its code or file names.
PROSE_KEYS = {"title", "subtitle", "note", "label", "detail", "text", "question", "caption", "current", "status_text",
              "value_label", "key", "via", "labels", "name", "items", "lanes", "status", "state", "kicker", "effect",
              "reason", "next", "not_done", "why", "empty", "confirm_label", "keys", "badge", "cells", "options",
              "rows", "stages", "preview", "sub", "value"}


def _prose(value, key=None, out=None) -> list:
    out = [] if out is None else out
    if isinstance(value, dict):
        for k, v in value.items():
            _prose(v, k, out)
    elif isinstance(value, list):
        for v in value:
            _prose(v, key, out)
    elif isinstance(value, str) and key in PROSE_KEYS:
        out.append(value)
    return out


def lang_of(data) -> str:
    """The language of the template's own words: data.lang, else the majority of the letters in its prose fields
    (Cyrillic → Russian), else English."""
    if isinstance(data, dict) and data.get("lang") in WORDS:
        return data["lang"]
    text = " ".join(_prose(data))
    cyr = sum(1 for ch in text if "\u0400" <= ch <= "\u04ff")
    lat = sum(1 for ch in text if ch.isascii() and ch.isalpha())
    return "ru" if cyr > lat else "en"


def esc(value) -> str:
    return _html.escape("" if value is None else str(value), quote=True)


def fmt_num(value, unit: str = "") -> str:
    """A number for display: at most 2 decimals; grouped with thin spaces only from 10 000 or with a unit (so a port,
    a year or a build number stays as written); the unit appended as given."""
    if isinstance(value, str):
        return value + (("\u00a0" + unit) if unit and value and value[-1].isdigit() else "")
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "–"
    group = bool(unit) or abs(value) >= 10000
    if isinstance(value, float) and not value.is_integer():
        text = (f"{value:,.2f}" if group else f"{value:.2f}").rstrip("0").rstrip(".")
    else:
        text = f"{int(value):,}" if group else str(int(value))
    text = text.replace(",", "\u202f").replace("-", "\u2212")
    if unit:
        text += unit if unit[:1] in "%°″′" else ("\u00a0" + unit)
    return text


def plain(value) -> str:
    """A value exactly as given (settings): no grouping or unit."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if value is None:
        return "–"
    return str(value)


def code_text(line: str) -> str:
    """A code line for a pre-wrap span: tabs as 2 spaces, leading spaces as no-break spaces (a renderer may collapse
    or trim leading white space in a wrapped run)."""
    line = line.expandtabs(2)
    stripped = line.lstrip(" ")
    return "\u00a0" * (len(line) - len(stripped)) + stripped


def header(data, sub_key: str = "subtitle") -> str:
    out = ""
    if data.get("title"):
        out += f"<h1>{esc(data['title'])}</h1>"
    if data.get(sub_key):
        out += f"<div class=sub>{esc(data[sub_key])}</div>"
    return out


def footer(data) -> str:
    if not data.get("note"):
        return ""
    warn = data.get("note_tone") == "warn"
    return f"<div class=\"note{' warn' if warn else ''}\">{'! ' if warn else ''}{esc(data['note'])}</div>"


TONE_MARK = {"ok": "\u2713 ", "bad": "\u2715 ", "warn": "! "}


def js_json(value) -> str:
    """JSON for inside a <script>: compact, with every < escaped (no </script>, no <!-- from data)."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).replace("<", "\\u003c")


def fill(js: str, values: dict) -> str:
    """Puts each __NAME__ of a script template in one pass, so data that happens to contain a placeholder's name is
    never substituted again."""
    return re.sub(r"__([A-Z]+)__", lambda m: values.get(m.group(1), m.group(0)), js)


# MARK: action buttons (any template but choice, which is all buttons)

ACT_CSS = (
    # Buttons size to their labels (a long label never wraps inside a half-width button) and wrap to a new row when
    # the row is full.
    ".acts{display:flex;flex-wrap:wrap;gap:8px;margin-top:12px}.acts button{flex:1 1 auto;padding:10px 14px;"
    "white-space:nowrap}.actd{margin-top:12px;font-size:14px;font-weight:600}"
    ".actd.hint{color:var(--sec);font-weight:500}"
    ".actn{font-size:13px;color:var(--sec);margin-top:6px}.actn.bad{color:var(--bad)}"
    # A cancelled, undone, declined or replaced card settles (GENU-102): a grey «–» line with what happened, the
    # subject (its first row) and nothing that still reads as done or pending.
    ".cx .st:not(#cxs),.cx .hero,.cx .hl,.cx .para,.cx .tile,.cx .meta,.cx .kick,.cx .note,.cx .tot,.cx .sub,"
    ".cx .tl,.cx .li,.cx h1{display:none}.cx .kv>div:not(:first-child){display:none}.cx .kv{opacity:.75}"
)

# Draws the buttons from the state: {tpl, done (the id tapped, set by the plugin when the tap arrives), closed}.
ACT_JS = r"""var A=__ACTS__,AW=__AWORDS__,AP=__APLAIN__,abusy=0,aerr=0;
function ae(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function ast(){try{return JSON.parse(window.TelegramWidget&&TelegramWidget.publicData)||{}}catch(x){return{}}}
function als(v){try{if(v===undefined)return localStorage.getItem('act');localStorage.setItem('act',v)}catch(x){}return null}
function aof(id){for(var i=0;i<A.length;i++)if(A[i].id==id)return A[i];return{id:id,label:id}}
function asettle(t){var b=document.body,e=document.getElementById('cxs');if(!t){b.classList.remove('cx');if(e)e.remove();return}
b.classList.add('cx');if(!e){e=document.createElement('div');e.id='cxs';e.className='st wait';var p=document.getElementById('acts').parentNode;p.insertBefore(e,p.firstChild)}
e.innerHTML='<i>\u2013</i><span>'+ae(t)+'</span>'}
function arender(){var d=ast(),h='',mine=als();
var x=d.done!=null?aof(d.done):null,cx=d.closed||(x&&(x.kind=='no'||x.id=='undo')&&!d.res);
asettle(cx?(d.closed||x.after||x.label):'');
if(d.res)h='<div class=actd>'+ae(d.res)+'</div>';
else if(cx)h='';
else if(x)h='<div class=actd>\u2713 '+ae(x.after||(AW.chosen+': '+x.label))+'</div>';
else if(d.s=='done'||d.s=='failed')h='';
else{h='<div class=acts>';for(var i=0;i<A.length;i++){var k=A[i].kind,c=k=='dst'?' class=dst':k=='main'?'':(i||AP||k=='no'?' class=sec':'');h+='<button data-a="'+ae(A[i].id)+'"'+c+'>'+ae(A[i].label)+'</button>'}h+='</div>';
if(abusy)h+='<div class=actn>'+ae(AW.sending)+'</div>';else if(aerr)h+='<div class="actn'+(aerr>1?'':' bad')+'">'+ae(aerr>1?AW.not_here:AW.failed_send)+'</div>';else if(mine)h+='<div class=actn>'+ae(AW.sent)+'</div>'}
document.getElementById('acts').innerHTML=h}
document.addEventListener('click',function(ev){var TW=window.TelegramWidget,b=ev.target&&ev.target.closest&&ev.target.closest('button[data-a]');if(!b||abusy||!TW||!TW.request)return;var d=ast();if(d.done!=null||d.closed)return;
var id=b.getAttribute('data-a');abusy=1;aerr=0;arender();TW.HapticFeedback&&TW.HapticFeedback.impactOccurred('light');TW.request('act:'+id).then(function(){abusy=0;als(id);arender()},function(x){abusy=0;aerr=x&&x.code=='NOT_ALLOWED'?2:1;arender()})});
if(window.TelegramWidget)TelegramWidget.onEvent('publicDataChanged',arender);arender();window.TelegramWidget&&TelegramWidget.ready()"""


def with_actions(body: str, css: str, script, data: dict, words: dict, plain_first: bool = False):
    """Adds the action buttons (data.actions) under a template's body: drawn from the state by ACT_JS. The first is
    the main (filled) one unless ``plain_first`` (a progress card's Stop is not a main action)."""
    acts = data.get("actions") or []
    if not acts:
        return body, css, script
    js = fill(ACT_JS, {"APLAIN": "1" if plain_first else "0",
                       "AWORDS": js_json({k: words.get(k, k) for k in ("sending", "sent", "failed_send", "not_here", "chosen")}),
                       "ACTS": js_json([{k: a[k] for k in ("id", "label", "after", "kind") if a.get(k)} for a in acts])})
    return body + "<div id=acts></div>", css + ACT_CSS, js


# MARK: wireframes (before_after, annotated)

WF_CSS = (
    ".wf{border:1.5px solid var(--sep);border-radius:12px;padding:5px;display:flex;flex-direction:column;gap:4px}"
    ".wr{display:flex;gap:4px}.wb{flex:1 1 0;min-width:0;background:var(--fill);border-radius:6px;font-size:11px;"
    "line-height:1.2;padding:6px 3px;text-align:center;position:relative;border:1.5px solid transparent;"
    "overflow-wrap:break-word}"
    ".wb.add{border-color:var(--ok);background:var(--okb)}.wb.rem{border:1.5px dashed var(--bad);background:none;"
    "color:var(--sec);text-decoration:line-through}.wb.chg{border-color:var(--warn);background:var(--warnb)}"
    ".wb.hl{border-color:var(--acc)}"
    ".wn{position:absolute;top:3px;right:3px;min-width:16px;height:16px;border-radius:8px;background:var(--btn);"
    "color:var(--btnt);font-size:10px;line-height:16px;font-weight:700;text-align:center;text-decoration:none}"
)

MARK_CLASS = {"added": "add", "removed": "rem", "changed": "chg", "highlight": "hl"}
MARK_SIGN = {"added": "+", "removed": "\u2212", "changed": "~"}


def wireframe(rows, numbers: dict | None = None) -> str:
    """rows: [[block]] with block {label, w?, h?, mark?}; numbers: id(block) -> callout number."""
    out = ["<div class=wf>"]
    for row in rows:
        out.append("<div class=wr>")
        for block in row:
            cls = "wb " + MARK_CLASS.get(block.get("mark") or "", "")
            style = []
            if block.get("w"):
                style.append(f"flex-grow:{float(block['w']):g}")
            if block.get("h"):
                style.append(f"min-height:{int(block['h'])}px")
            sign = MARK_SIGN.get(block.get("mark") or "", "")
            label = (sign + " " if sign and block.get("mark") != "removed" else "") + str(block.get("label") or "")
            badge = f"<span class=wn>{numbers[id(block)]}</span>" if numbers and id(block) in numbers else ""
            attr = f" style=\"{';'.join(style)}\"" if style else ""
            out.append(f"<div class=\"{cls.strip()}\"{attr}>{esc(label)}{badge}</div>")
        out.append("</div>")
    out.append("</div>")
    return "".join(out)


# MARK: before_after

BA_CSS = (
    ".ba{display:grid;grid-template-columns:1fr 1fr;gap:10px}.ba.st1{display:block}"
    ".bs{text-align:center;color:var(--sec);font-size:16px;line-height:1;margin:4px 0 2px}"
    ".pl{font-size:12px;font-weight:600;text-transform:uppercase;letter-spacing:.4px;color:var(--sec);margin-bottom:5px}"
    ".pa .pl{color:var(--acc)}"
    ".it{list-style:none;margin:0;padding:0}.it li{padding:3px 0 3px 15px;position:relative;font-size:14px;"
    "line-height:1.3;overflow-wrap:break-word}"
    ".it i{position:absolute;left:0;top:3px;font-style:normal;font-weight:700;width:12px;text-align:center}"
    ".it .add i{color:var(--ok)}.it .rem{color:var(--sec);text-decoration:line-through}.it .rem i{color:var(--bad)}"
    ".it .chg i{color:var(--warn)}"
    ".tx{font-size:14px;overflow-wrap:break-word}.ba img{width:100%;height:auto;border-radius:8px;display:block}"
) + WF_CSS


def _items(items) -> list[dict]:
    return [{"text": x} if isinstance(x, str) else dict(x) for x in items]


def auto_marks(before: list[dict], after: list[dict], key: str) -> None:
    """Every entry without a mark: only before → removed, only after → added (by its text or label). Marks given by
    hand always win."""
    kb = {str(x.get(key)).strip() for x in before}
    ka = {str(x.get(key)).strip() for x in after}
    for x in before:
        if "mark" not in x and str(x.get(key)).strip() not in ka:
            x["mark"] = "removed"
    for x in after:
        if "mark" not in x and str(x.get(key)).strip() not in kb:
            x["mark"] = "added"


def ba_panes(data) -> tuple[dict, dict]:
    """The two panes with their entries copied and auto-marked."""
    before, after = dict(data["before"]), dict(data["after"])
    for pane in (before, after):
        if "items" in pane:
            pane["items"] = _items(pane["items"])
        if "rows" in pane:
            pane["rows"] = [[dict(b) for b in r] for r in pane["rows"]]
    if "items" in before and "items" in after:
        auto_marks(before["items"], after["items"], "text")
    if "rows" in before and "rows" in after:
        auto_marks([b for r in before["rows"] for b in r], [b for r in after["rows"] for b in r], "label")
    return before, after


def ba_stacked(before: dict, after: dict) -> bool:
    """Side by side is about 146 px a pane: three blocks in a row or long items stack the panes instead."""
    return (any(len(row) >= 3 for pane in (before, after) for row in pane.get("rows") or [])
            or any(len(str(item.get("text") or "")) > 34 for pane in (before, after) for item in pane.get("items") or []))


def img_tag(src: str, size) -> str:
    dims = f" width={size[0]} height={size[1]}" if size else ""
    return f"<img src=\"{esc(src)}\"{dims}>"


def render_before_after(data, words):
    before, after = ba_panes(data)
    counts = {"added": 0, "removed": 0, "changed": 0}
    panes = []
    for key, pane in (("before", before), ("after", after)):
        label = pane.get("label") or words[key]
        inner = ""
        entries = pane.get("items") or [b for r in pane.get("rows") or [] for b in r]
        for entry in entries:
            mark = entry.get("mark")
            counted = (key == "before" and mark == "removed") or (key == "after" and mark in ("added", "changed"))
            if counted:
                counts[mark] += 1
        if "items" in pane:
            lis = []
            for item in pane["items"]:
                mark = item.get("mark")
                lis.append(f"<li class={MARK_CLASS.get(mark or '', 'u')}><i>{MARK_SIGN.get(mark or '', '')}</i>"
                           f"{esc(item.get('text'))}</li>")
            inner = "<ul class=it>" + "".join(lis) + "</ul>"
        elif "rows" in pane:
            inner = wireframe(pane["rows"])
        elif "image" in pane:
            inner = img_tag(pane["image"], pane.get("_size"))
        if pane.get("text"):
            inner = f"<div class=tx>{esc(pane['text'])}</div>" + inner
        panes.append(f"<div class={'pa' if key == 'after' else 'pb'}><div class=pl>{esc(label)}</div>{inner}</div>")
    stack = ba_stacked(before, after)
    if stack:
        panes.insert(1, "<div class=bs>\u2193</div>")
    summary = []
    for mark, sign, cls in (("added", "+", "ok"), ("removed", "\u2212", "bad"), ("changed", "~", "warn")):
        if counts[mark]:
            summary.append(f"<span class={cls}>{sign}{counts[mark]}</span> {words[mark]}")
    sum_html = f"<div class=note>{' · '.join(summary)}</div>" if summary and not data.get("note") else ""
    body = (header(data) + f"<div class=\"ba{' st1' if stack else ''}\">" + "".join(panes) + "</div>" + sum_html
            + footer(data))
    return with_actions(body, BA_CSS, None, data, words)


def text_before_after(data, words):
    before, after = ba_panes(data)

    def pane_text(pane, key):
        label = pane.get("label") or words[key]
        if "items" in pane:
            return f"{label}: " + "; ".join(MARK_SIGN.get(x.get("mark") or "", "") + str(x.get("text", ""))
                                            for x in pane["items"])
        if "rows" in pane:
            return f"{label}: " + " / ".join(" | ".join(MARK_SIGN.get(b.get("mark") or "", "") + str(b.get("label"))
                                                        for b in r) for r in pane["rows"])
        if "text" in pane:
            return f"{label}: {pane['text']}"
        return f"{label}: (image)"
    lines = [data.get("title") or "", pane_text(before, "before"), pane_text(after, "after"), data.get("note") or ""]
    return "\n".join(x for x in lines if x)


# MARK: diff

DIFF_CSS = (
    ".dh{font:600 13px ui-monospace,monospace;margin:0 0 6px;overflow-wrap:anywhere}"
    ".dc{font-size:13px;font-weight:600;margin-left:6px}"
    ".dd{font:12.5px/1.45 ui-monospace,monospace;border-radius:8px;overflow:hidden;background:var(--fill);padding:3px 0}"
    ".dl{display:flex}.dl i{font-style:normal;width:18px;flex:none;text-align:center;color:var(--sec)}"
    ".dl>span{white-space:pre-wrap;overflow-wrap:anywhere;flex:1;min-width:0;padding-right:6px}"
    ".dl.a{background:var(--okb)}.dl.a i{color:var(--ok);font-weight:700}"
    ".dl.r{background:var(--badb)}.dl.r i{color:var(--bad);font-weight:700}"
    ".dl.h{color:var(--sec);font-size:11px;padding:3px 8px}"
    ".kv{padding:7px 0;border-top:1px solid var(--sep)}.kv:first-of-type{border-top:0;padding-top:0}"
    ".kk{font-size:13px;color:var(--sec);overflow-wrap:break-word}.vv{font-size:15px;overflow-wrap:anywhere}"
    ".vv s{color:var(--sec)}.vv b{font-weight:600}.tag{font-size:12px;font-weight:600;margin-left:4px}"
    ".fr{display:flex;gap:8px;align-items:baseline;padding:5px 0;border-top:1px solid var(--sep);font-size:14px}"
    ".fr:first-of-type{border-top:0}.fm{font:700 12px ui-monospace,monospace;width:14px;flex:none;text-align:center}"
    ".fp{flex:1;min-width:0;font:13px ui-monospace,monospace;overflow-wrap:anywhere}"
    ".fp s{color:var(--sec)}.fn2{font:12px ui-monospace,monospace;white-space:nowrap}"
)

FILE_MARK = {"added": ("A", "ok"), "modified": ("M", "warn"), "deleted": ("D", "bad"), "renamed": ("R", "hint")}


def parse_patch(patch: str) -> list[dict]:
    """A unified diff (or plain lines starting with + - or space) as [{op, text}] with hunk headers as op 'h'."""
    out = []
    for line in patch.replace("\r\n", "\n").split("\n"):
        if line.startswith(("--- ", "+++ ", "diff ", "index ", "new file mode", "deleted file mode", "similarity ",
                            "rename from", "rename to")):
            continue
        if line.startswith("@@"):
            m = re.match(r"@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@ ?(.*)", line)
            out.append({"op": "h", "text": (f"line {m.group(1)}" + (f" · {m.group(2)}" if m.group(2) else "")) if m else line})
        elif line.startswith("+"):
            out.append({"op": "+", "text": line[1:]})
        elif line.startswith("-"):
            out.append({"op": "-", "text": line[1:]})
        elif line.startswith("\\"):
            continue
        else:
            out.append({"op": " ", "text": line[1:] if line.startswith(" ") else line})
    while out and out[-1]["op"] == " " and not out[-1]["text"]:
        out.pop()
    return out


def collapse_context(lines: list[dict], keep: int = 2) -> list[dict]:
    """Long runs of unchanged lines shrink to `keep` lines around the changes and a '⋯ N lines' marker."""
    out, run = [], []

    def flush(at_end: bool):
        nonlocal run
        if len(run) > keep * 2 + 1:
            head = run[:keep] if any(x["op"] in "+-" for x in out) else []
            tail = [] if at_end else run[-keep:]
            hidden = len(run) - len(head) - len(tail)
            out.extend(head)
            out.append({"op": "h", "text": f"\u22ef {hidden}", "hidden": hidden})
            out.extend(tail)
        else:
            out.extend(run)
        run = []

    for line in lines:
        if line["op"] == " ":
            run.append(line)
        else:
            flush(False)
            out.append(line)
    flush(True)
    return out


def diff_lines(data) -> list[dict]:
    if "patch" in data:
        lines = parse_patch(data["patch"])
    else:
        lines = []
        for raw in data.get("lines") or []:
            s = str(raw)
            op = s[:1] if s[:1] in "+-" else " "
            lines.append({"op": op, "text": s[1:]})
    # One common indentation off the code lines (the bubble fits about 37 columns).
    texts = [x["text"].expandtabs(2) for x in lines if x["op"] != "h" and x["text"].strip()]
    indent = min((len(t) - len(t.lstrip(" ")) for t in texts), default=0)
    for x in lines:
        if x["op"] != "h":
            x["text"] = x["text"].expandtabs(2)[indent:]
    return lines


def _change_kind(ch: dict) -> str:
    if "before" not in ch or (ch.get("before") is None and ch.get("after") is not None):
        return "added"
    if "after" not in ch or (ch.get("after") is None and ch.get("before") is not None):
        return "removed"
    return "changed"


def render_diff(data, words):
    body = header(data)
    if "changes" in data:
        if data.get("file"):
            body += f"<div class=dh>{esc(data['file'])}</div>"
        rows = []
        for ch in data["changes"]:
            kind = _change_kind(ch)
            if kind == "added":
                val = f"<b>{esc(plain(ch.get('after')))}</b><span class=\"tag ok\">+ {words['added']}</span>"
            elif kind == "removed":
                val = f"<s>{esc(plain(ch.get('before')))}</s><span class=\"tag bad\">\u2212 {words['removed']}</span>"
            else:
                val = f"<s>{esc(plain(ch['before']))}</s> \u2192 <b>{esc(plain(ch['after']))}</b>"
            rows.append(f"<div class=kv><div class=kk>{esc(ch['key'])}</div><div class=vv>{val}</div></div>")
        return with_actions(body + "<div>" + "".join(rows) + "</div>" + footer(data), DIFF_CSS, None, data, words)
    if "files" in data:
        rows = []
        for f in data["files"]:
            letter, tone = FILE_MARK.get(f.get("mark") or "modified", ("M", "warn"))
            path = esc(f["path"])
            if f.get("from"):
                path = f"<s>{esc(f['from'])}</s> \u2192 {path}"
            counts = ""
            if f.get("added") or f.get("removed"):
                counts = (f"<span class=\"fn2 ok\">+{int(f.get('added') or 0)}</span> "
                          f"<span class=\"fn2 bad\">\u2212{int(f.get('removed') or 0)}</span>")
            rows.append(f"<div class=fr><span class=\"fm {tone}\">{letter}</span><span class=fp>{path}</span>{counts}</div>")
        plus = sum(int(f.get("added") or 0) for f in data["files"])
        minus = sum(int(f.get("removed") or 0) for f in data["files"])
        head = f"<div class=dh>{len(data['files'])} {words['files']}"
        if plus or minus:
            head += f"<span class=\"dc ok\">+{plus}</span><span class=\"dc bad\">\u2212{minus}</span>"
        body += head + "</div><div>" + "".join(rows) + "</div>" + footer(data)
        return with_actions(body, DIFF_CSS, None, data, words)
    lines = collapse_context(diff_lines(data))
    plus = sum(1 for x in lines if x["op"] == "+")
    minus = sum(1 for x in lines if x["op"] == "-")
    counts = f"<span class=\"dc ok\">+{plus}</span><span class=\"dc bad\">\u2212{minus}</span>"
    body += f"<div class=dh>{esc(data.get('file') or '')}{counts}</div>"
    rows = []
    for line in lines:
        if line["op"] == "h":
            text = f"\u22ef {line['hidden']} {words['lines']}" if line.get("hidden") else line["text"]
            rows.append(f"<div class=\"dl h\">{esc(text)}</div>")
            continue
        cls = {"+": "a", "-": "r"}.get(line["op"], "u")
        sign = {"+": "+", "-": "\u2212"}.get(line["op"], "")
        rows.append(f"<div class=\"dl {cls}\"><i>{sign}</i><span>{esc(code_text(line['text'])) or ' '}</span></div>")
    body += "<div class=dd>" + "".join(rows) + "</div>" + footer(data)
    return with_actions(body, DIFF_CSS, None, data, words)


def text_diff(data, words):
    head = " ".join(x for x in (data.get("title"), data.get("file")) if x)
    if "changes" in data:
        lines = []
        for ch in data["changes"]:
            kind = _change_kind(ch)
            if kind == "added":
                lines.append(f"+ {ch['key']}: {plain(ch.get('after'))}")
            elif kind == "removed":
                lines.append(f"- {ch['key']}: {plain(ch.get('before'))}")
            else:
                lines.append(f"~ {ch['key']}: {plain(ch['before'])} -> {plain(ch['after'])}")
        return "\n".join([head] + lines if head else lines)
    if "files" in data:
        lines = [f"{FILE_MARK.get(f.get('mark') or 'modified', ('M',))[0]} {f['path']}"
                 + (f" (+{f.get('added') or 0} -{f.get('removed') or 0})" if f.get("added") or f.get("removed") else "")
                 for f in data["files"]]
        return "\n".join([head] + lines if head else lines)
    lines = [("+" if x["op"] == "+" else "-" if x["op"] == "-" else " ") + x["text"]
             for x in diff_lines(data) if x["op"] != "h"]
    return (head + "\n" if head else "") + "```diff\n" + "\n".join(lines) + "\n```"


# MARK: steps

STEP_CSS = (
    ".st{list-style:none;margin:0;padding:0}.st li{position:relative;padding:0 0 12px 32px;min-height:22px}"
    ".st li:last-child{padding-bottom:0}"
    ".st li:not(:last-child)::before{content:'';position:absolute;left:10px;top:25px;bottom:3px;width:2px;"
    "background:var(--sep);border-radius:1px}"
    ".st li.done:not(:last-child)::before{background:var(--ok)}"
    ".ic{position:absolute;left:0;top:0;width:22px;height:22px;border-radius:11px;box-sizing:border-box;"
    "font:700 12px/22px system-ui,sans-serif;text-align:center;font-style:normal}"
    ".done .ic{background:var(--ok);color:#fff}.failed .ic{background:var(--bad);color:#fff}"
    ".todo .ic,.skipped .ic{border:2px solid var(--sep);color:var(--sec);line-height:18px}"
    ".current .ic{border:2px solid var(--acc);color:var(--acc);line-height:18px;font-size:16px}"
    ".current .sw{color:var(--acc);font-weight:600}"
    ".info .ic{background:var(--fill);color:var(--fg)}"
    ".sh{display:flex;gap:8px;align-items:baseline}.sh b{font-weight:600;flex:1;min-width:0;overflow-wrap:break-word}"
    ".todo .sh b{font-weight:500}.skipped .sh b{color:var(--sec);text-decoration:line-through;font-weight:500}"
    ".sw{font-size:12px;color:var(--sec);white-space:nowrap}.failed .sw{color:var(--bad);font-weight:600}"
    ".sd{font-size:13px;color:var(--sec);margin-top:2px;overflow-wrap:break-word}.failed .sd{color:var(--bad)}"
)

STEP_ICON = {"done": "\u2713", "failed": "\u2715", "todo": "", "skipped": "\u2013", "current": "\u2022"}


def render_steps(data, words):
    items = []
    for n, step in enumerate(data["steps"], 1):
        status = step.get("status") or "info"
        icon = STEP_ICON.get(status, str(n))
        side = step.get("time") or {"failed": words["failed"], "current": words["now"]}.get(status, "")
        side_html = f"<span class=sw>{esc(side)}</span>" if side else ""
        detail = f"<div class=sd>{esc(step['detail'])}</div>" if step.get("detail") else ""
        items.append(f"<li class={status}><i class=ic>{esc(icon)}</i><div class=sh><b>{esc(step['title'])}</b>"
                     f"{side_html}</div>{detail}</li>")
    body = header(data) + "<ol class=st>" + "".join(items) + "</ol>" + footer(data)
    return with_actions(body, STEP_CSS, None, data, words)


def text_steps(data, words):
    lines = [data["title"]] if data.get("title") else []
    for n, step in enumerate(data["steps"], 1):
        status = step.get("status")
        tag = f" [{words['now'] if status == 'current' else words.get(status, status)}]" if status and status != "info" else ""
        lines.append(f"{n}. {step['title']}{tag}" + (f" ({step['time']})" if step.get("time") else "")
                     + (f": {step['detail']}" if step.get("detail") else ""))
    return "\n".join(lines)


# MARK: details

DET_CSS = (
    ".hero{font-size:28px;font-weight:700;line-height:1.15;margin:2px 0 0;font-variant-numeric:tabular-nums;"
    "overflow-wrap:break-word}.hl{font-size:13px;color:var(--sec);margin-bottom:6px}"
    ".pill{display:inline-block;font-size:13px;font-weight:600;padding:2px 9px;border-radius:10px;margin:2px 0 6px;"
    "background:var(--fill)}.pill.ok{background:var(--okb)}.pill.bad{background:var(--badb)}"
    ".pill.warn{background:var(--warnb)}"
    ".row{display:flex;gap:10px;justify-content:space-between;padding:7px 0;border-top:1px solid var(--sep);"
    "font-size:14px}.row span{color:var(--sec);flex:none;max-width:45%}"
    ".row b{font-weight:500;text-align:right;overflow-wrap:anywhere;min-width:0;font-variant-numeric:tabular-nums}"
    ".rows{margin-top:4px}.lk{display:block;width:100%;margin-top:10px}"
    ".kp{display:flex;align-items:center;gap:12px;margin:2px 0 6px}.kp>div{flex:1;min-width:0}.kp svg{width:44%;flex:none}"
    ".kd{font-size:13px;font-weight:600}.sp{stroke:var(--acc)}.spd{fill:var(--acc)}"
)


def polylines(values, xs, y_of) -> list[str]:
    parts, cur = [], []
    for v, x in zip(values, xs):
        if v is None:
            if cur:
                parts.append(cur)
            cur = []
        else:
            cur.append(f"{x:.1f},{y_of(float(v)):.1f}")
    if cur:
        parts.append(cur)
    return [" ".join(p) for p in parts]


def sparkline(values, w=150, h=46, pad=4) -> str:
    pts = [float(v) for v in values if v is not None]
    lo, hi = min(pts), max(pts)
    span = (hi - lo) or 1
    n = len(values)
    xs = [pad + i * (w - 2 * pad) / max(n - 1, 1) for i in range(n)]
    y_of = lambda v: h - pad - (v - lo) / span * (h - 2 * pad)  # noqa: E731
    lines = "".join(f"<polyline class=sp points=\"{p}\" fill=none stroke-width=2.2 stroke-linejoin=round "
                    f"stroke-linecap=round />" for p in polylines(values, xs, y_of))
    last = next((i for i in range(n - 1, -1, -1) if values[i] is not None), None)
    dot = f"<circle class=spd cx=\"{xs[last]:.1f}\" cy=\"{y_of(float(values[last])):.1f}\" r=3 />" if last is not None else ""
    return f"<svg viewBox=\"0 0 {w} {h}\">{lines}{dot}</svg>"


def delta_html(data) -> str:
    delta = data.get("delta")
    if not delta:
        return ""
    tone = data.get("delta_tone") or ("ok" if str(delta).lstrip().startswith("+") else
                                      "bad" if str(delta).lstrip()[:1] in "-\u2212" else "hint")
    arrow = "\u25b2 " if tone == "ok" else "\u25bc " if tone == "bad" else ""
    return f"<div class=\"kd {tone}\">{arrow}{esc(delta)}</div>"


def render_details(data, words):
    body = header(data)
    if data.get("value") is not None:
        hero = (f"<div class=hero>{esc(fmt_num(data['value'], data.get('unit') or ''))}</div>"
                + (f"<div class=hl>{esc(data['value_label'])}</div>" if data.get("value_label") else ""))
        if data.get("trend"):
            body += f"<div class=kp><div>{hero}{delta_html(data)}</div>{sparkline(data['trend'])}</div>"
        else:
            body += hero + delta_html(data)
    status = data.get("status")
    if status:
        tone = status.get("tone") or "neutral"
        body += (f"<div><span class=\"pill {tone}\"><span class={tone}>{TONE_MARK.get(tone, '')}"
                 f"{esc(status['text'])}</span></span></div>")
    rows = []
    for row in data.get("rows") or []:
        tone = row.get("tone")
        cls = f" class={tone}" if tone in TONE_MARK else ""
        rows.append(f"<div class=row><span>{esc(row['label'])}</span><b{cls}>{TONE_MARK.get(tone or '', '')}"
                    f"{esc(fmt_num(row['value']))}</b></div>")
    if rows:
        body += "<div class=rows>" + "".join(rows) + "</div>"
    body += footer(data)
    if data.get("link"):
        body += f"<button class=lk id=lk>{esc(data['link']['label'])}</button>"
        # open: in_app (default) opens in Relay's browser; external / app ride in the URL's fragment (links.py).
        url = links.with_marker(data["link"]["url"], data["link"].get("open"))
        script = ("var TW=window.TelegramWidget,U=" + js_json(url)
                  + ";document.getElementById('lk').addEventListener('click',function(){TW&&TW.openLink&&"
                  "TW.openLink(U)});TW&&TW.ready()")
        return body, DET_CSS, script
    return with_actions(body, DET_CSS, None, data, words)


def text_details(data, words):
    lines = [data.get("title") or "", data.get("subtitle") or ""]
    if data.get("value") is not None:
        lines.append(f"{data.get('value_label') or data.get('title') or words.get('value', 'Value')}: {fmt_num(data['value'], data.get('unit') or '')}"
                     + (f" ({data['delta']})" if data.get("delta") else ""))
    if data.get("status"):
        lines.append(f"Status: {data['status']['text']}")
    lines += [f"{r['label']}: {fmt_num(r['value'])}" for r in data.get("rows") or []]
    if data.get("link"):
        lines.append(f"{data['link']['label']}: {data['link']['url']}")
    lines.append(data.get("note") or "")
    return "\n".join(x for x in lines if x)


# MARK: table

TABLE_CSS = (
    "table{width:100%;border-collapse:collapse;font-size:14px}"
    "th{font-weight:500;color:var(--sec);font-size:12px;text-align:left;padding:0 5px 5px;vertical-align:bottom}"
    "td{padding:6px 5px;border-top:1px solid var(--sep);vertical-align:top;overflow-wrap:break-word}"
    "th:first-child,td:first-child{padding-left:0}th:last-child,td:last-child{padding-right:0}"
    ".n{text-align:right;font-variant-numeric:tabular-nums}"
    "tr.hl td{font-weight:600;background:var(--fill)}tfoot td{font-weight:600;border-top:1px solid var(--hint)}"
    "th.pk{color:var(--acc);font-weight:700}td.pk{font-weight:600}"
)

_NUMERIC = re.compile(r"^[\s+\-\u2212]?[$€£₽¥]?\s?[\d\s\u202f\u00a0.,]+\s?(%|[a-zA-Zа-яА-Я$€£₽¥]{0,4})?$")


def is_numeric(cell) -> bool:
    if isinstance(cell, bool):
        return False
    if isinstance(cell, (int, float)):
        return True
    return bool(cell) and bool(_NUMERIC.match(str(cell))) and any(ch.isdigit() for ch in str(cell))


def table_columns(data) -> list[dict]:
    cols = [{"label": c} if isinstance(c, str) else dict(c) for c in data["columns"]]
    for i, col in enumerate(cols):
        if "align" not in col:
            cells = [r[i] for r in data["rows"] if i < len(r) and r[i] not in (None, "", "–", "-")]
            col["align"] = "right" if i > 0 and cells and all(is_numeric(c) for c in cells) else "left"
    return cols


def render_table(data, words):
    cols = table_columns(data)
    pick = data.get("recommended")

    def cls(i):
        names = (["n"] if cols[i]["align"] == "right" else []) + (["pk"] if pick == i else [])
        return f" class=\"{' '.join(names)}\"" if names else ""

    check = " \u2713"
    head = "".join(f"<th{cls(i)}>{esc(c['label'])}{check if pick == i else ''}</th>" for i, c in enumerate(cols))
    hl = data.get("highlight")
    rows = []
    for r_i, row in enumerate(data["rows"]):
        cells = "".join(f"<td{cls(i)}>{esc(fmt_num(cell))}</td>" for i, cell in enumerate(row))
        rows.append(f"<tr{' class=hl' if hl == r_i else ''}>{cells}</tr>")
    foot = ""
    if data.get("total"):
        foot = "<tfoot><tr>" + "".join(f"<td{cls(i)}>{esc(fmt_num(cell))}</td>"
                                       for i, cell in enumerate(data["total"])) + "</tr></tfoot>"
    body = header(data) + f"<table><thead><tr>{head}</tr></thead><tbody>{''.join(rows)}</tbody>{foot}</table>"
    return with_actions(body + footer(data), TABLE_CSS, None, data, words)


def text_table(data, words):
    cols = [c if isinstance(c, str) else c["label"] for c in data["columns"]]
    if data.get("recommended") is not None:
        cols[data["recommended"]] += " (recommended)"
    lines = [data["title"]] if data.get("title") else []
    lines.append("| " + " | ".join(cols) + " |")
    lines.append("|" + "---|" * len(cols))
    for row in data["rows"] + ([data["total"]] if data.get("total") else []):
        lines.append("| " + " | ".join(fmt_num(c) for c in row) + " |")
    return "\n".join(lines)


# MARK: chart (bar and line)

CHART_CSS = (
    ".bar{margin:0 0 9px}.bar:last-child{margin:0}.bl{display:flex;justify-content:space-between;gap:8px;font-size:14px;"
    "margin-bottom:3px}.bl span{overflow-wrap:break-word;min-width:0}.bl b{font-weight:500;"
    "font-variant-numeric:tabular-nums;white-space:nowrap}.bn{font-size:12px;color:var(--sec);margin-top:2px}"
    ".tr{height:8px;border-radius:4px;background:var(--fill);position:relative}.tr.t2{height:5px;margin-top:2px}"
    ".fi{position:absolute;top:0;bottom:0;border-radius:4px;background:var(--acc)}.t2 .fi{background:var(--hint)}"
    ".dim .fi{background:var(--hint)}.hlb .bl{font-weight:600}.hlb .bl b{font-weight:700}"
    ".tg{position:absolute;top:-3px;width:2px;height:14px;background:var(--fg);border-radius:1px}"
    ".zr{position:absolute;top:-2px;width:1px;height:12px;background:var(--hint)}"
    ".lg{display:flex;flex-wrap:wrap;gap:4px 12px;font-size:12px;color:var(--sec);margin-bottom:4px}"
    ".lg svg{display:inline-block;width:16px;height:6px;vertical-align:middle;margin-right:5px}"
    ".gl{stroke:var(--sep);stroke-width:1}.ax{fill:var(--sec);font-size:10px}"
    ".s0{stroke:var(--acc)}.s1{stroke:var(--hint)}.s2{stroke:var(--fg);stroke-dasharray:2 3}.d0{fill:var(--acc)}"
    ".d1{fill:var(--hint)}.d2{fill:var(--fg)}.vl{fill:var(--fg);font-size:11px;font-weight:600}"
)


def nice_range(lo: float, hi: float) -> tuple[float, float, float]:
    """(min, max, step) of an axis with about 3 intervals on round numbers."""
    if hi == lo:
        hi, lo = hi + 1, lo - 1 if lo != 0 else 0
    raw = (hi - lo) / 3
    mag = 10 ** math.floor(math.log10(raw))
    step = next(m * mag for m in (1, 2, 2.5, 5, 10) if m * mag >= raw)
    return math.floor(lo / step) * step, math.ceil(hi / step) * step, step


def _axis_label(v: float, unit: str) -> str:
    text = f"{v / 1000:g}k" if abs(v) >= 10000 else f"{v:g}"
    return text.replace("-", "\u2212") + (unit if unit[:1] in "%°" else "")


def legend(series) -> str:
    if len(series) < 2:
        return ""
    return "<div class=lg>" + "".join(
        f"<span><svg viewBox=\"0 0 16 6\"><line class=s{k} x1=0 x2=16 y1=3 y2=3 stroke-width=3 /></svg>"
        f"{esc(s.get('name') or f'#{k + 1}')}</span>" for k, s in enumerate(series)) + "</div>"


def render_bars(data, words):
    labels, series = data["labels"], data["series"]
    unit = data.get("unit") or ""
    order = list(range(len(labels)))
    main = series[0]["values"]
    if data.get("sort") == "desc":
        order.sort(key=lambda i: -(main[i] or 0))
    elif data.get("sort") == "asc":
        order.sort(key=lambda i: main[i] or 0)
    values = [float(v) for s in series for v in s["values"] if v is not None]
    target = data.get("target")
    lo = min([0.0] + values + ([float(target)] if target is not None else []))
    hi = max([0.0] + values + ([float(target)] if target is not None else []))
    span = (hi - lo) or 1.0
    zero = -lo / span * 100
    hl = data.get("highlight")
    rows = []
    for i in order:
        is_hl = hl is not None and (hl == i if isinstance(hl, int) else hl == labels[i])
        cls = "bar hlb" if is_hl else ("bar dim" if hl is not None else "bar")
        displays = series[0].get("display") or []
        shown = displays[i] if i < len(displays) and displays[i] else fmt_num(main[i], unit)
        if len(series) > 1 and series[1]["values"][i] is not None:
            displays2 = series[1].get("display") or []
            shown2 = displays2[i] if i < len(displays2) and displays2[i] else fmt_num(series[1]["values"][i], unit)
            shown = f"{shown} · {shown2}"
        tracks = ""
        for k, s in enumerate(series):
            v = s["values"][i]
            fill = ""
            if v is not None:
                v = float(v)
                left = min(zero, (v - lo) / span * 100)
                width = max(abs(v) / span * 100, 0.8 if v else 0)
                fill = f"<div class=fi style=\"left:{left:.1f}%;width:{width:.1f}%\"></div>"
            extra = ""
            if k == 0 and target is not None:
                extra += f"<div class=tg style=\"left:{(float(target) - lo) / span * 100:.1f}%\"></div>"
            if k == 0 and lo < 0:
                extra += f"<div class=zr style=\"left:{zero:.1f}%\"></div>"
            tracks += f"<div class=\"tr{' t2' if k else ''}\">{fill}{extra}</div>"
        notes = data.get("notes") or []
        note = f"<div class=bn>{esc(notes[i])}</div>" if i < len(notes) and notes[i] else ""
        rows.append(f"<div class=\"{cls}\"><div class=bl><span>{esc(labels[i])}</span><b>{esc(shown)}</b></div>"
                    f"{tracks}{note}</div>")
    note = data.get("note") or ""
    if target is not None and not note:
        note = f"{words['target']}: {fmt_num(target, unit)}"
    leg = ""
    if len(series) > 1:
        leg = ("<div class=lg>" + "".join(
            f"<span><svg viewBox=\"0 0 16 6\"><rect x=0 y=0 width=16 height=6 rx=3 class=d{k} /></svg>"
            f"{esc(s.get('name') or f'#{k + 1}')}</span>" for k, s in enumerate(series)) + "</div>")
    return header(data) + leg + "<div>" + "".join(rows) + "</div>" + (f"<div class=note>{esc(note)}</div>" if note else "")


def render_line(data, words):
    series, labels = data["series"], data["labels"]
    unit = data.get("unit") or ""
    n = len(labels)
    allv = [float(v) for s in series for v in s["values"] if v is not None]
    w, h = 320, 150
    left, right, top, bottom = 34, 34, 8, 20
    lo, hi, step = nice_range(min(allv), max(allv))
    if data.get("zero", True) and lo > 0 and min(allv) >= 0 and min(allv) < (max(allv) - min(allv)) * 1.5:
        lo, hi, step = nice_range(0.0, hi)
    xs = [left + i * (w - left - right) / max(n - 1, 1) for i in range(n)]
    y_of = lambda v: top + (hi - v) / (hi - lo) * (h - top - bottom)  # noqa: E731
    out = [f"<svg viewBox=\"0 0 {w} {h}\">"]
    v = lo
    while v <= hi + step / 2:
        y = y_of(v)
        out.append(f"<line class=gl x1={left} x2={w - right + 4} y1=\"{y:.1f}\" y2=\"{y:.1f}\" />")
        out.append(f"<text class=ax x={left - 5} y=\"{y + 3.5:.1f}\" text-anchor=end>{esc(_axis_label(v, unit))}</text>")
        v += step
    picks = sorted({0, n - 1} | ({(n - 1) // 2} if n >= 5 else set()))
    for i in picks:
        anchor = "start" if i == 0 else "end" if i == n - 1 else "middle"
        out.append(f"<text class=ax x=\"{xs[i]:.1f}\" y={h - 5} text-anchor={anchor}>{esc(labels[i])}</text>")
    ends = []
    for s in series:
        last = next((i for i in range(len(s["values"]) - 1, -1, -1) if s["values"][i] is not None), None)
        ends.append(None if last is None else y_of(float(s["values"][last])))
    for k, s in enumerate(series):
        for p in polylines(s["values"], xs, y_of):
            out.append(f"<polyline class=s{k} points=\"{p}\" fill=none stroke-width=2.2 stroke-linejoin=round "
                       f"stroke-linecap=round />")
        last = next((i for i in range(len(s["values"]) - 1, -1, -1) if s["values"][i] is not None), None)
        if last is not None:
            y = y_of(float(s["values"][last]))
            out.append(f"<circle class=d{k} cx=\"{xs[last]:.1f}\" cy=\"{y:.1f}\" r=3 />")
            clash = any(ends[j] is not None and abs(ends[j] - y) < 12 for j in range(k))
            if not clash:
                out.append(f"<text class=vl x=\"{xs[last] + 5:.1f}\" y=\"{y + 4:.1f}\">"
                           f"{esc(_axis_label(float(s['values'][last]), unit))}</text>")
    out.append("</svg>")
    return header(data) + legend(series) + "".join(out) + (f"<div class=note>{esc(data['note'])}</div>"
                                                           if data.get("note") else "")


def render_chart(data, words):
    body = render_line(data, words) if data.get("kind") == "line" else render_bars(data, words)
    return with_actions(body, CHART_CSS, None, data, words)


def text_chart(data, words):
    unit = data.get("unit") or ""
    lines = [data["title"]] if data.get("title") else []
    for s in data["series"]:
        pts = [f"{data['labels'][i]}: {fmt_num(v, unit)}" for i, v in enumerate(s["values"]) if v is not None]
        lines.append((f"{s['name']}: " if s.get("name") else "") + ", ".join(pts))
    if data.get("target") is not None:
        lines.append(f"{words['target']}: {fmt_num(data['target'], unit)}")
    return "\n".join(lines)


# MARK: flow (boxes and arrows) and sequence (lanes)

FLOW_CSS = (
    ".fn{border:1.5px solid var(--sep);border-radius:10px;padding:7px 10px}.fn b{font-weight:600;display:block;"
    "overflow-wrap:break-word}.fn span{display:block;font-size:13px;color:var(--sec);overflow-wrap:break-word}"
    ".fn.accent{border-color:var(--acc)}.fn.ok{border-color:var(--ok)}.fn.bad{border-color:var(--bad)}"
    ".fn.warn{border-color:var(--warn)}.fn.ok b i{color:var(--ok)}.fn.bad b i{color:var(--bad)}"
    ".fn.warn b i{color:var(--warn)}.fn b i{font-style:normal}"
    ".fa{display:flex;align-items:center;gap:8px;margin-left:13px;min-height:26px;font-size:12px;color:var(--sec)}"
    ".fa svg{width:16px;height:26px;flex:none}.fa .al{stroke:var(--hint);stroke-width:2}.fa .ah{fill:var(--hint)}"
)

ARROW_SVG = ("<svg viewBox=\"0 0 16 26\"><line class=al x1=8 x2=8 y1=0 y2=19 />"
             "<polygon class=ah points=\"3,18 13,18 8,26\" /></svg>")


def render_flow(data, words):
    out = []
    for i, node in enumerate(data["nodes"]):
        if i:
            out.append(f"<div class=fa>{ARROW_SVG}<span>{esc(node.get('via') or '')}</span></div>")
        tone = node.get("tone") or ""
        mark = f"<i>{TONE_MARK[tone]}</i>" if tone in TONE_MARK else ""
        detail = f"<span>{esc(node['detail'])}</span>" if node.get("detail") else ""
        out.append(f"<div class=\"fn {tone}\"><b>{mark}{esc(node['label'])}</b>{detail}</div>")
    return with_actions(header(data) + "".join(out) + footer(data), FLOW_CSS, None, data, words)


def text_flow(data, words):
    lines = [data["title"]] if data.get("title") else []
    for i, node in enumerate(data["nodes"]):
        if i:
            lines.append("   ↓ " + (node.get("via") or ""))
        lines.append(node["label"] + (f" ({node['detail']})" if node.get("detail") else ""))
    return "\n".join(lines)


SEQ_CSS = (
    ".lh{fill:var(--fill);stroke:var(--sep)}.lt{fill:var(--fg);font-size:12px;font-weight:600}"
    ".ll{stroke:var(--sep);stroke-dasharray:3 3}.ma{stroke:var(--fg);stroke-width:1.5}"
    ".mr{stroke:var(--hint);stroke-width:1.5;stroke-dasharray:4 3}.mh{fill:var(--fg)}.mhr{fill:var(--hint)}"
    ".mt{fill:var(--fg);font-size:11px}.mt.mc{font-size:10px}.nb{fill:var(--fill);stroke:var(--sep)}"
)
SEQ_W = 320
SEQ_MAX_LINES = 3


def wrap_words(text: str, chars: int, fill: bool = True) -> list[str]:
    words_, lines, cur = str(text).split(), [], ""
    for word in words_:
        while len(word) > chars:  # a word longer than the line: fill the current line with its start, then split
            room = chars - len(cur) - 1 if cur else chars
            if fill and room >= 4:
                lines.append(f"{cur} {word[:room]}" if cur else word[:room])
                word = word[room:]
            else:
                if cur:
                    lines.append(cur)
                lines.append(word[:chars])
                word = word[chars:]
            cur = ""
        if cur and len(cur) + 1 + len(word) > chars:
            lines.append(cur)
            cur = word
        else:
            cur = f"{cur} {word}" if cur else word
    if cur:
        lines.append(cur)
    return lines or [""]


# The sequence's two densities: (label font px, line px, gap after a message, gap after a note, px per character).
SEQ_NORMAL = (11, 14, 16, 10, 6.1)
SEQ_COMPACT = (10, 12, 10, 6, 5.5)
SEQ_MAX_PX = 340  # the SVG never scales past this width (text stays at its size on a wide bubble)


def seq_layout(data, compact: bool | None = None) -> tuple[list, list, float, float]:
    """(rows, lane centres, lane width, height): each message's wrapped lines and its y. Pure, so the schema check and
    the renderer agree on what fits. ``compact`` (default: data's own ``_compact``) is the denser drawing the gate
    falls back to when the normal one is taller than the bubble."""
    compact = bool(data.get("_compact")) if compact is None else compact
    _, line, gap_msg, gap_note, per_char = SEQ_COMPACT if compact else SEQ_NORMAL
    lanes = data["lanes"]
    lane_w = SEQ_W / len(lanes)
    cx = [lane_w * (i + 0.5) for i in range(len(lanes))]
    index = {name: i for i, name in enumerate(lanes)}
    y = 32 if compact else 34
    rows = []
    for m in data["messages"]:
        a, b = index[m["from"]], index[m["to"]]
        if a == b:
            chars = max(int(min(lane_w * 1.6, SEQ_W - 8) / (per_char + 0.1)), 8)
            lines = wrap_words(m["label"], chars)
            hgt = (line - 4) + line * len(lines)
            rows.append(("note", a, b, lines, y, hgt, m, chars))
            y += hgt + gap_note
        else:
            chars = max(int(abs(cx[b] - cx[a]) / per_char), 6)
            lines = wrap_words(m["label"], chars)
            rows.append(("msg", a, b, lines, y, line * len(lines) + line, m, chars))
            y += line * len(lines) + gap_msg
    return rows, cx, lane_w, y + 4


def render_sequence(data, words):
    rows, cx, lane_w, h = seq_layout(data)
    font, line = (SEQ_COMPACT if data.get("_compact") else SEQ_NORMAL)[:2]
    mt = "\"mt mc\"" if data.get("_compact") else "mt"
    w = SEQ_W
    out = []
    for i, name in enumerate(data["lanes"]):
        out.append(f"<line class=ll x1=\"{cx[i]:.1f}\" x2=\"{cx[i]:.1f}\" y1=26 y2=\"{h:.0f}\" />")
        out.append(f"<rect class=lh x=\"{lane_w * i + 4:.1f}\" y=1 width=\"{lane_w - 8:.1f}\" height=25 rx=7 />")
        out.append(f"<text class=lt x=\"{cx[i]:.1f}\" y=18 text-anchor=middle>{esc(name)}</text>")
    for kind, a, b, lines, y0, hgt, m, _ in rows:
        if kind == "note":
            nw = min(lane_w * 1.6, w - 8)
            x0 = min(max(cx[a] - nw / 2, 4), w - 4 - nw)
            out.append(f"<rect class=nb x=\"{x0:.1f}\" y=\"{y0:.1f}\" width=\"{nw:.1f}\" height={hgt} rx=6 />")
            for k, ln in enumerate(lines):
                out.append(f"<text class={mt} x=\"{x0 + nw / 2:.1f}\" y=\"{y0 + line + 2 + line * k:.1f}\" "
                           f"text-anchor=middle>{esc(ln)}</text>")
            continue
        ret = m.get("style") == "return"
        ly = y0 + line * len(lines) + 2
        x1, x2 = cx[a], cx[b]
        d = 1 if x2 > x1 else -1
        out.append(f"<line class={'mr' if ret else 'ma'} x1=\"{x1 + 2 * d:.1f}\" x2=\"{x2 - 7 * d:.1f}\" "
                   f"y1=\"{ly:.1f}\" y2=\"{ly:.1f}\" />")
        out.append(f"<polygon class={'mhr' if ret else 'mh'} points=\"{x2 - d:.1f},{ly:.1f} {x2 - 8 * d:.1f},"
                   f"{ly - 4:.1f} {x2 - 8 * d:.1f},{ly + 4:.1f}\" />")
        mid = (x1 + x2) / 2
        for k, ln in enumerate(lines):
            out.append(f"<text class={mt} x=\"{mid:.1f}\" y=\"{y0 + line - 4 + line * k:.1f}\" text-anchor=middle>{esc(ln)}</text>")
    style = f" style=\"max-width:{SEQ_MAX_PX}px\""
    svg = f"<svg viewBox=\"0 0 {w} {h:.0f}\"{style}>" + "".join(out) + "</svg>"
    return with_actions(header(data) + svg + footer(data), SEQ_CSS, None, data, words)


def text_sequence(data, words):
    lines = [data["title"]] if data.get("title") else []
    lines.append("Parties: " + ", ".join(data["lanes"]))
    for n, m in enumerate(data["messages"], 1):
        arrow = "(note)" if m["from"] == m["to"] else f"-> {m['to']}"
        lines.append(f"{n}. {m['from']} {arrow}: {m['label']}")
    return "\n".join(lines)


# MARK: annotated

ANN_CSS = (
    ".im{position:relative;border-radius:10px;overflow:hidden;background:var(--fill)}"
    ".im img{display:block;width:100%;height:auto}"
    ".cm{position:absolute;width:22px;height:22px;margin:-11px 0 0 -11px;border-radius:11px;background:var(--btn);"
    "color:var(--btnt);font:700 12px/18px system-ui,sans-serif;text-align:center;border:2px solid #fff;"
    "box-sizing:border-box}"
    ".lg2{list-style:none;margin:8px 0 0;padding:0}.lg2 li{position:relative;padding:3px 0 3px 28px;font-size:14px;"
    "overflow-wrap:break-word}.lg2 i{position:absolute;left:0;top:3px;width:20px;height:20px;border-radius:10px;"
    "background:var(--btn);color:var(--btnt);font:700 11px/20px system-ui,sans-serif;text-align:center;"
    "font-style:normal}.lg2 span{color:var(--sec);font-size:13px;display:block}"
) + WF_CSS


def render_annotated(data, words):
    legend_items = []
    if data.get("image"):
        marks = []
        for n, c in enumerate(data.get("callouts") or [], 1):
            x = min(max(float(c["x"]) * 100, 4), 96)
            y = min(max(float(c["y"]) * 100, 4), 96)
            marks.append(f"<span class=cm style=\"left:{x:.1f}%;top:{y:.1f}%\">{n}</span>")
            legend_items.append((n, c["label"], c.get("detail")))
        figure = f"<div class=im>{img_tag(data['image'], data.get('_size'))}{''.join(marks)}</div>"
    else:
        rows = [[dict(b) for b in r] for r in data["rows"]]
        numbers = {}
        n = 0
        for row in rows:
            for block in row:
                if block.get("note"):
                    n += 1
                    numbers[id(block)] = n
                    legend_items.append((n, block["note"], block.get("detail")))
        figure = wireframe(rows, numbers)
    items = "".join(f"<li><i>{n}</i>{esc(label)}" + (f"<span>{esc(detail)}</span>" if detail else "") + "</li>"
                    for n, label, detail in legend_items)
    body = header(data) + figure + (f"<ol class=lg2>{items}</ol>" if items else "") + footer(data)
    return with_actions(body, ANN_CSS, None, data, words)


def text_annotated(data, words):
    lines = [data["title"]] if data.get("title") else []
    if data.get("image"):
        lines += [f"{n}. {c['label']}" + (f": {c['detail']}" if c.get("detail") else "")
                  for n, c in enumerate(data.get("callouts") or [], 1)]
    else:
        n = 0
        for row in data["rows"]:
            for block in row:
                if block.get("note"):
                    n += 1
                    lines.append(f"{n}. {block['label']}: {block['note']}" + (f" ({block['detail']})" if block.get("detail") else ""))
    return "\n".join(lines)


# MARK: cards (items with photos, prices, links)

CARDS_CSS = (
    ".cdi{display:flex;gap:10px;align-items:center;padding:9px 0;border-top:1px solid var(--sep)}"
    ".cdi:first-child{border-top:0;padding-top:2px}.cdi:last-child{padding-bottom:2px}"
    ".cdim{width:56px;height:56px;flex:none;border-radius:10px;overflow:hidden;background:var(--fill)}"
    ".cdim img{width:100%;height:100%;object-fit:cover;display:block}"
    ".cdb{flex:1;min-width:0}"
    ".cdt{display:flex;align-items:baseline;gap:6px;flex-wrap:wrap}"
    ".cdn{font-weight:600;font-size:15px;line-height:1.25;overflow-wrap:break-word}"
    ".cdg{font-size:11px;font-weight:600;padding:1px 6px;border-radius:8px;background:var(--fill);color:var(--sec);"
    "white-space:nowrap}.cdg.ok{background:var(--okb);color:var(--ok)}.cdg.bad{background:var(--badb);color:var(--bad)}"
    ".cdg.warn{background:var(--warnb);color:var(--warn)}"
    ".cds{font-size:13px;color:var(--sec);line-height:1.3;margin-top:1px;overflow-wrap:break-word}"
    ".cdd{font-size:13px;line-height:1.3;margin-top:2px;overflow-wrap:break-word}"
    ".cdv{font-size:15px;font-weight:700;margin-top:3px;font-variant-numeric:tabular-nums;overflow-wrap:anywhere}"
    ".cda{color:var(--sec);font-size:18px;flex:none;margin-left:2px}"
    ".cdgrid{display:grid;grid-template-columns:1fr 1fr;gap:8px}"
    ".cdgc{min-width:0;background:var(--fill);border-radius:12px;overflow:hidden}"
    ".cdgi{height:88px;background:var(--fill);overflow:hidden}"
    ".cdgi img{width:100%;height:100%;object-fit:cover;display:block}"
    ".cdgb{padding:6px 8px 8px}.cdgb .cdn{font-size:13px}.cdgb .cds{font-size:11.5px}.cdgb .cdv{font-size:14px;"
    "margin-top:2px}.cdgb .cdg{font-size:10px}"
    ".cdc{overflow:hidden;touch-action:pan-y;position:relative}"
    ".cdt2{display:flex;gap:8px;position:relative;left:0}"
    ".cdc .cdgc{flex:0 0 78%;box-sizing:border-box}.cdc .cdgi{height:150px}"
    ".cdc .cdgi img{object-fit:contain}"
    ".cdnv{display:flex;align-items:center;justify-content:center;gap:8px;margin-top:4px}"
    ".cdnb{min-height:30px;min-width:36px;padding:0 10px;border-radius:8px;background:var(--fill);color:var(--fg);"
    "font-size:17px;line-height:1}.cdnb.off{color:var(--sep)}"
    ".cddot{display:flex;align-items:center;gap:5px}"
    ".cddot i{width:6px;height:6px;border-radius:3px;background:var(--sep)}"
    ".cddot i.on{background:var(--btn)}"
)

# A card's own button (row:<id> to the bot), registered first: it stops the tap there, so the card's link does not
# open as well.
ROW_BUTTON_CSS = (".lra{font:inherit;font-size:13px;font-weight:600;border:0;border-radius:8px;background:var(--fill);"
                  "color:var(--acc);padding:5px 9px;min-height:30px;margin-top:6px;cursor:pointer}.lra:disabled{color:var(--sec)}")
ROW_BUTTON_JS = ("document.addEventListener('click',function(ev){var t=ev.target&&ev.target.closest&&ev.target.closest('[data-r]');"
                 "if(!t)return;ev.stopImmediatePropagation();ev.preventDefault();var TW=window.TelegramWidget;"
                 "if(t.disabled||!TW||!TW.request)return;t.disabled=true;var l=t.textContent;t.textContent='\u2026';"
                 "TW.request('row:'+t.getAttribute('data-r')).then(function(){t.textContent='\u2713 '+l},"
                 "function(){t.disabled=false;t.textContent=l})},true);\n")
CARD_CLICK_JS = (
    "var TW=window.TelegramWidget;document.addEventListener('click',function(ev){var t=ev.target&&ev.target.closest&&"
    "ev.target.closest('[data-u]');if(!t)return;var u=t.getAttribute('data-u');if(u&&TW&&TW.openLink)TW.openLink(u)});"
)

CAROUSEL_JS = (
    "var TW=window.TelegramWidget,cdv=document.getElementById('cdc'),cdt=document.getElementById('cdt'),"
    "cdp=document.getElementById('cdp'),cdnx=document.getElementById('cdnext'),cdd=document.getElementById('cdd');"
    "var cdi=0,cdn=cdt?cdt.children.length:0,cddt=cdd?cdd.children:[],cdp0=null,cdm=0,cdsup=0;"
    "function cdw(){return(cdv&&cdv.clientWidth)||260}"
    "function cds(){return cdw()*0.78+8}"
    "function cddr(x){if(cdt)cdt.style.left=Math.round(x)+'px'}"
    "function cdgo(k){if(!cdn)return;cdi=Math.max(0,Math.min(cdn-1,k));cddr(-cdi*cds());"
    "for(var j=0;j<cddt.length;j++)cddt[j].className=(j===cdi?'on':'');"
    "if(cdp)cdp.className='cdnb'+(cdi===0?' off':'');if(cdnx)cdnx.className='cdnb'+(cdi===cdn-1?' off':'');}"
    "if(cdv&&cdt){cdv.addEventListener('pointerdown',function(e){cdsup=0;"
    "if(e.target&&e.target.closest&&e.target.closest('button'))return;"
    "cdp0={id:e.pointerId,x:e.clientX,s:-cdi*cds(),t:Date.now()};cdm=0;"
    "try{cdv.setPointerCapture(e.pointerId)}catch(_){}});"
    "cdv.addEventListener('pointermove',function(e){if(!cdp0||e.pointerId!==cdp0.id)return;"
    "var dx=e.clientX-cdp0.x;if(Math.abs(dx)>6)cdm=1;var x=cdp0.s+dx;"
    "if(x>0)x=x/3;var mx=-(cdn-1)*cds();if(x<mx)x=mx+(x-mx)/3;cddr(x);});"
    "cdv.addEventListener('pointerup',function(e){if(!cdp0||e.pointerId!==cdp0.id)return;"
    "var dx=e.clientX-cdp0.x,s=cds(),fast=Math.abs(dx)>24&&Date.now()-cdp0.t<250;cdp0=null;"
    "cdgo(dx<-s*0.25||(fast&&dx<0)?cdi+1:dx>s*0.25||(fast&&dx>0)?cdi-1:cdi);if(cdm)cdsup=1;});"
    "cdv.addEventListener('pointercancel',function(){if(cdp0){cdp0=null;cdgo(cdi)}});}"
    "if(cdp)cdp.addEventListener('click',function(){cdgo(cdi-1)});"
    "if(cdnx)cdnx.addEventListener('click',function(){cdgo(cdi+1)});"
    "document.addEventListener('pointerdown',function(){cdsup=0},true);"
    "document.addEventListener('click',function(ev){"
    "if(cdsup){cdsup=0;if(ev.stopPropagation)ev.stopPropagation();if(ev.preventDefault)ev.preventDefault();return;}"
    "var t=ev.target&&ev.target.closest&&ev.target.closest('[data-u]');if(!t)return;var u=t.getAttribute('data-u');"
    "if(u&&TW&&TW.openLink)TW.openLink(u);},true);"
    "cdgo(0);"
)


def _card_tone(item) -> str:
    tone = item.get("tone")
    return tone if tone in ("ok", "bad", "warn") else ""


def _card_badge(item) -> str:
    badge = item.get("badge")
    if not badge:
        return ""
    tone = _card_tone(item)
    mark = TONE_MARK.get(tone, "") if tone in TONE_MARK else ""
    return f"<span class=\"cdg {tone}\">{mark}{esc(badge)}</span>"


def render_cards(data, words):
    layout = data.get("layout") or "list"
    grid = layout == "grid"
    carousel = layout == "carousel"
    items_html = []
    has_url = False
    for item in data["items"]:
        url = ""
        if item.get("url"):
            url, _problem = links.widget_link(item["url"], item.get("open"))
            url = url or ""
        has_url = has_url or bool(url) or bool(item.get("action"))
        ua = f" data-u=\"{esc(url)}\"" if url else ""
        arrow = ("<span class=cda>" + ("\u2197" if item.get("open") in ("external", "app") else "\u203a") + "</span>") if url else ""
        act = (f"<button type=button class=lra data-r=\"{esc(item['action']['id'])}\">{esc(item['action']['label'])}</button>"
               if isinstance(item.get("action"), dict) and item["action"].get("id") else "")
        badge = _card_badge(item)
        title = f"<span class=cdn>{esc(item['title'])}</span>"
        sub = f"<div class=cds>{esc(item['subtitle'])}</div>" if item.get("subtitle") else ""
        detail = f"<div class=cdd>{esc(item['detail'])}</div>" if item.get("detail") else ""
        value = (f"<div class=cdv>{esc(fmt_num(item['value'], item.get('unit') or ''))}</div>"
                 if item.get("value") is not None else "")
        if grid or carousel:
            image = (f"<div class=cdgi>{img_tag(item['image'], (180, 150) if carousel else (120, 88))}</div>"
                     if item.get("image") else "")
            inner = f"<div class=cdgb><div class=cdt>{title}{badge}</div>{sub}{detail}{value}{act}</div>"
            items_html.append(f"<div class=cdgc{ua}>{image}{inner}</div>")
        else:
            image = (f"<div class=cdim>{img_tag(item['image'], (56, 56))}</div>" if item.get("image") else "")
            inner = f"<div class=cdt>{title}{badge}</div>{sub}{detail}{value}{act}"
            items_html.append(f"<div class=cdi{ua}>{image}<div class=cdb>{inner}</div>{arrow}</div>")
    if carousel:
        dots = "".join("<i class=on></i>" if i == 0 else "<i></i>" for i in range(len(data["items"])))
        nav = ("<div class=cdnv><button type=button class=\"cdnb\" id=cdp>&lsaquo;</button>"
               f"<span class=cddot id=cdd>{dots}</span>"
               "<button type=button class=\"cdnb\" id=cdnext>&rsaquo;</button></div>")
        list_html = f"<div class=cdc id=cdc><div class=cdt2 id=cdt>{''.join(items_html)}</div></div>{nav}"
    elif grid:
        list_html = f"<div class=cdgrid>{''.join(items_html)}</div>"
    else:
        list_html = "".join(items_html)
    body = header(data) + list_html + footer(data)
    body, css, script = with_actions(body, CARDS_CSS + ROW_BUTTON_CSS, None, data, words)
    row_js = ROW_BUTTON_JS if any(isinstance(i.get("action"), dict) for i in data["items"]) else ""
    if carousel:
        script = row_js + ((script + CAROUSEL_JS) if script else (CAROUSEL_JS + READY_SCRIPT))
    elif has_url:
        script = row_js + ((script + CARD_CLICK_JS) if script else (CARD_CLICK_JS + READY_SCRIPT))
    return body, css, script


def text_cards(data, words):
    lines = [data.get("title") or "", data.get("subtitle") or ""]
    for item in data["items"]:
        bits = [item["title"]]
        if item.get("subtitle"):
            bits.append(item["subtitle"])
        if item.get("detail"):
            bits.append(item["detail"])
        if item.get("value") is not None:
            bits.append(fmt_num(item["value"], item.get("unit") or ""))
        if item.get("badge"):
            bits.append(item["badge"])
        line = " — ".join(bits[:2]) + ("; " + "; ".join(bits[2:]) if len(bits) > 2 else "")
        if item.get("url"):
            line += f" ({item['url']})"
        lines.append("- " + line)
    lines.append(data.get("note") or "")
    return "\n".join(x for x in lines if x)


# MARK: calculator (live client-side sliders and toggles, computed outputs, optional chart)

CALC_CSS = (
    ".co .col{font-size:12px;color:var(--sec)}"
    ".co .oh{display:block;font-size:26px;font-weight:700;line-height:1.15;font-variant-numeric:tabular-nums;"
    "overflow-wrap:break-word}.co .oh.ok{color:var(--ok)}.co .oh.bad{color:var(--bad)}"
    ".co .com{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin:2px 0 6px}"
    ".co .comi{min-width:0}.co .om{display:block;font-size:15px;font-weight:600;font-variant-numeric:tabular-nums;"
    "overflow-wrap:break-word}.co .om.ok{color:var(--ok)}.co .om.bad{color:var(--bad)}"
    ".csr{margin:8px 0 2px}.csh{display:flex;justify-content:space-between;gap:10px;align-items:baseline;"
    "font-size:14px;font-weight:600}.csv{font-weight:600;font-variant-numeric:tabular-nums;white-space:nowrap}"
    ".cst{position:relative;height:24px;margin:1px 12px 0;touch-action:pan-y}"
    ".csl{position:absolute;left:0;right:0;top:9px;height:6px;border-radius:3px;background:var(--fill)}"
    ".csf{position:absolute;left:0;top:9px;height:6px;border-radius:3px;background:var(--acc)}"
    ".csk{position:absolute;top:2px;width:20px;height:20px;margin-left:-10px;border-radius:10px;background:#fff;"
    "border:2px solid var(--acc);box-sizing:border-box;box-shadow:0 1px 3px rgba(0,0,0,.25)}"
    ".ctg{display:flex;align-items:center;gap:9px;width:100%;margin:6px 0 0;padding:5px 0;background:none;"
    "border:0;color:var(--fg);font:inherit;text-align:left;min-height:32px}"
    ".ctg .ctk{width:36px;height:22px;flex:none;border-radius:11px;background:var(--fill);position:relative;"
    "box-sizing:border-box;border:1px solid var(--sep)}"
    ".ctg .ctk i{position:absolute;left:2px;top:2px;width:16px;height:16px;border-radius:8px;background:var(--hint);"
    "color:var(--btnt);font:700 11px/16px system-ui,sans-serif;text-align:center;font-style:normal}"
    ".ctg.on .ctk{background:var(--btn);border-color:var(--btn)}.ctg.on .ctk i{left:16px;background:#fff;color:var(--btn)}"
    ".ctg span{font-size:14px;overflow-wrap:break-word;min-width:0}"
    ".ccb{margin:6px 0 2px}.ccb svg{display:block;width:100%;max-width:360px;height:auto}"
    ".ccb .clg{display:flex;flex-wrap:wrap;gap:4px 12px;font-size:12px;color:var(--sec);margin-top:2px}"
    ".ccb .clg svg{display:inline-block;width:16px;height:6px;vertical-align:middle;margin-right:5px}"
    ".cgl{stroke:var(--sep);stroke-width:1}.cax{fill:var(--sec);font-size:10px}"
    ".cs0{stroke:var(--acc)}.cs1{stroke:var(--hint);stroke-dasharray:4 3}"
    ".ca0{fill:var(--acc);opacity:.14}.ca1{fill:var(--hint);opacity:.10}.cb0{fill:var(--acc)}.cb1{fill:var(--hint)}"
    ".cd0{fill:var(--acc)}.cd1{fill:var(--hint)}"
    ".crst{width:100%;margin-top:8px;background:var(--fill);color:var(--fg)}"
)

CALC_JS = r"""var TW=window.TelegramWidget,W=__WORDS__,D=__DATA__,doc=document,I=D.inputs||[],G=D.toggles||[],ii=[],ti=[],V={},B={},rf={};
for(var z=0;z<I.length;z++){ii.push(I[z].id);V[I[z].id]=I[z].value}
for(z=0;z<G.length;z++){ti.push(G[z].id);B[G[z].id]=!!G[z].value}
var LI=D.let||{},li=Object.keys(LI),an=ii.concat(ti),ln=an.concat(li);
var FK=['min','max','abs','round','floor','ceil','pow','sqrt','log','exp'],FV=[function(){return Math.min.apply(null,arguments)},function(){return Math.max.apply(null,arguments)},Math.abs,function(x,n){var p=Math.pow(10,Math.round(Number(n)||0));return Math.round(x*p)/p},Math.floor,Math.ceil,Math.pow,Math.sqrt,Math.log,Math.exp];
function esc(x){return String(x==null?'':x).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function mk(x,n,e){var b=String(x).replace(/\^/g,'**');try{return Function.apply(null,n.concat(FK,e||[],'return ('+b+')'))}catch(x2){return function(){return NaN}}}
function ev(fn,a,e){try{var g=a.slice();g.push.apply(g,FV);if(e!==undefined)g.push(e);var r=fn.apply(null,g);return typeof r=='number'?r:NaN}catch(x3){return NaN}}
var of=(D.outputs||[]).map(function(o){return mk(o.expr,ln)}),lf=li.map(function(k){return mk(LI[k],ln)}),cf=(D.chart&&D.chart.series)?D.chart.series.map(function(s){return mk(s.expr,ln,[(D.chart.kind||'line')=='bar'?'i':'n'])}):[];
function fmt(x,f,u){if(typeof x!='number'||!isFinite(x))return '\u2014';var g=x<0;x=Math.abs(x);var s=x.toFixed(f=='int'?0:2).split('.');var p=s[0].replace(/\B(?=(\d{3})+(?!\d))/g,'\u00a0');var q=s[1]?s[1].replace(/0+$/,''):'';s=q?p+','+q:p;if(g)s='\u2212'+s;if(u)s+=(u=='%'||u=='\u00b0'?u:'\u00a0'+u);return s}
function af(x,u){var a=Math.abs(x),s;if(a>=1e9)s=Math.round(x/1e8)/10;else if(a>=1e6)s=Math.round(x/1e6*100)/100;if(a>=1e6)s=String(s).replace('.',',')+' '+(a>=1e9?W.billion:W.million);else if(a>=1e4)s=Math.round(x/1e3)+' '+W.thousand;else s=(Math.round(x*100)/100).toString().replace('.',',');if(u&&a<1e4)s+=(u=='%'?'':' ')+u;return s}
function vv(){var a=[],l=[],k,q;for(k=0;k<ii.length;k++)a.push(V[ii[k]]);for(k=0;k<ti.length;k++)a.push(B[ti[k]]);for(k=0;k<lf.length;k++){q=a.concat(l);while(q.length<ln.length)q.push(0);l.push(ev(lf[k],q))}return a.concat(l)}
function outs(){var x=vv(),h='';for(var k=0;k<D.outputs.length;k++){var o=D.outputs[k],v=ev(of[k],x),t=fmt(v,o.format||'number',o.unit||'');if(o.signed&&v>0)t='+'+t;var c=o.tone=='ok'?' ok':(o.tone=='bad'?' bad':'');if(k==0)h+='<div><span class=col>'+esc(o.label)+'</span><b class="oh'+c+'">'+esc(t)+'</b></div>';else{if(k==1)h+='<div class=com>';h+='<div class=comi><span class=col>'+esc(o.label)+'</span><b class="om'+c+'">'+esc(t)+'</b></div>';if(k==D.outputs.length-1)h+='</div>'}}doc.getElementById('co').innerHTML=h}
function chart(){var box=doc.getElementById('cb'),c=D.chart;if(!c||!c.series){box.innerHTML='';return}
var x=vv(),cv=[],lb=[],k,j,v;
if((c.kind||'line')=='bar'){var N=c.labels.length;lb=c.labels;for(k=0;k<cf.length;k++){cv.push([]);for(j=0;j<N;j++)cv[k].push(ev(cf[k],x,j))}}
else{var xv=Number(V[c.x]),N2=Math.max(1,Math.min(48,Math.round(isFinite(xv)?xv:1)));for(k=0;k<cf.length;k++){cv.push([]);for(j=0;j<=N2;j++)cv[k].push(ev(cf[k],x,j))}lb=['0',''+Math.round(N2/2),''+N2]}
var all=[];for(k=0;k<cv.length;k++)for(j=0;j<cv[k].length;j++)if(isFinite(cv[k][j]))all.push(cv[k][j]);if(!all.length){box.innerHTML='';return}
var lo=Math.min.apply(null,all),hi=Math.max.apply(null,all);if(lo>0&&lo<(hi-lo)*.5)lo=0;if(hi<0&&hi>(lo-hi)*.5)hi=0;if(hi==lo){hi++;lo--}
var w=320,h=128,L=40,R=8,T=8,Bt=18;
function X(j2){return L+j2*(w-L-R)/Math.max(lb.length-1,1)}
function Y(y){return T+(hi-y)/(hi-lo)*(h-T-Bt)}
var s='<svg viewBox="0 0 '+w+' '+h+'">';
for(j=0;j<=2;j++){var tv=lo+(hi-lo)*j/2,ty=Y(tv);s+='<line class=cgl x1='+L+' x2='+(w-R)+' y1="'+ty.toFixed(1)+'" y2="'+ty.toFixed(1)+'"/><text class=cax x="'+(L-5)+'" y="'+(ty+3.5).toFixed(1)+'" text-anchor=end>'+esc(af(tv,c.unit||''))+'</text>'}
if((c.kind||'line')=='bar'){for(j=0;j<lb.length;j++)s+='<text class=cax x="'+X(j).toFixed(1)+'" y="'+(h-4)+'" text-anchor=middle>'+(lb.length>6&&j%2?'':esc(lb[j]))+'</text>'}
else{for(j=0;j<lb.length;j++)s+='<text class=cax x="'+(j==0?L:j==lb.length-1?w-R:X(j)).toFixed(1)+'" y="'+(h-4)+'" text-anchor="'+(j==0?'start':j==lb.length-1?'end':'middle')+'">'+esc(lb[j])+'</text>'}
for(k=0;k<cv.length;k++){var a=cv[k];if((c.kind||'line')=='bar'){var bw=Math.max(6,(w-L-R)/a.length*.55),y0=Y(0);for(j=0;j<a.length;j++){if(!isFinite(a[j]))continue;var y1=Y(a[j]);s+='<rect class=cb'+k+' x="'+(X(j)-bw/2).toFixed(1)+'" y="'+Math.min(y0,y1).toFixed(1)+'" width="'+bw.toFixed(1)+'" height="'+Math.abs(y1-y0).toFixed(1)+'" rx=2/>'}}
else{var pts=[],last=null;for(j=0;j<a.length;j++){if(!isFinite(a[j]))continue;var px=X(j),py=Y(a[j]);pts.push(px.toFixed(1)+','+py.toFixed(1));last=[px,py]}
if(pts.length){if(c.series[k].area&&pts.length>1)s+='<polygon class=ca'+k+' points="'+X(0).toFixed(1)+','+Y(0).toFixed(1)+' '+pts.join(' ')+' '+X(a.length-1).toFixed(1)+','+Y(0).toFixed(1)+'"/>';s+='<polyline class=cs'+k+' points="'+pts.join(' ')+'" fill=none stroke-width=2.2 stroke-linejoin=round stroke-linecap=round/>';if(last)s+='<circle class=cd'+k+' cx="'+last[0].toFixed(1)+'" cy="'+last[1].toFixed(1)+'" r=2.6/>'}}}
s+='</svg>';var lg='';if(c.series.length>1){lg='<div class=clg>';for(k=0;k<c.series.length;k++)lg+='<span><svg viewBox="0 0 16 6"><line class=cs'+k+' x1=0 x2=16 y1=3 y2=3 stroke-width=3 /></svg>'+esc(c.series[k].label||('#'+(k+1)))+'</span>';lg+='</div>'}
box.innerHTML=s+lg}
function ref(){for(var k=0;k<I.length;k++){var p=I[k],el=doc.getElementById('iv-'+p.id);if(el)el.textContent=fmt(V[p.id],p.format||'number',p.unit||'');var tr=doc.getElementById('tr-'+p.id);if(tr){var w=rf[p.id]||(rf[p.id]=tr.clientWidth),f=Math.max(0,Math.min(1,(V[p.id]-p.min)/(p.max-p.min))),px=10+f*Math.max(w-20,0);doc.getElementById('kn-'+p.id).style.left=px.toFixed(1)+'px';doc.getElementById('fl-'+p.id).style.width=px.toFixed(1)+'px'}}
for(k=0;k<G.length;k++){var b=doc.getElementById('tg-'+G[k].id),on=!!B[G[k].id];if(b){b.className=on?'ctg on':'ctg';var q=b.querySelector('.ctk i');if(q)q.textContent=on?'\u2713':''}}}
function up(){outs();ref();chart()}
(function(){var k,h='';for(k=0;k<I.length;k++){var p=I[k];h+='<div class=csr><div class=csh><span>'+esc(p.label)+'</span><b class=csv id=iv-'+esc(p.id)+'></b></div><div class=cst id=tr-'+esc(p.id)+'><div class=csl></div><div class=csf id=fl-'+esc(p.id)+'></div><div class=csk id=kn-'+esc(p.id)+'></div></div></div>'}
doc.getElementById('ins').innerHTML=h;h='';for(k=0;k<G.length;k++){var q=G[k];h+='<button type=button class=ctg id=tg-'+esc(q.id)+'><span class=ctk><i></i></span><span>'+esc(q.label)+'</span></button>'}
doc.getElementById('tgs').innerHTML=h;
for(k=0;k<I.length;k++){(function(p){var t=doc.getElementById('tr-'+p.id),dr=0,sv=0,st=Number(p.step)||((p.max-p.min)/100)||1;
function fx(cx){var r=t.getBoundingClientRect(),w=rf[p.id]||(rf[p.id]=t.clientWidth),f=Math.max(0,Math.min(1,(cx-r.left-10)/Math.max(w-20,1))),q=p.min+f*(p.max-p.min);q=Math.round((q-p.min)/st)*st+p.min;return Math.max(p.min,Math.min(p.max,q))}
t.addEventListener('pointerdown',function(e){dr=1;sv=V[p.id];try{t.setPointerCapture(e.pointerId)}catch(x){}V[p.id]=fx(e.clientX);up()});
t.addEventListener('pointermove',function(e){if(dr){V[p.id]=fx(e.clientX);up()}});
function en(ok){if(!dr)return;dr=0;if(!ok)V[p.id]=sv;up()}
t.addEventListener('pointerup',function(){en(1)});t.addEventListener('pointercancel',function(){en(0)})})(I[k])}
for(k=0;k<G.length;k++){(function(q){doc.getElementById('tg-'+q.id).addEventListener('click',function(){B[q.id]=!B[q.id];up()})})(G[k])}
var rb=doc.getElementById('crst');if(rb)rb.addEventListener('click',function(){for(var j=0;j<I.length;j++)V[I[j].id]=I[j].value;for(j=0;j<G.length;j++)B[G[j].id]=!!G[j].value;up()});
})();
up();TW&&TW.ready()"""


def render_calculator(data, words):
    body = (header(data) + "<div class=co id=co></div><div class=ccb id=cb></div><div id=ins></div><div id=tgs></div>"
            + f"<button type=button class=crst id=crst>{esc(words['reset'])}</button>" + footer(data))
    body, css, acts = with_actions(body, CALC_CSS, None, data, words)
    js = fill(CALC_JS, {"WORDS": js_json(words), "DATA": js_json(data)})
    if acts:
        js = js + "\n" + acts
    return body, css, js


def text_calculator(data, words):
    lines = [data["title"]] if data.get("title") else []
    for x in data.get("inputs") or []:
        lines.append(f"{x['label']}: {fmt_num(x['value'], x.get('unit') or '')} ({x['min']}..{x['max']})")
    for x in data.get("toggles") or []:
        lines.append(f"{x['label']}: {'yes' if x.get('value') else 'no'}")
    for x in data.get("outputs") or []:
        lines.append(f"{x['label']}: {x['expr']}")
    lines.append(data.get("note") or "")
    return "\n".join(x for x in lines if x)


# MARK: code

CODE_CSS = (
    ".cf{font:600 13px ui-monospace,monospace;margin:0 0 6px;overflow-wrap:anywhere}"
    ".cb{font:12.5px/1.45 ui-monospace,monospace;background:var(--fill);border-radius:8px;padding:5px 0}"
    ".cl{display:flex}.cl i{font-style:normal;color:var(--sec);width:28px;flex:none;text-align:right;"
    "padding-right:8px}.cl>span{white-space:pre-wrap;overflow-wrap:anywhere;flex:1;min-width:0;"
    "padding-right:8px}.cl.hi{background:var(--fill);box-shadow:inset 3px 0 0 var(--acc)}.cl.hi i{color:var(--fg);font-weight:700}"
    ".k{font-weight:700}.c{color:var(--sec)}.s,.n{color:#0b6e99}.a{color:#7a3e9d}"
    "@media(prefers-color-scheme:dark){.s,.n{color:#6cc7e6}.a{color:#d0a8ff}}"
)

KEYWORDS = {
    "python": "and as assert async await break class continue def del elif else except False finally for from global "
              "if import in is lambda None nonlocal not or pass raise return True try while with yield self",
    "js": "async await break case catch class const continue default delete do else export extends false finally for "
          "from function if import in instanceof let new null of return static super switch this throw true try "
          "typeof undefined var void while yield interface type enum implements readonly",
    "swift": "actor associatedtype async await break case catch class continue default defer do else enum extension "
             "false fileprivate for func guard if import in init inout internal is let nil override private "
             "protocol public return self Self some static struct super switch throw throws true try var where while",
    "kotlin": "as break class continue data do else enum false for fun if import in interface is null object "
              "override package private public return sealed super this throw true try val var when while suspend "
              "companion lateinit",
    "java": "abstract boolean break case catch class continue default do double else enum extends false final finally "
            "float for if implements import instanceof int interface long new null package private protected public "
            "return short static super switch this throw throws true try void while var",
    "go": "break case chan const continue default defer else fallthrough for func go goto if import interface map nil "
          "package range return select struct switch type var true false",
    "rust": "as async await break const continue crate else enum extern false fn for if impl in let loop match mod "
            "move mut pub ref return self Self static struct super trait true type unsafe use where while",
    "c": "auto break case char const continue default do double else enum extern float for goto if int long return "
         "short signed sizeof static struct switch typedef union unsigned void while class namespace public private "
         "template typename nullptr true false include define",
    "bash": "if then else elif fi for while do done case esac in function return export local echo exit set",
    "sql": "select from where and or not insert into values update set delete create table alter drop join left "
           "right inner outer on group by order having limit as null is in like distinct count sum avg",
    "yaml": "true false null yes no",
    "json": "true false null",
    "css": "",
    "html": "",
}
LANG_ALIAS = {"py": "python", "javascript": "js", "ts": "js", "typescript": "js", "jsx": "js", "tsx": "js",
              "sh": "bash", "shell": "bash", "zsh": "bash", "kt": "kotlin", "cpp": "c", "c++": "c", "objc": "c",
              "h": "c", "m": "c", "yml": "yaml", "xml": "html", "golang": "go", "rs": "rust", "": ""}
HASH_COMMENT = {"python", "bash", "yaml"}
_TOKEN = re.compile(r"(\"\"\".*?(?:\"\"\"|$)|'''.*?(?:'''|$)|\"(?:\\.|[^\"\\])*\"?|'(?:\\.|[^'\\])*'?|`(?:\\.|[^`\\])*`?)"
                    r"|(/\*)|(\b\d[\d_]*\.?\d*(?:e[+-]?\d+)?\b|\b0x[0-9a-fA-F]+\b)|(@?[A-Za-z_][\w]*)|(.)", re.S)


def norm_lang(lang) -> str:
    lang = str(lang or "").strip().lower()
    return LANG_ALIAS.get(lang, lang)


def highlight_line(text: str, lang: str, state: dict) -> str:
    """One line of code as HTML spans (k keyword, s string, n number, c comment, a attribute/tag). ``state`` carries
    an open block comment across lines."""
    out = []
    i = 0
    kw = set(KEYWORDS.get(lang, "").split())
    if lang == "sql":
        kw |= {k.upper() for k in kw}
    if lang == "html":
        for m in re.finditer(r"(<!--.*?-->)|(</?[\w:-]+)|(\s[\w:-]+=)|(\"[^\"]*\"|'[^']*')|([^<\"']+|.)", text):
            if m.group(1):
                out.append(f"<span class=c>{esc(m.group(1))}</span>")
            elif m.group(2):
                out.append(f"<span class=k>{esc(m.group(2))}</span>")
            elif m.group(3):
                out.append(f"<span class=a>{esc(m.group(3))}</span>")
            elif m.group(4):
                out.append(f"<span class=s>{esc(m.group(4))}</span>")
            else:
                out.append(esc(m.group(0)))
        return "".join(out)
    if state.get("block"):
        end = text.find("*/")
        if end < 0:
            return f"<span class=c>{esc(text)}</span>"
        out.append(f"<span class=c>{esc(text[:end + 2])}</span>")
        i = end + 2
        state["block"] = False
    line_comment = "#" if lang in HASH_COMMENT else ("--" if lang == "sql" else "//")
    block_comments = lang not in ("python", "bash", "yaml", "sql", "json")
    while i < len(text):
        if lang not in ("json", "css") and text.startswith(line_comment, i) and not (lang == "bash" and i and text[i - 1] == "$"):
            out.append(f"<span class=c>{esc(text[i:])}</span>")
            break
        if block_comments and text.startswith("/*", i):
            end = text.find("*/", i + 2)
            if end < 0:
                out.append(f"<span class=c>{esc(text[i:])}</span>")
                state["block"] = True
                break
            out.append(f"<span class=c>{esc(text[i:end + 2])}</span>")
            i = end + 2
            continue
        m = _TOKEN.match(text, i)
        s, _, num, word, _other = m.groups()
        if s and not (lang == "rust" and s.startswith("'") and len(s) > 3 and not s.endswith("'")):
            cls = "a" if lang in ("json", "yaml") and text[m.end():].lstrip().startswith(":") else "s"
            out.append(f"<span class={cls}>{esc(s)}</span>")
        elif num:
            out.append(f"<span class=n>{esc(num)}</span>")
        elif word:
            if word in kw:
                out.append(f"<span class=k>{esc(word)}</span>")
            elif (lang == "yaml" and text[m.end():].startswith(":") and not text[:i].strip()) or word.startswith("@"):
                out.append(f"<span class=a>{esc(word)}</span>")
            else:
                out.append(esc(word))
        else:
            out.append(esc(m.group(0)))
        i = m.end()
    return "".join(out)


def code_lines(data) -> list[str]:
    """The code's lines: tabs as 2 spaces, the common indentation removed (the bubble fits about 37 columns)."""
    text = textwrap.dedent(data["code"].replace("\r\n", "\n").expandtabs(2)).rstrip("\n")
    return text.split("\n")


def render_code(data, words):
    lang = norm_lang(data.get("language"))
    start = int(data.get("start_line") or 1)
    hl = set(data.get("highlight") or [])
    state: dict = {}
    rows = []
    for k, line in enumerate(code_lines(data)):
        no = start + k
        lead = len(line) - len(line.lstrip(" "))
        rows.append(f"<div class=\"cl{' hi' if no in hl else ''}\"><i>{no}</i>"
                    f"<span>{chr(0xa0) * lead}{highlight_line(line[lead:], lang, state) or ' '}</span></div>")
    head = header(data)
    if data.get("file"):
        head += f"<div class=cf>{esc(data['file'])}</div>"
    body = head + "<div class=cb>" + "".join(rows) + "</div>" + footer(data)
    return with_actions(body, CODE_CSS, None, data, words)


def text_code(data, words):
    head = " ".join(x for x in (data.get("title"), data.get("file")) if x)
    return (head + "\n" if head else "") + f"```{data.get('language') or ''}\n" + "\n".join(code_lines(data)) + "\n```"


# MARK: live templates: progress and choice (drawn from the state by a small script)

PROGRESS_CSS = (
    ".ph{display:flex;align-items:baseline;gap:8px}.ph h1{flex:1;min-width:0;margin:0}"
    ".ps{font-size:13px;font-weight:600;white-space:nowrap}"
    ".pb{height:8px;border-radius:4px;background:var(--fill);margin:10px 0 6px;position:relative;overflow:hidden}"
    ".pf{position:absolute;left:0;top:0;bottom:0;border-radius:4px;background:var(--acc)}"
    ".done .pf{background:var(--ok)}.failed .pf{background:var(--bad)}.paused .pf,.waiting .pf{background:var(--hint)}"
    ".pm{display:flex;justify-content:space-between;gap:8px;font-size:13px;color:var(--sec)}"
    ".pm b{color:var(--fg);font-weight:600;font-variant-numeric:tabular-nums}"
    ".pc{font-size:14px;margin-top:6px;overflow-wrap:break-word}"
    ".pi{list-style:none;margin:8px 0 0;padding:0}.pi li{display:flex;gap:8px;font-size:14px;padding:2px 0}"
    ".pi i{font-style:normal;width:16px;flex:none;text-align:center;font-weight:700}"
    ".pi .d i{color:var(--ok)}.pi .f i{color:var(--bad)}.pi .c i{color:var(--acc)}.pi .c span{font-weight:600}"
    ".pi .t,.pi .s{color:var(--sec)}.pi .s span{text-decoration:line-through}"
    ".pi span{flex:1;min-width:0;overflow-wrap:break-word}.pu{font-size:12px;color:var(--sec);margin-top:8px}"
)

# The progress card, drawn from its state (widget_templates.progress_state: short keys).
PROGRESS_JS = r"""var TW=window.TelegramWidget,W=__WORDS__,I={d:'\u2713',f:'\u2715',c:'\u2022',t:'\u25cb',s:'\u2013'},T={running:'',done:'ok',failed:'bad',waiting:'hint',paused:'hint'},G={done:'\u2713 ',failed:'\u2715 ',paused:'\u2016 '};
function e(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function st(){try{return JSON.parse(TW&&TW.publicData)||__DATA__}catch(x){return __DATA__}}
function hm(ms){try{var d=new Date(ms);return('0'+d.getHours()).slice(-2)+':'+('0'+d.getMinutes()).slice(-2)}catch(x){return''}}
function render(){var d=st(),s=d.s||'running',h='<div class="'+s+'"><div class=ph><h1>'+e(d.t)+'</h1><span class="ps '+(T[s]||'')+'">'+(G[s]||'')+e(d.x||W[s]||s)+'</span></div>';
var p=d.p;if(p==null&&d.n)p=100*(d.k||0)/d.n;if(p!=null||s=='done'){p=s=='done'&&p==null?100:Math.max(0,Math.min(100,p));h+='<div class=pb><div class=pf style="width:'+Math.max(p,2).toFixed(1)+'%"></div></div><div class=pm><span>'+(d.n?'<b>'+e(d.k||0)+'</b> '+W.of+' '+e(d.n)+(d.u?' '+e(d.u):''):'<b>'+Math.round(p)+'%</b>')+'</span><span>'+(d.e?e(d.e)+' '+W.eta:'')+'</span></div>'}
if(d.c)h+='<div class=pc>'+e(d.c)+'</div>';
if(d.i&&d.i.length){h+='<ul class=pi>';for(var i=0;i<d.i.length;i++){var k=d.i[i][1]||'t';h+='<li class='+k+'><i>'+(I[k]||'')+'</i><span>'+e(d.i[i][0])+'</span></li>'}h+='</ul>'}
if(d.o)h+='<div class=note>'+e(d.o)+'</div>';if(d.at)h+='<div class=pu>'+e(W.updated)+' '+hm(d.at)+'</div>';document.getElementById('o').innerHTML=h+'</div>'}
if(TW){TW.onEvent('publicDataChanged',render)}render();__ACTS__"""

CHOICE_CSS = (
    ".q{font-size:16px;font-weight:600;margin:0 0 8px;overflow-wrap:break-word}"
    ".op{display:flex;align-items:center;gap:8px;width:100%;margin:0 0 6px;text-align:left;font-weight:500;"
    "min-height:44px;box-sizing:border-box}"
    ".op:last-child{margin-bottom:0}.op .ol{flex:1;min-width:0}.op small{display:block;font-size:13px;font-weight:400}"
    ".op.sec small{color:var(--sec)}"
    ".op .vc{font-variant-numeric:tabular-nums;font-weight:600}"
    ".op .vb{display:block;height:4px;border-radius:2px;background:var(--acc);margin-top:4px}"
    ".ch{border:1.5px solid var(--sep);border-radius:10px;padding:8px 11px;margin:0 0 6px;color:var(--sec)}"
    ".ch.on{border-color:var(--acc);color:var(--fg);font-weight:600}.ch small{display:block;font-size:12px;"
    "font-weight:400;color:var(--sec)}"
    ".cs{font-size:13px;color:var(--sec);margin-top:8px}.cs.bad{color:var(--bad)}.cs.ok{color:var(--ok)}"
)

# The choice card, drawn from its state (widget_templates.choice_state: q, o [[id, label, detail]], m answer|poll,
# r recommended id, c chosen id (set by the plugin when the tap arrives), v votes, x other line, z closed reason).
CHOICE_JS = r"""var TW=window.TelegramWidget,W=__WORDS__,busy=0,err=0;
function e(s){return String(s==null?'':s).replace(/[&<>"]/g,function(c){return{'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]})}
function st(){try{return JSON.parse(TW&&TW.publicData)||__DATA__}catch(x){return __DATA__}}
function ls(v){try{if(v===undefined)return localStorage.getItem('sent');localStorage.setItem('sent',v)}catch(x){}return null}
function render(){var d=st(),poll=d.m=='poll',c=d.c,mine=ls(),o=d.o||[],tot=0,i,x,h='<div class=q>'+e(d.q)+'</div>',shut=!!d.z||(!poll&&(c!=null||!!mine));
if(poll){for(i=0;i<o.length;i++)tot+=(d.v&&d.v[o[i][0]])||0}
for(i=0;i<o.length;i++){x=o[i];var det=x[2]?'<small>'+e(x[2])+'</small>':'',on=(c!=null?x[0]==c:mine==x[0]);
if(shut){h+='<div class="ch'+(on?' on':'')+'">'+(on?'\u2713 ':'')+e(x[1])+det+'</div>';continue}
var n=poll?((d.v&&d.v[x[0]])||0):0;
if(d.r==x[0]&&!poll)det+='<small style="color:var(--acc)">\u2713 '+e(W.recommended)+'</small>';
h+='<button class="op sec" data-i="'+e(x[0])+'"><span class=ol>'+(poll&&mine==x[0]?'\u2713 ':'')+e(x[1])+det+(poll&&tot?'<span class=vb style="width:'+(100*n/tot).toFixed(1)+'%"></span>':'')+'</span>'+(poll?'<span class=vc>'+n+'</span>':'')+'</button>'}
if(d.z)h+='<div class=cs>'+e(d.z)+'</div>';
else if(!poll&&c!=null)h+='<div class="cs ok">'+e(W.answered)+'</div>';
else if(busy)h+='<div class=cs>'+e(W.sending)+'</div>';
else if(err)h+='<div class="cs'+(err>1?'':' bad')+'">'+e(err>1?W.not_here:W.failed_send)+'</div>';
else if(!poll&&mine)h+='<div class=cs>'+e(W.sent)+'</div>';
else if(poll&&tot)h+='<div class=cs>'+tot+' '+e(W.vote)+'</div>';
if(d.x!==0&&!shut&&err<2)h+='<div class=cs>'+e(d.x||W.other)+'</div>';
document.getElementById('o').innerHTML=h}
document.addEventListener('click',function(ev){var b=ev.target&&ev.target.closest&&ev.target.closest('button[data-i]');if(!b||busy||!TW||!TW.request)return;var d=st(),id=b.getAttribute('data-i');if(d.z||(d.m!='poll'&&(d.c!=null||ls())))return;
busy=1;err=0;render();TW.HapticFeedback&&TW.HapticFeedback.impactOccurred('light');
TW.request((d.m=='poll'?'vote:':'choice:')+id).then(function(){busy=0;ls(id);render()},function(x){busy=0;err=x&&x.code=='NOT_ALLOWED'?2:1;render()})});
if(TW){TW.onEvent('publicDataChanged',render)}render();TW&&TW.ready()"""


def live_script(js: str, data: dict, words: dict, extra: dict | None = None) -> str:
    """The live renderer with its default state (drawn when the widget has none) and the template's words baked in."""
    return fill(js, dict({"WORDS": js_json(words), "DATA": js_json(data)}, **(extra or {})))


def render_progress(state, words, data):
    keys = ("done", "running", "failed", "waiting", "paused", "of", "eta", "updated")
    body, css, acts = with_actions("<div id=o></div>", PROGRESS_CSS, None, data, words, plain_first=True)
    # The action script draws the buttons and calls ready(); without actions the progress script does.
    js = live_script(PROGRESS_JS, state, {k: words[k] for k in keys}, {"ACTS": acts or "TW&&TW.ready()"})
    return body, css, js


def text_progress(data, words):
    status = data.get("status_text") or words.get(data.get("status") or "running", data.get("status"))
    lines = [f"{data['title']}: {status}"]
    if data.get("total"):
        lines.append(f"{data.get('done', 0)} {words['of']} {data['total']}" + (f" {data['unit']}" if data.get("unit") else ""))
    elif data.get("percent") is not None:
        lines.append(f"{round(data['percent'])}%")
    if data.get("current"):
        lines.append(data["current"])
    for item in data.get("items") or []:
        lines.append(f"- {item['label']} [{words.get(item.get('status') or 'todo', item.get('status'))}]")
    return "\n".join(lines)


def render_choice(state, words, data):
    keys = ("other", "sent", "sending", "answered", "vote", "failed_send", "not_here", "recommended")
    return "<div id=o></div>", CHOICE_CSS, live_script(CHOICE_JS, state, {k: words.get(k, "") for k in keys})


def text_choice(data, words):
    lines = [data["question"]]
    for n, o in enumerate(data["options"], 1):
        oid = str(o.get("id") or "abcdefgh"[n - 1])
        mark = " ✓" if data.get("chosen") is not None and data.get("chosen") == oid else ""
        votes = f" ({(data.get('votes') or {}).get(oid, 0)})" if data.get("mode") == "poll" else ""
        lines.append(f"{n}. {o['label']}{votes}{mark}" + (f": {o['detail']}" if o.get("detail") else ""))
    return "\n".join(lines)


# MARK: the page


def page(body: str, css: str, script: str | None) -> str:
    """The widget file: the shared look, the template's CSS, its body and its script (or the ready call)."""
    return ("<!doctype html><html><head><meta charset=utf-8><style>" + BASE_CSS + css + D.SECONDARY_CSS
            + "</style></head><body>"
            + body + "<script>" + (script or READY_SCRIPT) + "</script></body></html>")
