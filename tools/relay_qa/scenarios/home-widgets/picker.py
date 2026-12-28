"""HOME-F2 — the picker: long-press the widget → Edit Widget → «Виджет» → the list (home cards, each with its bot
name; v1 lists home cards only, review 9: Hub cards are not sources, Apps widgets are P2b) → choose another → the
widget changes at once → still true: the first card is untouched on the server and in Relay (Settings › Home Screen
Widgets)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import PARCEL, relay_state, widget_text, widgets, configure, pick, place, server_card, start, to_page, widget_sees  # noqa: E402

META = {
    "id": "home-widgets/picker",
    "title": "Edit Widget lists the home cards with their bot; choosing another changes the widget only",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F2", "HOME-F18"],
    "tags": ["home-widgets", "ipad"],  # second widget placement and the icon-only tab bar
}

CARDS = [
    ("parcel", "Посылка DHL", "progress", PARCEL, "📦"),
    ("weather", "Погода", "stat", {"value": "−3", "unit": "°C", "caption": "Москва, ясно"}, "⛅"),
    ("errands", "Дела", "list", {"rows": [{"label": "Аптека", "state": "ok"}, {"label": "Почта", "state": "warn"}]},
     "📝"),
]


def run(q):
    start(q, CARDS)
    q.seed("hub_post", slug="qa-hw-hub", title="QA Hub Only", size="s", sizes=["s"], fields={"value": "HUB"},
           visual={"icon": "🧪"})
    q.flow_begin("HOME-F2", "a widget showing «Посылка DHL»")
    place(q, "Посылка DHL", "m")
    widget_sees(q, "Посылка DHL")
    before = server_card(q, "parcel")

    q.step("Edit Widget → «Виджет»: the list")
    configure(q, 0, "Погода", current="Посылка DHL")
    time.sleep(1.5)                         # the menu's rows settle after it opens
    joined = " | ".join(t.label for t in q.d.texts())
    q.shot("picker-list")
    for title in ("Посылка DHL", "Погода", "Дела"):
        q.check(title[1:] in joined, "the picker lists «%s»" % title)      # [1:]: OCR reads «Погода» as «Логода»
    q.check(joined.count("Agent Browser") >= 3, "each row names the bot (Agent Browser): %r" % joined[:300])
    q.check("QA Hub Only" not in joined, "a Hub card is not offered (v1: home cards only)")
    pick(q, "Погода")
    to_page(q, 2)
    t0 = time.time()
    widget_sees(q, "Погода", timeout=5, probe=False)
    widget_sees(q, "3°", timeout=3)
    q.log("the widget changed %.1f s after the sheet closed" % (time.time() - t0))
    q.shot("picked-weather")

    q.step("Still true: «Посылка DHL» untouched on the server and in Relay")
    after = server_card(q, "parcel")
    q.check(after is not None and after.get("data_rev") == before.get("data_rev") and after.get("fields") ==
            before.get("fields"), "the server's «Посылка DHL» is unchanged")
    q.launch()
    if q.find(q.L("Settings", "Настройки"), exact=True, ocr="only"):
        q.tap_text(q.L("Settings", "Настройки"), exact=True)
        q.tap(q.L("Home Screen Widgets", "Виджеты на экране «Домой»"), timeout=10)
        q.see("Посылка DHL", timeout=8)
        q.see("Погода")
        q.shot("settings-list")
    else:                                   # the iPad's tab bar has icons only: Relay's own record instead
        items = relay_state(q).get("catalog_items", [])
        q.check(any(k.endswith(".parcel") for k in items), "Relay still has «Посылка DHL»: %s" % items)

    q.flow_begin("HOME-F18", "a second widget for «Дела»: the first keeps «Погода»")
    place(q, "Дела", "s")
    to_page(q, 2)
    # SpringBoard puts the new small widget where it fits (often above the first): find each by its title
    deadline = time.time() + 30
    while True:
        texts = [" | ".join(t.label for t in widget_text(q, w=w)) for w in widgets(q)]
        if any("Погода" in t or "огода" in t for t in texts) and any("Дела" in t for t in texts):
            break
        if time.time() > deadline:
            q.fail("the page's Relay widgets read %s, not «Погода» and «Дела»" % texts)
        time.sleep(3)
    q.check(True, "both widgets: %s" % texts)
    q.shot("two-widgets")
