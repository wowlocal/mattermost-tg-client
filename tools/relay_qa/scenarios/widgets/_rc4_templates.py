"""rc-4 (Vladimir's templates, docs/relay-inline-widgets.md §10): the dev bot's real-model answers — a live calculator,
photo cards and a cards carousel — replayed into the lane person's DM (SEED: widget_template with the exact name, data
and caption the model posted on relaybrowser, fixtures/rc4-widgets/*.json), then looked at and used with real touches:
the calculator's slider dragged, the carousel swiped. Files starting with _ are not scenarios."""
import json
import os
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(os.path.dirname(HERE), "..", "fixtures", "rc4-widgets")


def load(name):
    with open(os.path.join(FIX, name + ".json")) as f:
        return json.load(f)


def post(q, name):
    """The bot posts the model's card again (SEED); returns its data."""
    w = load(name)
    q.seed("widget_template", name=w["name"], data=w["data"], caption=w["caption"])
    return w


def middle(q, texts, tries=8):
    """Scroll until one of the texts is in the middle part of the screen (the newest card is the lowest: the chat is
    scrolled towards it first, then back); returns its element."""
    for i in range(tries):
        q.screen()
        found = [e for e in q.find(texts, ocr="only") if 120 < e.cy < q.screen_h - 200]
        if found:
            return max(found, key=lambda e: e.cy)
        q.swipe("up" if i < 4 else "down", distance=0.3)
        time.sleep(1.0)
    q.fail("not on screen: %s" % (texts,))


def money(q):
    return sorted(e.label for e in q.find("₽", ocr="only"))


def left_dm(q):
    """The chat took a horizontal drag: Telegram's swipe to reply opened the thread, or the swipe back left the chat."""
    chats = () if q.screen_w > 700 else ("Чаты", "Chats")   # the iPad's chat list is always beside the chat
    return bool(q.find(("Replies", "No replies yet", "Ответы", "Ответов пока нет") + chats, exact=True, ocr="only"))


def back_to_dm(q, anchor):
    """A horizontal drag the chat took (Telegram's swipe to reply opens the thread, the swipe back leaves the chat):
    back to the DM, with the card in view again."""
    for _ in range(3):
        if q.find(anchor, ocr="only"):
            if not q.find(("Replies", "Ответы", "No replies yet"), ocr="only"):
                return
        q.back()
        time.sleep(1.5)
        if q.find(("Agent Browser",), exact=True, ocr="only") and not q.find(anchor, ocr="only"):
            q.tap_text("Agent Browser", exact=True)
            time.sleep(3)


def run_cards(q):
    """The three cards, each checked on screen; the slider and the carousel used by a drag, which is the card's on both
    platforms: a lost one fails (WIDG-001, fixed in rc-4.1)."""
    q.flow_begin("VLAD-W1", "a live calculator: the rate slider moves the totals (drag, then a tap on its track)")
    calc = post(q, "calculator")
    title = calc["data"]["title"]
    q.see(title, ocr="only", timeout=30)
    time.sleep(2.0)
    label = middle(q, calc["data"]["inputs"][1]["label"])
    q.shot("calculator")
    before = money(q)
    # the slider's track is ~22 pt under its label; the rate (18 of 0..30) has its thumb at ~60 % of the track
    y = label.cy + 22
    q.drag(q.screen_w * 0.53, y, q.screen_w * 0.2, y, "the rate slider's thumb, to the left", duration=1.0, settle=1.5)
    after = money(q)
    dragged = before != after and bool(after) and not left_dm(q)
    q.shot("calculator-dragged")
    q.check(dragged, "the drag moved the totals, the chat did not take it (WIDG-001): %s → %s" % (before[:3], after[:3]))

    q.flow_begin("VLAD-W2", "photo cards: the item with its photo, title and price")
    cards = post(q, "photo_cards")
    first = cards["data"]["items"][0]
    q.see(first["title"][:14], ocr="only", timeout=40)
    time.sleep(3.0)
    middle(q, first["title"][:14])
    q.shot("photo-cards")
    q.check(bool(q.find(first.get("value") or first["title"][:12], ocr="only")), "the first card's price is shown")

    q.flow_begin("VLAD-W3", "the cards carousel: the next card comes into view (swipe, then the › button)")
    car = post(q, "carousel")
    c1, c2 = car["data"]["items"][0]["title"], car["data"]["items"][1]["title"]
    k2 = c2.split("·")[0].strip()        # OCR reads the middle dot as a bullet: match the words before it

    def second_in_front():
        """The second card is the one in front: its title starts in the left half (it peeks at the right edge before)."""
        return any(x.cx < q.screen_w * 0.5 for x in q.find(k2, ocr="only"))
    q.see(c1[:14], ocr="only", timeout=40)
    time.sleep(3.0)
    e = middle(q, c1[:14])
    q.shot("carousel")
    q.drag(q.screen_w * 0.8, e.cy, q.screen_w * 0.2, e.cy, "the carousel, sideways", duration=0.6, settle=1.5)
    q.shot("carousel-swiped")
    q.check(second_in_front() and not left_dm(q), "the swipe shows «%s», the chat did not take it (WIDG-001)" % c2)


OPEN_PROMPT = ("Open this link?", "Открыть эту ссылку?", "Open link", "Открыть ссылку", "Виджет хочет открыть")


def run_row_links(q):
    """The real model's answer to «где брать печатки … дай ссылки на маршрут в 2ГИС» (fixtures/rc4-widgets/
    stamps_list.json): one list card, every place a row with its route, grouped, paged with «Ещё N»."""
    q.flow_begin("ROWS-1", "a long list of places: grouped rows, the first page, «Ещё N» shows the next page")
    card = post(q, "stamps_list")
    items = card["data"]["items"]
    first = items[0]["title"][:18]
    q.see(first, ocr="only", timeout=40)
    time.sleep(2.5)
    middle(q, first)
    q.shot("stamps-list")
    more = [e for e in q.find(("Ещё", "more"), ocr="only") if 120 < e.cy < q.screen_h - 150]
    if not more:
        more = [middle(q, ("Ещё 5", "Ещё", "more"))]
    q.check(bool(more), "the card has «Ещё N»")
    if more:
        q.tap_xy(more[-1].cx, more[-1].cy, "«Ещё N»")
        time.sleep(1.5)
        q.shot("stamps-page-2")
        q.check(not q.find(first, ocr="only"), "the next page replaced the first one inside the card")
    q.flow_begin("ROWS-2", "a row opens its route at once, with no question")
    title = None
    for it in items:
        hit = [e for e in q.find(it["title"][:14], ocr="only") if 120 < e.cy < q.screen_h - 200]
        if hit:
            title = hit[0]
            break
    q.check(title is not None, "a row of the page is on screen")
    q.tap_xy(title.cx, title.cy, "a place's row")
    time.sleep(3.0)
    q.check(not q.find(OPEN_PROMPT, ocr="only"), "the row's tap asks nothing")
    q.check(not q.find(it["title"][:14], ocr="only"), "the route's page covers the chat")
    q.shot("stamps-row-opened")
