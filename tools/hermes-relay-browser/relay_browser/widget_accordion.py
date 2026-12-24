"""Expandable text sections shared by short explainers and tall lists.

The body is immutable HTML. Only the expanded index and page positions
are local to the reader. Section taps never start another agent turn.
"""
from __future__ import annotations

import unicodedata

from . import widget_template_html as H


def _width(c: str) -> int:
    """Conservative CSS pixels at 14 pt, including proportional system fonts."""
    if c == "\t":
        return 40
    if c in "\r\n\u200d" or unicodedata.category(c).startswith("M"):
        return 0
    if unicodedata.east_asian_width(c) in ("W", "F") or ord(c) > 0xffff:
        return 18
    if c in "iIl!|.,:;' \u00a0":
        return 5
    if c in "MWmw@%&ЖШЩЫЮФМжшщыюфм" or unicodedata.category(c) in ("So", "Lo"):
        return 16
    return 12 if c.isupper() else 10


def _lines(text: str, width: int) -> list[str]:
    """Estimate wrapping without losing any whitespace, including explicit breaks."""
    lines = []
    for raw in text.splitlines(keepends=True):
        start = space = used = 0
        for i, c in enumerate(raw):
            size = _width(c)
            if size and used + size > width and raw[i-1:i] != "\u200d" and c not in "🏻🏼🏽🏾🏿":
                end = space if space > start else i
                if end > start:
                    lines.append(raw[start:end])
                    start = end
                    used = sum(map(_width, raw[start:i]))
            used += size
            if c in " \t":
                space = i + 1
        if start < len(raw):
            lines.append(raw[start:])
    return lines


def _label(section: dict, words: dict) -> str:
    status = section.get("status", "info")
    tag = H.STEP_ICON.get(status, "") if status != "info" else ""
    if status == "current":
        tag = words["now"]
    return " ".join(x for x in (tag, section["title"], section.get("time")) if x)


def layout(data: dict):
    """Fit the largest *expanded* row plus every other title and both pagers."""
    words = H.WORDS[H.lang_of(data)]
    # 240 px bubble less padding, disclosure arrow and a margin for
    # semibold headings. Pages are local, so layout also works offline.
    heading = 28
    for field, pixels, line in (("title", 174, 23), ("subtitle", 200, 19),
                                ("summary", 190, 21), ("note", 196, 19)):
        if data.get(field) and not (field == "title" and data.get("_hide_title")):
            heading += line * len(_lines(data[field], pixels)) + 9
    groups, rows = [], []
    for item in data["sections"]:
        title = _label(item, words)
        h = max(45, 21 * len(_lines(title, 168)) + 21)
        lines = _lines(item["detail"], 196)
        pages = ["".join(lines[i:i+7]) for i in range(0, len(lines), 7)]
        detail = min(len(lines), 7) * 20 + 14 + (48 if len(pages) > 1 else 0)
        rows.append((title, pages, h, detail))

    def height(group):
        return heading + sum(r[2] for r in group) + max(r[3] for r in group)

    if height(rows) <= 600:
        return [rows], height(rows)
    group = []
    for row in rows:
        if group and height([*group, row]) + 50 > 600:
            groups.append(group)
            group = []
        group.append(row)
    groups.append(group)
    return groups, max(height(g) for g in groups) + 50


def estimate(data):
    return layout(data)[1]


def text(data, words):
    lines = [data[k] for k in ("title", "summary") if data.get(k)]
    for section in data["sections"]:
        lines += [_label(section, words), section["detail"]]
    if data.get("note"):
        lines.append(data["note"])
    return "\n".join(lines)


