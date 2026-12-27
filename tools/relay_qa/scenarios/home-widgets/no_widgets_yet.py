"""HOME-F10 — no widgets yet: a person with no home cards → the gallery preview shows the sample (never real data) →
the placed widget says «Попросите бота сделать виджет» → Edit Widget's list is empty → a tap opens Relay."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import SB, add_widget, close_edit, frontmost_is_relay, jiggle, open_widget, reset_cards, remove_all, \
    to_page, widget_at, widget_sees  # noqa: E402

META = {
    "id": "home-widgets/no-widgets-yet",
    "title": "No cards: sample in the gallery, «Попросите бота…» placed, empty picker, tap opens Relay",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F10"],
    "tags": ["home-widgets"],
    "run_on": {"size": ["large", "small", "default"]},
}


def run(q):
    reset_cards(q)
    q.launch()
    time.sleep(4)
    remove_all(q)
    q.flow_begin("HOME-F10", "the gallery's preview is the sample")
    to_page(q, 2)
    add_widget(q, "s")
    # add_widget took a «gallery-s» shot of the sample; the sample's words (D10: «Посылка · В пути»)
    to_page(q, 2)
    widget_sees(q, ("Попросите бота сделать виджет", "Ask a bot to make a widget"), probe=False)
    q.shot("placed-empty")
    q.step("Edit Widget: nothing to choose")
    w = widget_at(q, 0)
    q.d.op("tap", x=w.cx, y=w.cy, hold=1.4)
    q.real_inputs += 1
    time.sleep(1.5)
    edit = q.find(("Edit Widget", "Изменить виджет"), ocr="only")
    if edit:
        q.tap_xy(edit[0].cx, edit[0].cy, "Edit Widget")
    else:
        jiggle(q)
        w = widget_at(q, 0)
        q.tap_xy(w.cx, w.cy, "the widget in edit mode")
    time.sleep(2)
    q.see("Виджет бота", ocr="only", timeout=8)
    lab = q.find(("Виджет", "Widget"), exact=True, ocr="only")
    q.check(bool(lab), "the sheet has the «Виджет» parameter")
    q.tap_xy(q.screen_w * 0.75, lab[-1].cy, "the «Виджет» parameter's value")
    time.sleep(2)
    q.shot("picker-empty")
    texts = " | ".join(t.label for t in q.d.texts())
    q.check("Agent Browser" not in texts, "the picker lists no card: %r" % texts[:300])
    close_edit(q)
    q.step("Tap the widget: Relay opens")
    to_page(q, 2)
    open_widget(q)
    q.check(frontmost_is_relay(q), "Relay is in front after the tap")
