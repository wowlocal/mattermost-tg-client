"""The one design system of the inline widget templates (docs/relay-inline-widgets.md, "GenUI integration"): the
tokens (spacing, type scale, radii, tap size), the colours (Telegram's theme parameters, the status colours), the
status marks and the shared components every template draws with, so a receipt, a list and a chart look like one
Telegram-native family in light and dark.

Rules the tokens encode (genui-principles VIS-1, VIS-2): the main value is the most prominent thing; status is never
by colour alone (a mark or a word goes with it); the accent colour only on the main value or the main action, status
colours only for status; no gradients, glows, tinted plates for looks, emoji or nested cards: groups are separated by
space, headings and hairlines; buttons are at least 44 px tall; one main (filled) button at most.

Everything here returns strings; widget_template_html.page() puts BASE_CSS first in every widget.
"""

from __future__ import annotations

import html as _html

# MARK: tokens

SPACE = {"xs": 4, "s": 8, "m": 12, "l": 16}
TYPE = {  # px size, weight, line height
    "hero": (28, 700, 1.15), "title": (16, 600, 1.25), "body": (15, 400, 1.35), "row": (14, 400, 1.3),
    "sub": (13, 400, 1.3), "meta": (12, 400, 1.3), "kicker": (12, 600, 1.3),
}
RADIUS = {"button": 10, "chip": 18, "pill": 10, "tile": 14, "mark": 9}
TAP_MIN = 44
PAD = "10px 12px 12px"

# Light values are the fallbacks when the client passes no theme; dark ones replace them by media query. --acc and
# --btn come from the theme (the person's accent), the status colours are fixed (they mean status everywhere).
COLORS_CSS = (
    ":root{--fg:var(--tg-theme-text-color,#000);--hint:var(--tg-theme-hint-color,#8e8e93);"
    "--acc:var(--tg-theme-accent-text-color,#007aff);--btn:var(--tg-theme-button-color,#007aff);"
    "--btnt:var(--tg-theme-button-text-color,#fff);--sep:var(--tg-theme-section-separator-color,#c8c7cc);"
    "--sec:#6c6c71;--fill:rgba(128,128,128,.13);--ok:#248a3d;--bad:var(--tg-theme-destructive-text-color,#d70015);--warn:#b25000;"
    "--okb:rgba(52,199,89,.16);--badb:rgba(255,59,48,.13);--warnb:rgba(255,149,0,.16)}"
    "@media(prefers-color-scheme:dark){:root{--sec:#a4a4aa;--ok:#30d158;--warn:#ff9f0a;--okb:rgba(48,209,88,.2);"
    "--badb:rgba(255,69,58,.22);--warnb:rgba(255,159,10,.2)}}"
)


def _font(key: str) -> str:
    size, weight, lh = TYPE[key]
    return f"font-size:{size}px;font-weight:{weight};line-height:{lh}"


BASE_CSS = (
    COLORS_CSS
    + f"body{{margin:0;padding:{PAD};font:15px/1.35 system-ui,sans-serif;color:var(--fg);"
      "-webkit-text-size-adjust:100%;overflow-wrap:break-word}"
    + f"h1{{{_font('title')};margin:0 0 6px}}"
    + ".sub{color:var(--sec);font-size:13px;margin:-3px 0 8px}"
    + ".note{color:var(--sec);font-size:13px;margin-top:8px}.note.warn{color:var(--warn);font-weight:500}"
    + ".ok{color:var(--ok)}.bad{color:var(--bad)}.warn{color:var(--warn)}.hint{color:var(--sec)}"
    + "svg{display:block;width:100%;max-width:400px}"
    + f"button{{font:inherit;font-weight:600;border:0;border-radius:{RADIUS['button']}px;background:var(--btn);"
      f"color:var(--btnt);padding:10px 12px;min-height:{TAP_MIN}px;cursor:pointer}}"
      "button.sec{background:var(--fill);color:var(--fg)}button.dst{background:var(--fill);color:var(--bad)}"
)

# MARK: components (shared by the GenUI templates; the older templates keep their own CSS beside these)

