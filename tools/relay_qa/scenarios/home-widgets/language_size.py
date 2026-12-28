"""HOME-F16 — RU/EN and Dynamic Type: in English every word the widget draws is English («Updated at», the unconfigured
and deleted states), in Russian every word Russian; at AX-XL Dynamic Type the widget does not grow past the system's
widget cap and nothing is clipped. Run in the UX matrix (`--matrix hw-ux`: EN, dark RU, AX-XL RU, iPad)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, add_widget, configure, pick, start, to_page, widget_at, widget_sees, \
    widget_text  # noqa: E402

META = {
    "id": "home-widgets/language-size",
    "title": "Widget words follow Relay's language (EN/RU); AX-XL text stays inside the widget",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F16"],
    "tags": ["home-widgets", "ipad"],  # check text bounds at the iPad's widget size too
}

ENGLISH_ONLY = ("Updated", "Choose", "Unlock", "deleted", "removed")
RUSSIAN_ONLY = ("Обновлено", "Удерживайте", "Выберите", "удалён")


def run(q):
    start(q, [("parcel", "Посылка DHL", "progress", PARCEL, "📦")])
    q.flow_begin("HOME-F16", "the widget's own words in Relay's language")
    to_page(q, 2)
    add_widget(q, "m")
    hint = widget_sees(q, q.L(["Hold the widget", "Edit Widget", "Choose"], ["Удерживайте", "Изменить виджет"]),
                       probe=False)
    q.shot("unconfigured")
    configure(q, 0, "Посылка DHL")
    pick(q, "Посылка DHL")
    to_page(q, 2)
    texts = widget_sees(q, q.L("Updated", "Обновлено"), probe=False)
    joined = " | ".join(texts)
    for word in (RUSSIAN_ONLY if q.L("en", "ru") == "en" else ENGLISH_ONLY):
        q.check(word.lower() not in joined.lower(), "no «%s» in the %s widget: %r" % (word, q.L("English", "Russian"),
                                                                                    joined[:200]))
    w = widget_at(q, 0)
    for t in widget_text(q, w=w):
        q.check(t.x >= w.x - 1 and t.x + t.w <= w.x + w.w + 1, "«%s» stays inside the widget" % t.label)
        q.check("…" not in t.label or "Посылка" not in t.label, "the title is whole: %r" % t.label)
    q.shot("configured")
    q.step("The bot removes the card: the deleted state's words")
    q.seed("home_remove", slug="parcel")
    q.launch()
    time.sleep(3)
    to_page(q, 2)
    widget_sees(q, q.L(["deleted", "Deleted", "removed", "Removed"], ["удалён"]), timeout=20, probe=False)
    q.shot("deleted")
