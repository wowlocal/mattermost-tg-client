"""HOME-A1 (Android) — the first widget: the bot posts «Посылка DHL» → the person taps «На экран «Домой»» in the chat
→ the launcher's pin dialog previews the card → «Add to home screen» → the launcher shows the widget with the card,
no configuration step (the pin callback stored the source) → still true: the widget shows the card; the footer reads
«Обновлено в HH:MM» with the post's time."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import PARCEL, count_all, goto_widget, home, open_chat, pin_from_chat, reset  # noqa: E402

META = {
    "id": "android/home-pin-widget",
    "title": "Android: chat button → pin dialog → the widget shows the card",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A1"],
    "tags": ["home-widgets", "android"],
    "platforms": ["android"],
}


def run(q):
    reset(q)
    before = count_all(q, "Посылка DHL")
    q.flow_begin("HOME-A1", "the bot posts the card")
    t0 = time.localtime()
    q.seed("home_post", slug="parcel", title="Посылка DHL", template="progress", fields=PARCEL, visual="📦")
    # The footer follows the app's language: «03:57» in Russian, «3:57 AM» in English (rc-3's lane runs English).
    stamps = {f(t) for t in (t0, time.localtime()) for f in (lambda t: time.strftime("%H:%M", t),
                                                              lambda t: time.strftime("%I:%M", t).lstrip("0"))}
    open_chat(q)
    pin_from_chat(q)
    after = count_all(q, "Посылка DHL")
    # Logged, not asserted: the launcher's pages cannot be counted reliably from UI Automator (it keeps empty pages
    # and reflows), and a launcher without room declines a pin silently (seen 2026-12-16 with five pages full).
    q.log("«Посылка DHL» widgets on the launcher: %d -> %d" % (before, after))
    goto_widget(q, "Посылка DHL")
    q.see("Посылка DHL", id="relay_home_title", timeout=10)
    q.see("В пути", timeout=5)
    stamp = q.see(id="relay_home_stamp")
    q.check(any(t in stamp.label for t in stamps), "the footer is the post's time: %r" % stamp.label)
    q.shot("pinned")