COMPONENT_CSS = (
    # status line: a mark in a circle and a word, coloured together (never colour alone)
    ".st{display:flex;align-items:center;gap:6px;" + _font("kicker") + ";margin:0 0 6px}"
    ".st i{display:inline-flex;align-items:center;justify-content:center;width:18px;height:18px;border-radius:9px;"
    "font-style:normal;font-size:11px;font-weight:800;color:#fff;flex:none}"
    ".st.ok{color:var(--ok)}.st.ok i{background:var(--ok)}.st.bad{color:var(--bad)}.st.bad i{background:var(--bad)}"
    ".st.warn{color:var(--warn)}.st.warn i{background:var(--warn)}.st.wait{color:var(--sec)}"
    ".st.wait i{background:var(--sec);color:var(--tg-theme-bg-color,#fff)}.st.acc{color:var(--acc)}.st.acc i{background:var(--acc)}"
    ".st.hint{color:var(--sec)}.st.hint i{background:var(--sec);color:var(--tg-theme-bg-color,#fff)}"
    # the main value
    ".hero{" + _font("hero") + ";margin:2px 0 2px;font-variant-numeric:tabular-nums;overflow-wrap:anywhere}"
    ".hero small{font-size:17px;font-weight:600;margin-left:3px}"
    ".hl{font-size:13px;color:var(--sec);margin-bottom:6px}"
    # label/value rows (Telegram's info rows)
    ".kv{margin-top:6px}.kv div{display:flex;gap:10px;justify-content:space-between;align-items:baseline;"
    "padding:7px 0;border-top:1px solid var(--sep);" + _font("row") + "}"
    ".kv span{color:var(--sec);flex:none;max-width:46%}"
    ".kv b{font-weight:500;text-align:right;min-width:0;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}"
    # a short labelled paragraph (what did not happen, the reason, the next step)
    ".para{margin-top:8px;" + _font("row") + "}.para span{display:block;color:var(--sec);" + _font("meta") + "}"
    # meta line under a card: time, id
    ".meta{color:var(--sec);" + _font("meta") + ";margin-top:8px;font-variant-numeric:tabular-nums}"
    ".kick{color:var(--sec);" + _font("kicker") + ";margin:0 0 4px;letter-spacing:.01em}"
    # list rows
    ".li{display:flex;align-items:center;gap:10px;padding:8px 0;border-top:1px solid var(--sep)}"
    ".li:first-of-type{border-top:0}.li .av{width:34px;height:34px;border-radius:17px;background:var(--fill);"
    "display:flex;align-items:center;justify-content:center;font-weight:600;font-size:14px;flex:none;color:var(--sec)}"
    ".li .lt{flex:1;min-width:0}.li .lt b{display:block;font-weight:500;" + _font("row").replace("400", "500") + "}"
    ".li .lt small{display:block;color:var(--sec);" + _font("sub") + "}"
    ".li .lv{text-align:right;flex:none;max-width:42%;font-variant-numeric:tabular-nums;" + _font("row") + "}"
    ".li .lv small{display:block;" + _font("meta") + "}"
    ".tot{display:flex;justify-content:space-between;padding:8px 0 0;border-top:1px solid var(--sep);font-weight:600;"
    + _font("row").replace("400", "600") + "}"
    ".empty{color:var(--sec);padding:14px 0 6px;text-align:center;" + _font("row") + "}"
    # status words inside rows (with their mark)
    ".tg{font-size:12px;font-weight:600}"
    ".cnt{display:inline-block;min-width:20px;padding:0 7px;border-radius:10px;background:var(--fill);color:var(--sec);"
    "font-size:13px;font-weight:600;line-height:20px;text-align:center;vertical-align:2px;margin-left:6px}"
    # marked items (done / failed / skipped parts)
    ".mi{list-style:none;margin:6px 0 0;padding:0}.mi li{display:flex;gap:8px;padding:6px 0;border-top:1px solid var(--sep);"
    + _font("row") + "}.mi li:first-child{border-top:0}.mi i{font-style:normal;font-weight:700;width:14px;flex:none;"
    "text-align:center}.mi .s span{color:var(--sec);text-decoration:line-through}"
    # chips (quick replies)
    ".chips{display:flex;flex-wrap:wrap;gap:8px;margin-top:4px}"
    f".chips button{{background:var(--fill);color:var(--acc);border-radius:{RADIUS['chip']}px;padding:10px 14px;"
    "font-weight:500}.chips button.on{background:var(--btn);color:var(--btnt)}"
    # an answered chip is not a button (the native renderer dims a disabled button): solid when chosen
    ".chips .chip{display:inline-block;border-radius:" + str(RADIUS["chip"]) + "px;padding:10px 14px;font-weight:500;"
    "line-height:24px}.chips .chip.on{background:var(--btn);color:var(--btnt);font-weight:600}"
    ".chips .chip.gone{background:var(--fill);color:var(--fg);opacity:.5}"
    # timeline (status stages)
    ".tl{list-style:none;margin:8px 0 0;padding:0}.tl li{display:flex;gap:10px;position:relative;padding:0 0 10px}"
    ".tl li:last-child{padding-bottom:0}.tl i{width:12px;height:12px;border-radius:6px;border:0;"
    "box-sizing:border-box;flex:none;margin-top:3px;background:transparent}"
    ".tl li:not(:last-child):before{content:'';position:absolute;left:5px;top:16px;bottom:-1px;width:2px;"
    "background:var(--sep)}"
    ".tl .d i{background:var(--ok)}.tl .c i{background:var(--acc)}.tl .t i{border:2px solid var(--sep)}"
    ".tl.warn .c i{background:var(--warn)}.tl.bad .c i{background:var(--bad)}.tl.warn,.tl.bad{color:inherit}"
    ".tl .f i{background:var(--bad)}"
    ".tl .t span{color:var(--sec)}.tl .c span{font-weight:600}.tl span{flex:1;min-width:0;" + _font("row") + "}"
    ".tl small{color:var(--sec);" + _font("meta") + ";white-space:nowrap}"
    # a preview tile (what would go on the screen)
    f".tile{{border:1px solid var(--sep);border-radius:{RADIUS['tile']}px;padding:10px 12px;margin:8px 0 2px;"
    "max-width:220px}.tile .tk{color:var(--sec);" + _font("meta") + "}.tile .tv{font-size:22px;font-weight:700;"
    "font-variant-numeric:tabular-nums;line-height:1.2}.tile .ts{color:var(--sec);" + _font("meta") + "}"
)

