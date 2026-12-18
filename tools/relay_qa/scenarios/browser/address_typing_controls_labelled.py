"""The address bar while typing: its field and ✕ have VoiceOver labels and identifiers (rc-1 QA).

BROW-011 gave the resting bar's buttons (Back, Address, Tabs, Menu) labels and identifiers. Once the bar is focused,
the bar becomes a TextField with an empty label, an unlabelled 40×44 button inside it and an unlabelled 44×44 ✕ (the
way out): VoiceOver reads «button» for the only way back, and no scenario can find them.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import bar, open_browser  # noqa: E402

META = {
    "id": "browser/address-typing-controls-labelled",
    "title": "The focused address bar's field and ✕ are labelled",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["N9"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-042"],
    "surfaces": ["relay-browser-address"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the bottom typing bar; the iPad keeps Telegram's top bar
}


def run(q):
    q.flow_begin("N9", "focus the bar; the typing bar's controls")
    open_browser(q)
    bar(q, "relay-browser-address", "Address", "Адрес")
    q.see(id="relay-browser-start-typing", timeout=6)
    q.shot("typing-bar")
    h = q.screen_h
    controls = [e for e in q.screen() if e.type in ("Button", "TextField") and e.w > 0 and h - 110 < e.y < h]
    q.check(bool(controls), "the typing bar has controls at the bottom")
    unlabelled = [e for e in controls if not (e.label or "").strip()]
    q.check(not unlabelled, "every control of the typing bar has a VoiceOver label (unlabelled: %s)"
            % ", ".join("%s %dx%d @%d,%d" % (e.type, e.w, e.h, e.x, e.y) for e in unlabelled))
    q.tap(("Cancel", "Отмена", "Close", "Закрыть"), exact=True)
    q.see(id="relay-browser-start-page", timeout=6)
