"""Android, rc-3 re-check QA (785a8c2e9, after BROW-076): the person has a page of their own minimized in Telegram's
web-tabs strip and watches the agent's page; «Стоп» (■) ends the task and leaves the agent's page to the person, as
designed. That page keeps the height it had above the agent's dock: the dock goes, but the page is not laid out
above the strip, so its own bottom bar slides under the sheet's lower edge. On the shop fixture the «Корзина · Перейти
к оформлению» bar is cut through the middle of the button. The same page opened from the tab overview fits above the
strip (the button and the bar's white padding under it are whole).

Flow: Apps → Browser → the long page → header ⌄ (the person's tab goes to the strip) → the bot opens the shop page as
a task → the pill → ■ «Стоп» → still true: the page's bottom bar is whole above the strip (the checkout button ends
with the bar's white padding under it, not at the sheet's edge).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_sheet_common import ALLOW, BAR, FIRST, HEADER, PILL, TITLE, URL  # noqa: E402
from _pixels import pixels  # noqa: E402

META = {
    "id": "browser/android-stop-page-clear-of-minimized-tab",
    "title": "Android: after «Стоп» the page left to the person is laid out above their minimized web tab",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F12"],
    "tags": ["android", "browser", "agent", "regression"],
    "bugs": ["BROW-079"],
    "surfaces": ["relay-browser-minimize"],
    "platforms": ["android"],
}

TASK = "qa-stop-over-strip"
SHOP = "http://127.0.0.1:8895/dns.html"
CHECKOUT = "Перейти к оформлению"   # the shop fixture's sticky bottom bar (Russian in both languages)


def orange(p):
    return p[0] > 220 and 100 < p[1] < 175 and p[2] < 90


def white(p):
    return min(p) >= 250


def run(q):
    q.see(("All Chats", "Все чаты"), timeout=20)
    q.step("The person's own page, minimized to Telegram's web-tabs strip")
    q.tap(("Apps", "Приложения"))   # its label carries the new-apps count («Приложения, новых или обновлённых: 1»)
    q.tap_text(("Browser", "Браузер"), exact=True, timeout=8)
    time.sleep(1.5)
    q.tap_xy(HEADER[0], HEADER[1], "the browser's title (Telegram's WebActionBar opens the address field)")
    q.type(URL)
    q.key("return")
    q.see(FIRST, ocr="only", exact=True, timeout=15)
    q.tap(("Minimize", "Свернуть"), exact=True)
    q.see(("Web tabs", "Веб-вкладки"), timeout=8)

    q.flow_begin("UI4-F12", "Stop the agent while a tab of the person's is minimized")
    q.step("The bot opens the shop page as a task (the bot's turn)")
    opened = q.seed("agent_command", action="open", url=SHOP, task=TASK, title=TITLE, timeout_ms=120000)
    if q.wait_for(("Allow Browser", "Разрешить доступ"), ocr="only", timeout=20):
        time.sleep(0.8)
        q.tap_text(ALLOW, exact=True)
    view = q.seed("agent_result", id=opened["id"], wait=40)
    q.check(view.get("state") == "done" and (view.get("result") or {}).get("ok"), "the bot's open answers ok: %r" % view)
    q.tap_text(PILL, timeout=15)
    q.see(BAR, ocr=False, timeout=15)
    q.see(CHECKOUT, ocr="only", timeout=10)
    q.shot("watching-shop-with-own-tab-minimized")
    q.step("■ «Стоп»: the task ends and the page is left to the person")
    q.tap(("Stop", "Стоп"), exact=True)
    time.sleep(2.5)
    q.not_see(BAR, ocr=False, timeout=5)
    q.see(("Web tabs", "Веб-вкладки"), timeout=6)
    text = q.see(CHECKOUT, ocr="only", timeout=8)
    q.shot("stopped-page-over-own-tab")
    # Down the checkout button's right padding (no glyphs there): the button must end in the bar's white padding,
    # not run into the sheet's lower edge (grey), where the strip begins.
    px = pixels(q)
    x = text.x + text.w + 6
    y = text.cy
    while y < text.cy + 60 and orange(px.rgb(x, y)):
        y += 0.5
    after = px.rgb(x, y)
    q.log("checkout button ends at %.1f dp, then %r" % (y, after))
    q.check(white(after), "the page's bottom bar is cut by the sheet's lower edge above the person's minimized tab: "
            "the checkout button runs to %.1f dp and meets %r there, not the bar's white padding" % (y, after))
    # Cleanup: the page left to the person and their own tab go (Close All Tabs from the strip).
    try:
        q.tap(("Minimize", "Свернуть"), exact=True)
        time.sleep(1.2)
        q.tap_xy(200, 862, "the web-tabs strip (opens Telegram's tabs overview)")
        q.tap_text(("Close All Tabs", "Закрыть все вкладки"), timeout=6)
    except Exception as e:  # noqa: BLE001 — cleanup only
        q.log("cleanup: %s" % e)
