"""Hub, Apps and drawer helpers for the relay_qa scenarios (docs/relay-hub-apps-qa.md).

The bot's side goes through `q.seed` (tools/relay_qa/seed.py: the dev bot agent-browser, on the mini). Every
scenario starts from `hub_reset` (no card of the bot, the bot not muted) and seeds the cards it needs, from one
fixed set of slugs, so the band only ever shows cards `hub/cards-open` taps (control coverage).

Relay's own words follow Telegram's language (English in this build), so texts are matched in both languages."""

BOT = "wkknx6834ty1bbq367n5w99btr"
BOT_NAME = "Agent Browser"
# The fixed set (at most 6 cards per bot): s cards a, b, new; m cards m1..m3.
SLUGS_S = ("qa-a", "qa-b", "qa-new")
SLUGS_M = ("qa-m1", "qa-m2", "qa-m3")
TITLES = {"qa-a": "QA Alpha", "qa-b": "QA Beta", "qa-new": "QA New", "qa-m1": "QA Wide One", "qa-m2": "QA Wide Two",
          "qa-m3": "QA Wide Three"}


def card_id(slug):
    return "relay-hub-card-%s.%s" % (BOT, slug)


def post(q, slug, value=None):
    """The bot posts (or replaces) one of the fixed cards."""
    wide = slug in SLUGS_M
    return q.seed("hub_post", slug=slug, title=TITLES[slug], size="m" if wide else "s", sizes=["m"] if wide else ["s"],
                  fields={"value": value or slug.upper()}, visual={"icon": "🧪"})


def start(q, *slugs):
    """No card of the bot and no choice of the person about the fixed cards (a snooze, a pin from an earlier run), then
    the given ones; the app pulls them on its relaunch."""
    q.seed("hub_reset")
    for slug in SLUGS_S + SLUGS_M:
        q.setup("relevance", do="forget", target="hub:%s.%s" % (BOT, slug))
    for slug in slugs:
        post(q, slug)
    q.seed("wait", seconds=1.5)


def open_band(q):
    """The chat list's Hub band: the title hint (a real tap), else the person's other way in, a pull past the list's
    top (so a scenario about something else still reaches the band on a build where the hint does not work)."""
    q.step("Tap the title hint: the Hub band shows")
    q.tap(id="relay-hub-hint")
    if q.wait_for(id="relay-hub-card-*", timeout=3.0):
        q.see(id="relay-hub-card-*", timeout=1)
        return
    if q.wait_for(id="relay-hub-inline-footer", timeout=0.5):
        q.see(id="relay-hub-inline-footer", timeout=1)
        return
    q.step("The band did not open from the hint: pull the chat list down instead")
    # After folding the band the tree may still list Archive or Search under the folder
    # tabs. A pull starting there opened the folder menu instead of scrolling the chats.
    q.screen()
    start = (0.18 if q.screen_w >= 700 else 0.5, 0.4)
    q.swipe("down", at=start, distance=0.48)
    if not q.wait_for(id="relay-hub-card-*", timeout=2):
        # A long list may have needed the first pull just to get back to the top.
        q.swipe("down", at=start, distance=0.48)
    q.see(id="relay-hub-card-*", timeout=8)


def fold_band(q):
    q.step("Scroll the chat list up: the band folds away")
    q.screen()
    # iPad: the chat list is the left column (a swipe at the centre lands on the detail column).
    q.swipe("up", at=(0.18, 0.6) if q.screen_w >= 700 else None, distance=0.5)
    q.not_see(id="relay-hub-card-*", timeout=4)


def first_card(q):
    cards = q.find(id="relay-hub-card-*")
    if not cards:
        q.fail("no Hub card on screen")
    return cards[0]


def menu_tap(q, en, ru, timeout=4.0):
    """A row of Telegram's context menu or action sheet, by its text in either language."""
    q.tap_text((en, ru), timeout=timeout)


def reveal_card(q, slug):
    """The card on screen: behind «N more» the footer shows the rest (the person's own way to them)."""
    if q.find(id=card_id(slug)):
        return
    footer = q.find(id="relay-hub-inline-footer")
    if not footer:
        q.fail("card %s is not in the band and there is no footer" % slug)
    q.tap(id="relay-hub-inline-footer")
    if not q.find(id=card_id(slug)):
        rows = q.find(("Show ", "Показать ещё"), ocr="only")
        if rows:
            q.tap_text(("Show ", "Показать ещё"))
