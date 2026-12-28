"""OTTER-F8, the toast (QA, black box): «Скрыть выдру» → the toast «Выдра спряталась · Вернуть» → «Вернуть» brings the
otter back exactly where it was, the setting on again. When the toast tells where to turn the otter back on, the
path must be the one a person can follow: Настройки › Ход работы агентов › Агент (there is no «Агент» row on
Settings itself)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, menu_open, otter, otter_state, reset, to_root  # noqa: E402

META = {"id": "otter/hide-toast-undo", "title": "The hide toast's «Вернуть» brings the otter back; its hint names the real path",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F8"], "tags": ["otter", "regression"], "bugs": ["OTTE-009"],
        "surfaces": [OTTER]}


def run(q):
    try:
        flow(q)
    finally:
        reset(q)   # a failed run must not leave the otter hidden for the scenarios after it


def flow(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    before = otter(q)
    q.flow_begin("OTTER-F8", "hide, then «Вернуть» on the toast")
    menu_open(q)
    q.tap_text(q.L("Hide Otter", "Скрыть выдру"))
    # The toast lives 5 s: one OCR reading finds it and its action, and the action is tapped from that reading.
    q.at_once()
    title, word = q.L("Otter hidden", "Выдра спряталась"), q.L("Undo", "Вернуть")
    texts, toast = [], None
    deadline = time.time() + 6
    while time.time() < deadline and toast is None:
        texts = q.d.texts()
        toast = next((t for t in texts if title in t.label), None)
    expect(q, toast is not None, "no toast «%s»" % title)
    near = [t for t in texts if toast.y - 10 <= t.cy <= toast.y + 110]
    text = " ".join(t.label for t in near)
    q.log("TOAST %s" % text)
    undo = [t for t in near if t.label.strip() == word] or \
           [t for t in near if t.label.strip().endswith(word)]
    expect(q, bool(undo), "no «%s» on the toast" % word)
    u = max(undo, key=lambda t: t.x + t.w)
    q.tap_xy(u.x + u.w - 30, u.cy, "«%s» on the toast" % word)
    time.sleep(1.2)
    back = otter(q)
    expect(q, abs(back.x - before.x) <= 4 and abs(back.y - before.y) <= 4, "«Вернуть» brought the otter back elsewhere")
    expect(q, otter_state(q).get("enabled") is True, "the setting is still off after «Вернуть»")
    q.shot("undone")
    # OCR reads «›» as ›, > or », so the words are compared, not the separators.
    wrong = ("Settings" in text and "Agent" in text and "Agent Progress" not in text) or \
            ("Настройки" in text and "Агент" in text and "Ход работы" not in text)
    expect(q, not wrong, "the toast sends the person to a path that does not exist: %r" % text)
    to_root(q, "chats")