CSS = (
    ".lead{font-size:15px;line-height:20px;margin:0 0 8px}"
    ".faq{border-top:1px solid var(--fill)}"
    ".q{display:flex;width:100%;padding:10px 0;text-align:left;align-items:center;"
    "background:transparent;color:var(--fg);font-size:15px;line-height:20px;border-radius:0}"
    ".q .label{flex:1;min-width:0;white-space:normal;overflow-wrap:anywhere}.q.on{color:var(--acc)}"
    ".arrow{width:8px;height:8px;margin:0 6px 0 12px;border:solid var(--acc);"
    "border-width:0 2px 2px 0;transform:rotate(-45deg)}.on .arrow{transform:rotate(45deg)}"
    ".ans{font-size:14px;line-height:19px;padding:0 4px 12px 0;white-space:pre-wrap;overflow-wrap:anywhere;tab-size:4}"
    ".nav{display:flex;align-items:center;justify-content:space-between}"
    ".nav button{background:transparent;color:var(--acc);padding:8px 6px;font-size:14px}"
    ".nav span{font-size:13px;color:var(--sec)}.nav button:disabled{color:var(--sec)}"
)

SCRIPT = r"""(function(){
var S=__PAGES__,G=__GROUPS__,n=S.length,k='expanded',g=0,a=-1,p=0;
function id(x){return document.getElementById(x)}
function show(x,on){id(x).style.display=on?'block':'none'}
function nav(x,j,len){
 id(x).style.display=len>1?'flex':'none';
 id(x+'l').disabled=j<=0;id(x+'r').disabled=j>=len-1;
 id(x+'n').textContent=(j+1)+' / '+len;
}
function draw(save){
 for(var i=0;i<n;i++){
  var on=i===a,b=id('q'+i);
  show('r'+i,G[i]===g);show('d'+i,on);
  b.className=on?'q on':'q';b.setAttribute('aria-expanded',on?'true':'false');
  if(on){id('t'+i).textContent=S[i][p];nav('v'+i,p,S[i].length)}
 }
 nav('g',g,G[n-1]+1);
 if(save)try{localStorage.setItem(k,JSON.stringify([g,a,p]))}catch(e){}
}
function wire(i){
 id('q'+i).onclick=function(){a=a===i?-1:i;p=0;draw(true)};
 id('v'+i+'l').onclick=function(){if(a===i&&p>0){p--;draw(true)}};
 id('v'+i+'r').onclick=function(){if(a===i&&p+1<S[i].length){p++;draw(true)}};
}
for(var i=0;i<n;i++)wire(i);
function group(delta){var next=g+delta;if(next>=0&&next<=G[n-1]){g=next;a=-1;p=0;draw(true)}}
id('gl').onclick=function(){group(-1)};id('gr').onclick=function(){group(1)};
try{
 var x=JSON.parse(localStorage.getItem(k));
 if(Array.isArray(x)&&x.length===3&&x.every(Number.isInteger)&&x[0]>=0&&x[0]<=G[n-1]){
  g=x[0];if(x[1]>=0&&x[1]<n&&G[x[1]]===g&&x[2]>=0&&x[2]<S[x[1]].length){a=x[1];p=x[2]}
 }
}catch(e){}
draw(false);window.TelegramWidget&&TelegramWidget.ready()
})();"""


def render(data, words):
    ru = words is H.WORDS["ru"]
    previous, more = ("Назад", "Дальше") if ru else ("Back", "Next")

    def pager(name):
        return (f'<div id="{name}" class="nav" style="display:none">'
                f'<button id="{name}l">{previous}</button><span id="{name}n"></span>'
                f'<button id="{name}r">{more}</button></div>')

    parts = [] if data.get("_hide_title") else [H.header(data)]
    if data.get("summary"):
        parts.append(f'<div class="lead">{H.esc(data["summary"])}</div>')
    group_ids, details = [], []
    for group, rows in enumerate(layout(data)[0]):
        for label, pages, _, _ in rows:
            i = len(details)
            group_ids.append(group)
            details.append(pages)
            hidden = ' style="display:none"' if group else ""
            parts.append(f'<div id="r{i}" class="faq"{hidden}>'
                         f'<button id="q{i}" class="q" aria-expanded="false" aria-controls="d{i}">'
                         f'<span class="label">{H.esc(label)}</span><span class="arrow"></span></button>'
                         f'<div id="d{i}" style="display:none"><div class="ans" id="t{i}"></div>'
                         f'{pager("v"+str(i))}</div></div>')
    return ("".join(parts) + pager("g") + H.footer(data), CSS,
            H.fill(SCRIPT, {"PAGES": H.js_json(details), "GROUPS": H.js_json(group_ids)}))
