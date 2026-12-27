"""HOME-A2/A4/A8/A9 (Android) — a placed widget: the configuration activity (the launcher's ✎) lists the bot's cards
and switches the widget; the bot's update reaches it with Relay in the foreground and in the background; a tap opens
the bot's chat; a removed card says «Виджет удалён». (↻'s label: android/home-refresh-labelled.)"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _home_android import PARCEL, goto_widget, home, open_chat, pin_from_chat, reset, widgets  # noqa: E402

META = {
    "id": "android/home-widget-updates",
    "title": "Android: reconfigure, bot updates (foreground/background), tap opens the chat, deleted state",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-A2", "HOME-A4", "HOME-A8", "HOME-A9"],
    "tags": ["home-widgets", "android"],
    "platforms": ["android"],
}


def run(q):
    reset(q)
    q.seed("home_post", slug="parcel", title="Посылка DHL", template="progress", fields=PARCEL, visual="📦")
    q.seed("home_post", slug="weather", title="Погода", template="stat", fields={"value": "−3", "unit": "°C"},
           visual="⛅")
    home(q)
    if not widgets(q):
        open_chat(q)
        pin_from_chat(q)
        home(q)
    title = widgets(q)[0]
    q.flow_begin("HOME-A2", "long-press → ✎ → the configuration activity → «Погода»")
    q.long_press(id="relay_home_title")
    time.sleep(1.0)
    q.tap(id="widget_reconfigure_button")
    q.see(q.L("Choose a widget", "Выберите виджет"), timeout=10)
    q.see("Посылка DHL")
    q.see("Погода")
    q.check(q.count("Agent Browser") >= 2, "each row names the bot")
    q.shot("configure-activity")
    q.tap("Погода")
    time.sleep(2)
    q.check(goto_widget(q, "Погода"), "a launcher page shows the «Погода» widget")
    q.see("Погода", id="relay_home_title", timeout=10)
    q.see("−3", timeout=5)

    q.flow_begin("HOME-A4", "the bot updates; Relay in the foreground, then in the background")
    q.launch()
    q.seed("home_update", slug="weather", fields={"value": "−5"})
    time.sleep(3)
    goto_widget(q, "Погода")
    q.see("−5", timeout=10)
    q.seed("home_update", slug="weather", fields={"value": "−7"})
    t0 = time.time()
    q.see("−7", timeout=120)
    q.log("DELAY background: %.0f s" % (time.time() - t0))
    q.shot("updated")

    q.flow_begin("HOME-A8", "a tap opens the bot's chat; back is the chat list")
    q.tap("Погода", id="relay_home_title")
    time.sleep(3)
    q.see("Agent Browser", timeout=10)
    q.see(("Сообщение", "Message"), type="TextField", timeout=10)
    q.d.op("button", name="back")
    time.sleep(1.5)
    q.see(("Чаты", "Chats"), timeout=8)

    q.flow_begin("HOME-A9", "the bot removes the card")
    q.seed("home_remove", slug="weather")
    q.launch()
    time.sleep(3)
    goto_widget(q, "Погода")
    q.see(("Виджет удалён", "Widget removed", "Widget deleted"), timeout=60)
    q.shot("deleted")