# Secondary text (labels, subtitles, meta lines) is --sec, a fixed grey per scheme (5.3:1 on white, 6:1 on Telegram's
# dark bubble), not the theme's hint colour: Relay Android passes that as #A1AAB3 (2.4:1 on white, measured). A neutral
# status mark is a --sec disc with the glyph in the bubble's colour, so it reads in both themes. Kept as a constant for
# widget_template_html.page, which still appends it last.
SECONDARY_CSS = (".st.wait i,.st.hint i{background:var(--sec);color:var(--tg-theme-bg-color,#fff)}"
                 # V4-01: dark marks are light discs (#30d158, #ff9f0a, the theme's light blue): a white glyph read
                 # 1.9-3.6:1, the bubble's own dark colour reads 5-9:1.
                 "@media(prefers-color-scheme:dark){.st.ok i,.st.warn i,.st.acc i,.st.bad i"
                 "{color:var(--tg-theme-bg-color,#1c1c1e)}}")


# MARK: status marks

# kind -> (css class, mark inside the circle)
STATUS = {
    "done": ("ok", "✓"), "ok": ("ok", "✓"), "scheduled": ("acc", "✓"), "processing": ("wait", "…"),
    "waiting": ("wait", "…"), "failed": ("bad", "✕"), "bad": ("bad", "✕"), "partial": ("warn", "!"),
    "warn": ("warn", "!"), "unknown": ("warn", "?"), "cancelled": ("hint", "–"), "info": ("hint", "i"),
    "pending": ("acc", "?"), "neutral": ("hint", "•"), "active": ("acc", "→"),
}


def esc(value) -> str:
    return _html.escape("" if value is None else str(value), quote=True)


def status_line(kind: str, text: str) -> str:
    cls, mark = STATUS.get(kind, STATUS["neutral"])
    return f"<div class=\"st {cls}\"><i>{esc(mark)}</i><span>{esc(text)}</span></div>"


def tone_word(tone: str | None, text: str) -> str:
    """A status word inside a row: coloured and marked (✓ ✕ !) so it never relies on colour alone."""
    mark = {"ok": "✓ ", "bad": "✕ ", "warn": "! "}.get(tone or "", "")
    cls = tone if tone in ("ok", "bad", "warn") else "hint"
    return f"<span class=\"tg {cls}\">{esc(mark)}{esc(text)}</span>"


def kv(rows, fmt=lambda v: v) -> str:
    """Label/value rows; a row's tone marks its value (✓ ✕ !)."""
    if not rows:
        return ""
    out = []
    for r in rows:
        tone = r.get("tone")
        mark = {"ok": "✓ ", "bad": "✕ ", "warn": "! "}.get(tone or "", "")
        cls = f" class={tone}" if tone in ("ok", "bad", "warn") else ""
        out.append(f"<div><span>{esc(r['label'])}</span><b{cls}>{esc(mark)}{esc(fmt(r['value']))}</b></div>")
    return "<div class=kv>" + "".join(out) + "</div>"


def meta(*parts) -> str:
    parts = [p for p in parts if p not in (None, "")]
    return f"<div class=meta>{' · '.join(esc(p) for p in parts)}</div>" if parts else ""


def initials(text: str) -> str:
    words = [w for w in str(text or "").replace("-", " ").split() if w[:1].isalnum()]
    if not words:
        return "•"
    return (words[0][:1] + (words[1][:1] if len(words) > 1 else "")).upper()
