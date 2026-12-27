"""The floating otter (rc-3 default: bottom right, docs/relay-otter.md decision 3 «never over the composer, the tab bar…»)
must not cover the browser's own controls: the bottom bar (⧉, ⋯), the agent bar of a watched page («Взять управление»,
«Стоп») and the tab overview's «Готово».

Found by the rc-3 full-suite QA (2026-12-17) on d7aac2b422: the person watches the agent's page and taps «Стоп» — the
otter sits on the agent bar's right end, takes the tap and opens the agent's chat sheet; the agent is not stopped.

Bot side: the dev bot asks to open a fixture page (SEED, the bot's turn); the person allows it on Telegram's alert and
opens the page from the start page's «Смотреть» (real taps). The otter is put at its default corner first (SETUP).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser, open_tabs  # noqa: E402
from _consent_common import ALLOW, TITLE, ask, reset  # noqa: E402

META = {
    "id": "browser/otter-clear-of-browser-bars",
    "title": "The otter does not cover the browser's bar, the agent bar's «Стоп» or the overview's «Готово»",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F1"],
    # Phones and the iPad: the iPad keeps Telegram's top bar (⧉ and ⋯ up there), but the agent's bar and the overview's
    # «Готово» are at the bottom where the otter sits (rc-3 BROW-072, BROW-069 re-check).
    "tags": ["browser", "otter", "regression", "ipad"],
    "bugs": ["BROW-069", "BROW-072"],
    "surfaces": ["relay-agent-browser-"],
}

OTTER = "relay-otter"


def overlap(a, b):
    """The area two frames share (pt²)."""
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


PROBLEMS = []


def clear_of(q, ident, what):
    """Records (does not stop at) an overlap, so one run shows every control the otter covers."""
    o = q.see(id=OTTER, timeout=6)
    target = q.see(id=ident, timeout=6)
    shared = overlap(o, target)
    q.log("otter %.0f,%.0f %.0fx%.0f vs %s %.0f,%.0f %.0fx%.0f: %.0f pt² shared"
          % (o.x, o.y, o.w, o.h, what, target.x, target.y, target.w, target.h, shared))
    if shared > 0.05 * target.w * target.h:
        PROBLEMS.append("%s (%.0f of %.0f pt²)" % (what, shared, target.w * target.h))
        q.log("PROBLEM the otter covers %s" % PROBLEMS[-1])


def run(q):
    del PROBLEMS[:]
    q.setup("otter", do="reset")          # the rc-3 default: bottom right, untucked, on
    reset(q)                              # the bot is not allowed yet and has no task (SETUP)
    time.sleep(0.8)

    q.flow_begin("OTTER-F1", "the otter and the browser's own controls")
    open_browser(q)
    q.see(id=OTTER, timeout=10)
    clear_of(q, "relay-browser-tabs", "⧉ (Tabs)")
    clear_of(q, "relay-browser-menu", "⋯ (Menu)")
    q.shot("start-page-with-otter")

    q.step("The bot asks to open a page; the person allows it and watches")
    ask(q, timeout_ms=120000, action="open", task="qa-otter-bars", title="QA")
    if q.wait_for(TITLE, ocr="only", timeout=30):
        time.sleep(0.8)
        q.tap_text(ALLOW, exact=True)
    watch = q.wait_for(id="relay-start-task-open-", timeout=20) or []
    watch = [e for e in q.screen() if (e.id or "").startswith("relay-start-task-open-")]
    q.check(bool(watch), "the start page offers «Смотреть» for the agent's page")
    q.tap_xy(watch[0].cx, watch[0].cy, "«Смотреть» (the agent's page)")
    q.tapped_ids.add(watch[0].id)
    q.see(id="relay-agent-browser-bar", timeout=15)
    q.shot("agent-page-with-otter")
    clear_of(q, "relay-agent-browser-take-over", "«Взять управление»")
    clear_of(q, "relay-agent-browser-stop", "«Стоп»")

    q.step("Tap «Стоп» where the agent bar has it")
    q.tap(id="relay-agent-browser-stop")
    time.sleep(1.5)
    q.shot("after-stop")
    if q.find(id="relay-agent-sheet"):
        PROBLEMS.append("the tap on «Стоп» opened the agent's chat sheet (the otter took it)")
        q.log("PROBLEM " + PROBLEMS[-1])
        q.back()
        time.sleep(1.0)

    q.step("The overview's «Готово»")
    if q.find(id="relay-browser-tabs"):
        open_tabs(q)
        clear_of(q, "relay-tab-overview-done", "«Готово»")
        q.tap(id="relay-tab-overview-done")
    reset(q)
    q.check(not PROBLEMS, "the otter covers the browser's controls: " + "; ".join(PROBLEMS))
