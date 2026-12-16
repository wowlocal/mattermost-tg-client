"""HOME-F5 — a live card (the phone fetches): the bot posts a `stat` home card bound `live` to its test app's widget,
which writes a value that changes on every run (the time of the check) with relay.widget.card → open Relay → the
widget changes within 30 s of the foreground with «Обновлено в» = the check → ↻ (a Link for a phone-run card, review
15) opens Relay, runs it, the widget updates. (As built: «Live cards on home cards … are not run by the app in v1»;
this scenario tests what the flow promises a person.) HOME-010: on 8c72977c07 the card was accepted and never checked; since
2026-12-16 05:49 the bot's `relay_home_widget_post` refuses `live` for home cards («live is not supported for Home
Screen widgets yet … keep it current with relay_home_widget_update»), which this scenario accepts as the fix."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _hw_common import frontmost_is_relay, place, remove_all, to_page, wait_catalog, widget_at, \
    widget_sees  # noqa: E402

META = {
    "id": "home-widgets/live-card",
    "title": "A live home card is checked by the phone at foreground and by ↻",
    "spec": "docs/relay-home-widgets.md",
    "flows": ["HOME-F5"],
    "tags": ["home-widgets", "regression"],
    "bugs": ["HOME-010"],
}

RELAY_JSON = '{"page": false, "widgets": [{"id": "clock", "name": "Clock", "entry": "clock.html", "sizes": ["s", "m"], ' \
             '"default": "s"}]}'
CLOCK_HTML = """<!doctype html><html><body style="font: 15px -apple-system">
<div id="v">…</div>
<script>
  const d = new Date();
  const v = String(d.getHours()).padStart(2, "0") + ":" + String(d.getMinutes()).padStart(2, "0") + ":" +
            String(d.getSeconds()).padStart(2, "0");
  document.getElementById("v").textContent = v;
  relay.widget.card && relay.widget.card({value: "T" + v, caption: "проверено телефоном"});
</script></body></html>"""


def run(q):
    q.seed("home_reset")
    app = q.seed("app_push", slug="hw-live", name="HW Live", files={"relay.json": RELAY_JSON, "clock.html": CLOCK_HTML},
                 icon="⏱")["app"]
    q.flow_begin("HOME-F5", "the bot binds a home card to its app's widget")
    try:
        q.seed("home_post", slug="live", title="Проверка", template="stat", fields={"value": "T--:--", "caption": "бот"},
               visual="⏱", live={"app": app, "widget": "clock", "every": "15m"})
    except Exception as e:  # noqa: BLE001 - the HOME-010 fix: the bot's tool refuses what the phone will not run
        msg = str(e)
        q.check("live is not supported" in msg and "relay_home_widget_update" in msg,
                "the bot's tool refuses a live home card and says what to do instead: %s" % msg[:200])
        q.step("The person is not offered a card that would never change")
        q.launch()
        q.tap_text(q.L("Settings", "Настройки"), exact=True)
        q.tap(q.L("Home Screen Widgets", "Виджеты на экране «Домой»"), timeout=10)
        time.sleep(2)
        q.shot("settings-no-live-card")
        q.not_see("Проверка")
        return
    remove_all(q)
    q.launch()
    q.check(wait_catalog(q, "live"), "Relay has the live card")
    place(q, "Проверка", "m")
    q.step("Open Relay: the phone checks the card")
    q.launch()
    time.sleep(30)
    to_page(q, 2)
    widget_sees(q, "проверено телефоном", timeout=10, probe=False)
    first = [t for t in widget_sees(q, "T", probe=False) if t.startswith("T") and ":" in t]
    q.shot("live-checked")
    q.step("↻ opens Relay, runs the widget, and the widget updates")
    w = widget_at(q, 0)
    els = q.widget_elements(w)
    btn = [e for e in els if e.type == "Button" or e.id.startswith("relay-home-")]
    q.log("the live widget's controls: %r" % btn)
    q.check(bool(btn), "the live widget has its ↻ (a button)")
    q.widget_tap(w, id=btn[-1].id or None, label=None if btn[-1].id else btn[-1].label, settle=3.0, els=els)
    q.check(frontmost_is_relay(q), "↻ on a live card opens Relay")
    time.sleep(15)
    to_page(q, 2)
    later = [t for t in widget_sees(q, "T", probe=False) if t.startswith("T") and ":" in t]
    q.check(later and later != first, "the value moved: %r → %r" % (first, later))
