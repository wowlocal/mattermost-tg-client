"""Android: a bot's widget links open by their open mode (docs/relay-inline-widgets.md "Links"; LINK-A1…A3).

LINK-A1: a template card's link with no open mode → «Open link?» shows the URL without any marker → Relay's in-app
browser (Telegram's web sheet) shows the page, even for www.youtube.com, which the installed YouTube app claims.
LINK-A2: the same link with open: external → the system browser (Chrome) takes it, Relay leaves the screen.
LINK-A3: a Hub card whose link is {url} → the inline Hub's tile opens the page in-app.

The person's side is real taps; the bot's side is SEED (widget_template, hub_post). The lane: links-android (dave on
mmdev, an emulator with YouTube and Chrome). Whether Relay is still on screen comes from `dumpsys`-free evidence: the
in-app browser's page text (OCR) next to Relay's own controls, and Chrome's url_bar for the system browser."""
import time

META = {
    "id": "android/widget-links",
    "title": "Android: widget links open in Relay's in-app browser by default; external is the system browser",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-A1", "LINK-A2", "LINK-A3"],
    "tags": ["android", "widgets", "links"],
    "platforms": ["android"],
    "run_on": {"device": ["links-android"]},
}

URL = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"


def card(q, label, open_=None):
    link = {"label": label, "url": URL}
    if open_:
        link["open"] = open_
    q.seed("widget_template", name="details", caption="Widget link: " + (open_ or "default"),
           data={"title": "Link " + (open_ or "default"), "rows": [{"label": "URL", "value": URL}], "link": link})


def open_bot_chat(q):
    q.launch()
    time.sleep(5)
    q.tap_text("Agent Browser", exact=True, timeout=10)
    time.sleep(4)


def tap_card_link(q, label):
    """The card's link button, scrolled into the middle of the chat (a tap right after a scroll only stops it)."""
    for _ in range(6):
        q.screen()
        found = [e for e in q.find(label, exact=True, ocr="only") if 150 < e.cy < q.screen_h - 150]
        if found:
            time.sleep(1.5)
            q.tap_xy(found[-1].cx, found[-1].cy, "«%s»" % label)
            return
        q.swipe("down", distance=0.35)
        time.sleep(1.5)
    q.fail("no «%s» button on screen" % label)


def confirm(q):
    # The widget engine answers the tap in 1-3 s.
    q.see(("Open link", "Открыть ссылку"), timeout=12)
    q.check(not q.find("relay-open", ocr="only"), "the confirmation shows the URL without the relay-open marker")
    q.shot("confirm")
    q.tap(("Open", "Открыть"), exact=True, type="Button")
    time.sleep(6)


def in_relay(q):
    """Relay's own chrome is on screen (its web-tabs strip or the browser sheet over the chat), not another app's."""
    return bool(q.find(id="relay-otter") or q.find(("Веб-вкладки", "Web tabs")))


def in_app_browser(q):
    """Relay on screen with its in-app browser showing the page (its header reads the page's address)."""
    return in_relay(q) and bool(q.find("youtube.com", ocr="only"))


def run(q):
    q.flow_begin("LINK-A1", "a link with no open mode opens in Relay's in-app browser")
    card(q, "Open YouTube")
    open_bot_chat(q)
    tap_card_link(q, "Open YouTube")
    confirm(q)
    q.check(in_app_browser(q), "Relay's in-app browser shows the page (not the YouTube app)")
    q.check(not q.find(id="url_bar"), "not Chrome")
    q.shot("in-app")

    q.flow_begin("LINK-A2", "open: external opens the system browser")
    card(q, "Open in browser", "external")
    open_bot_chat(q)
    tap_card_link(q, "Open in browser")
    confirm(q)
    for skip in ("Use without an account", "No thanks"):
        if q.find(skip):
            q.tap(skip)
            time.sleep(3)
    q.check(not in_relay(q), "Relay left the screen for the system browser")
    q.shot("system-browser")

    q.flow_begin("LINK-A3", "a Hub card with link {url} opens in-app")
    q.seed("hub_post", slug="wl-hub-default", title="Link default", fields={"value": "1", "label": "YouTube"},
           link={"url": URL})
    q.launch()
    time.sleep(6)
    # By its drawn text: the band's accessibility bounds lag its layout after a launch.
    if not q.wait_for("Link default", ocr="only", timeout=10):
        # The chat list's band shows only new cards: the Hub panel (its button left of «Relay») shows them all.
        q.tap("Hub", type="Button", timeout=10)
        time.sleep(2)
    q.tap_text("Link default", timeout=15)
    time.sleep(6)
    q.check(in_app_browser(q), "the Hub card's link opened in Relay's in-app browser")
    q.shot("hub-in-app")
    q.seed("hub_remove", slug="wl-hub-default")
