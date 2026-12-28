"""Home Screen widgets (docs/relay-home-widgets.md): driving the springboard like a person.

The widgets live outside Relay, on SpringBoard. What the runner can do there (measured on the iOS 27 simulator,
2026-12-15, lane `hw`):
- SpringBoard's accessibility tree is readable (AXe): icons, the page control, the jiggle-mode «Edit»/«Done» buttons,
  the delete badges, the gallery's rows and its «Add Widget» button, and each placed widget as one element
  `#Relay` with the value «Widget» (its content is not in the tree);
- the widget's content and the Edit Widget sheet (a remote view) are read by OCR only, and tapped by OCR'd text;
- a widget's inner buttons (↻, scoreboard ±) have no accessibility element on SpringBoard: they are touched at a
  point measured from the widget's frame (`tap_in_widget`, which says so in the log).

SpringBoard's language is the simulator's at boot (English on these lanes even with Relay in Russian), so its own
labels are matched in both languages; Relay's words inside the widget follow Relay's language.
"""
import re
import time

SB = {
    "edit": ("Edit", "Править", "Изменить"),  # «Изменить» on iOS 27 SpringBoard (the rc2 lane)
    "done": ("Done", "Готово"),
    "add_widget": ("Add Widget", "Добавить виджет"),
    "remove": ("Remove", "Удалить"),
}
SIZES = {"s": 0, "m": 1, "l": 2}


def bot_name(q):
    return "Agent Browser"


# --- Relay side ---------------------------------------------------------------------------------------------------

def post_card(q, slug, title, template, fields, visual=None, **kw):
    """The bot posts (or replaces) a home card for the person (the bot's tool, as Hermes runs it)."""
    return q.seed("home_post", slug=slug, title=title, template=template, fields=fields, visual=visual, **kw)


def reset_cards(q):
    q.seed("home_reset")


def server_card(q, slug):
    """The person's server copy of a card (what Relay and the widget read)."""
    for w in q.seed("home_person_list").get("widgets", []):
        if w.get("slug") == slug:
            return w
    return None


def relay_state(q):
    return q.setup("nav", do="home", op="state").get("extra", {}).get("home", {})


def wait_catalog(q, slug, timeout=20.0):
    """Relay has the card in the App Group catalog (it writes it from the server's event or its pull)."""
    deadline = time.time() + timeout
    while time.time() < deadline:
        keys = relay_state(q).get("catalog_items", [])
        if any(k.endswith("." + slug) for k in keys):
            return True
        time.sleep(1.0)
    return False


# --- SpringBoard: pages and jiggle mode ------------------------------------------------------------------------------

def page(q):
    # The page dots, or (iOS 27 with the dots folded into it) the Home Screen's search pill, a slider whose value is
    # the page («Page 2 of 2» on the rc-fresh lane).
    pc = q.find(id="Page control") or [e for e in q.find(id="spotlight-pill") if any(ch.isdigit() for ch in (e.value or ""))]
    if not pc:
        return None, None
    v = pc[0].value  # "Page 2 of 3" / "Страница 2 из 3"
    nums = [int(t) for t in v.replace(",", " ").split() if t.isdigit()]
    return (nums[0], nums[1]) if len(nums) >= 2 else (None, None)


WPAGE = [None]   # the page the scenario's widgets ended up on (SpringBoard sometimes puts a new widget elsewhere)


def to_page(q, n=2, exact=False):
    """The Home Screen's page `n` (widgets are placed on page 2, which has room; `n=2` means the widgets' page once
    `place` found them elsewhere). Home presses settle before the page is read (a read mid-animation reports the page
    it is going to)."""
    if n == 2 and not exact and WPAGE[0]:
        n = WPAGE[0]
    q.home()
    time.sleep(0.8)
    for _ in range(6):
        cur, total = page(q)
        if cur is None:                  # App Library, Today view, a sheet: Home again
            q.home()
            time.sleep(0.8)
            continue
        if cur == n:
            time.sleep(0.5)
            if page(q)[0] == n:
                return
            continue
        # from near one edge to near the other (a negative end point is not accepted by AXe)
        q.swipe("left" if cur < n else "right", at=(0.85 if cur < n else 0.15, 0.55), distance=0.65)
        time.sleep(0.8)
    q.fail("could not reach Home Screen page %d (at %s)" % (n, page(q)[0]))


def press(q, x, y, why, hold=1.4):
    """A long press at a point (SpringBoard's empty spots and widgets).

    On the iPad simulator (rc-4) the runner's long press (AXe `touch --down`, a pause, then `touch --up` in a second
    call) never reaches SpringBoard as one: the lone `--up` hangs ~44 s there and SpringBoard neither enters edit mode
    nor opens a widget's menu (measured on rc3-full-ipad: 48 s per press, no «Готово»). One AXe call with down, delay
    and up (the runner's `taps` op, one point) holds as a finger does there: edit mode in 3 s. The iPhone keeps the
    split press (there one call acted as a tap)."""
    width = getattr(q, "screen_w", 0)
    if not width:
        q.screen()
        width = q.screen_w
    if width >= 700:
        q.d.op("taps", points=[[x, y]], hold=hold)
    else:
        q.d.op("tap", x=x, y=y, hold=hold)
    q.real_inputs += 1
    q.log("LONG-PRESS %.0f,%.0f (%s)" % (x, y, why))


def widgets(q):
    """Placed Relay widgets on the visible page (left to right, top to bottom)."""
    out = [e for e in q.find(id="Relay") if "widget" in (e.value or "").lower() or "виджет" in (e.value or "").lower()]
    out = [e for e in out if 0 <= e.cx <= q.screen_w]
    return sorted(out, key=lambda e: (round(e.y / 40), e.x))


def empty_spot(q):
    """A point of the visible Home Screen page that no icon or widget covers (a long press there enters edit mode; on
    an icon it opens the icon's menu or app)."""
    els = [e for e in q.screen() if e.w > 0 and e.h > 0 and e.id and e.type in ("Button", "GenericElement", "Group")
           and e.id not in ("Home screen icons",) and e.w < q.screen_w * 0.95]
    dock = [e for e in q.screen() if e.label == "Dock"]
    pill = q.find(id="Page control") + q.find(id="spotlight-pill")
    bottom = min([dock[0].y if dock else q.screen_h * 0.86] + [p.y for p in pill]) - 40   # not the page dots
    y = bottom
    while y > 120:
        for fx in (0.5, 0.25, 0.75):
            x = q.screen_w * fx
            if not any(e.x - 6 <= x <= e.x + e.w + 6 and e.y - 6 <= y <= e.y + e.h + 6 for e in els):
                return x, y
        y -= 24
    return q.screen_w * 0.5, bottom


def jiggle(q):
    """Long-press an empty spot of the Home Screen: edit mode."""
    if q.find(SB["done"], exact=True, type="Button"):
        return
    here = page(q)[0]
    for attempt in range(3):
        x, y = empty_spot(q)
        press(q, x, y, "an empty spot of the Home Screen", hold=1.4 + 0.4 * attempt)
        if q.wait_for(SB["done"], exact=True, type="Button", timeout=4):
            return
        if here:                       # a menu or a page scrub instead: back to the page
            to_page(q, here, exact=True)
    q.fail("the Home Screen did not enter edit mode")


def unjiggle(q):
    done = q.find(SB["done"], exact=True, type="Button")
    if done:
        q.tap(SB["done"], exact=True, type="Button", settle=1.2)


def remove_all(q, pages=(1, 2, 3)):
    """Remove every Relay widget from the Home Screen (a clean start; not the action under test)."""
    q.step("Remove Relay widgets left from earlier runs")
    WPAGE[0] = None
    to_page(q, 1)
    total = page(q)[1] or 1
    # Removing a large widget lets icons flow back from the next page. SpringBoard then
    # drops a page and a swipe to the old last page lands in the App Library ("3 of 2").
    # Clean from the end so we have already visited any page that disappears.
    for n in sorted(pages, reverse=True):
        if n > total:
            continue
        to_page(q, n, exact=True)
        for _ in range(6):
            ws = widgets(q)
            if not ws:
                break
            jiggle(q)
            ws = widgets(q)
            if not ws:
                break
            remove_widget(q, ws[0])
            time.sleep(1.0)
        unjiggle(q)


def remove_widget(q, w):
    """In edit mode: the widget's delete badge → the alert's «Remove»."""
    badges = [b for b in q.find(id="DeleteButton") if abs(b.cx - w.x) < 20 and abs(b.cy - w.y) < 20]
    if not badges:
        q.fail("no delete badge on the Relay widget at %d,%d" % (w.x, w.y))
    q.tap_xy(badges[0].cx, badges[0].cy, "the widget's delete badge")
    for _ in range(12):
        btn = [e for e in q.find(SB["remove"], type="Button") if e.cy > 200]
        if btn:
            q.tap_xy(btn[-1].cx, btn[-1].cy, "Remove")
            break
        found = [t for t in q.find(SB["remove"], ocr="only") if t.label.strip().lower() in ("remove", "удалить")]
        if found:
            q.tap_xy(found[-1].cx, found[-1].cy, "Remove (OCR)")
            break
        time.sleep(0.4)
    time.sleep(1.0)


def add_widget(q, size="m"):
    """Edit → Add Widget → search «Relay» → the size → Add Widget (the gallery flow a person does).
    Returns the new widget's element."""
    before = widgets(q)
    open_gallery(q, size)
    adds = [e for e in q.find(SB["add_widget"], type="Button") if e.cy > q.screen_h * 0.75]
    if not adds:
        q.fail("no «Add Widget» button in the gallery")
    q.tap_xy(adds[0].cx, adds[0].cy, "Add Widget")
    time.sleep(2.5)
    unjiggle(q)
    after = widgets(q)
    q.check(len(after) == len(before) + 1, "one Relay widget more on the page (%d -> %d)" % (len(before), len(after)))
    new = [w for w in after if not any(abs(w.x - b.x) < 5 and abs(w.y - b.y) < 5 for b in before)]
    return new[0] if new else after[-1]


def open_gallery(q, size="m"):
    """Edit → Add Widget → search «Relay» → Relay's page of the gallery on `size` (its sample is what it shows)."""
    for attempt in range(3):
        jiggle(q)
        time.sleep(1.2)
        q.tap(SB["edit"], exact=True, type="Button")
        if not q.wait_for(SB["add_widget"], exact=True, type="Button", timeout=8):
            q.step("Edit's menu did not open: once more")
            q.home()
            time.sleep(1.0)
            continue
        time.sleep(0.5)
        q.tap(SB["add_widget"], exact=True, type="Button")
        if q.wait_for(type="TextField", timeout=15):
            break
        q.step("The gallery did not open (the tap left edit mode on a loaded host): once more")
        q.home()
        time.sleep(1.0)
    else:
        q.fail("Edit → Add Widget did not open the widget gallery in 3 tries")
    q.tap(type="TextField", timeout=15)
    q.paste("Relay")                         # SpringBoard's keyboard is not the US layout on these lanes
    time.sleep(1.5)
    rows = [e for e in q.wait_for("Relay", exact=True, type="Button") if not e.id and e.w > 150]  # not the icon
    if not rows:
        q.fail("the widget gallery does not list Relay")
    q.tap_xy(rows[0].cx, rows[0].cy, "the gallery's Relay row")
    time.sleep(2.0)
    q.see(("Виджет бота", "Bot widget"), ocr="only", timeout=20)
    for _ in range(SIZES[size]):
        q.swipe("left", at=(0.5, 0.6), distance=0.5)
        time.sleep(0.8)
    want = {"s": "small", "m": "medium", "l": "large"}[size]
    # A Russian SpringBoard (iOS 27, the rc2 lane) says «Виджет, Малый / Средний / Большой».
    want_ru = {"s": "малый", "m": "средний", "l": "большой"}[size]
    preview = [e for e in q.find("Relay, ", type="Button") if want in (e.value or "").lower() or want_ru in (e.value or "").lower()]
    if not preview:
        q.fail("the gallery is not on the %s size" % want)
    q.shot("gallery-%s" % size)
    return preview[0]


def widget_at(q, index=0):
    ws = widgets(q)
    if len(ws) <= index:
        q.fail("no Relay widget #%d on the page (%d)" % (index, len(ws)))
    return ws[index]


def configure(q, index, title, current=None):
    """Long-press the widget → Edit Widget → «Виджет» → pick `title` (the system's App Intent picker)."""
    w = widget_at(q, index)
    edit = []
    for attempt in range(2):
        press(q, w.cx, w.cy, "widget #%d" % index)
        deadline = time.time() + 4
        while time.time() < deadline and not edit:
            # The menu's item, not the words in the widget itself (rc-4: an unconfigured Relay widget's hint reads
            # «…Изменить виджет», and a tap there opened Relay on the iPad, where no context menu had come up).
            edit = [e for e in q.find(("Edit Widget", "Изменить виджет"), ocr="only")
                    if not (w.x - 4 <= e.cx <= w.x + w.w + 4 and w.y - 4 <= e.cy <= w.y + w.h + 4)]
        if edit:
            break
        q.home()
        time.sleep(1.0)
    if edit:
        q.tap_xy(edit[0].cx, edit[0].cy, "Edit Widget (context menu)")
    else:
        q.step("No context menu after the long press: Edit mode, then tap the widget (the other way to Edit Widget)")
        jiggle(q)
        w = widget_at(q, index)
        q.tap_xy(w.cx, w.cy, "the widget in edit mode")
    time.sleep(2.0)
    q.see(("Виджет бота", "Bot widget"), ocr="only", timeout=20)
    choose = q.find(current or ("Выберите виджет", "Choose a widget", "Choose widget"), ocr="only")
    if not choose:
        # the value is whatever card is chosen now: the row is the one under the «Виджет» label
        lab = q.find(("Виджет", "Widget"), exact=True, ocr="only")
        if not lab:
            q.fail("the Edit Widget sheet has no «Виджет» row")
        q.tap_xy(q.screen_w * 0.75, lab[-1].cy, "the «Виджет» parameter's value")
    else:
        q.tap_xy(choose[0].cx, choose[0].cy, "the «Виджет» parameter")
    time.sleep(1.8)
    return picker_rows(q)


def picker_rows(q):
    """The picker's rows as OCR lines (title, then «bot · line» subtitle)."""
    return [e for e in q.d.texts()]


def pick(q, title):
    # a row's title line is the title alone; a loose match also hits the sheet's description («…сделал ваш бот…»
    # contains «дела»), so exact first, then a line that starts with it, then Vision's misreads («Логода»)
    texts = q.d.texts()
    lines = [t for t in texts if len(t.label.strip()) <= len(title) + 3]
    # The row's emoji is read as junk around the title on the iPad's picker («) Чат с ботомłęŚî», gate-ipad-hw on
    # d8f0d3a1f7): still a short line, unlike the sheet's description, so a slightly longer line may hold the title.
    garbled = [t for t in texts if len(t.label.strip()) <= len(title) + 8]
    # The iPad's Edit Widget sheet does not cover the Home Screen: a placed widget showing the same card's title stays
    # readable behind it (rc-4: «Посылка DHL» on widget #0 was tapped instead of the picker's row). Not inside a widget.
    # (iPad only: the phone's sheet covers the page, while the tree still lists the widgets under it.)
    frames = [(w.x, w.y, w.w, w.h) for w in widgets(q)] if q.screen_w > 700 else []

    def clear(ts):
        return [t for t in ts if not any(x - 4 <= t.cx <= x + w + 4 and y - 4 <= t.cy <= y + h + 4 for x, y, w, h in frames)]
    raw = (q.find(title, exact=True, ocr="only")
           or [t for t in lines if t.label.strip().lower().startswith(title.lower())]
           or [t for t in lines if title[1:].lower() in t.label.lower()]
           or [t for t in garbled if title.lower() in t.label.lower()])
    found = (clear(q.find(title, exact=True, ocr="only"))
             or clear([t for t in lines if t.label.strip().lower().startswith(title.lower())])
             or clear([t for t in lines if title[1:].lower() in t.label.lower()])
             or clear([t for t in garbled if title.lower() in t.label.lower()])
             # the sheet over a widget's place: its row is inside that (covered) frame; the tree still lists the widget
             or raw)
    if not found:
        q.fail("the picker has no «%s»" % title)
    q.tap_xy(found[0].cx, found[0].cy, "picker row «%s»" % title)
    time.sleep(1.5)
    close_edit(q)


def close_edit(q):
    """Tap outside the Edit Widget sheet."""
    q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.94, "outside the Edit Widget sheet")
    time.sleep(1.5)
    q.home()   # leave edit mode if the sheet left it on


def widget_text(q, index=0, w=None):
    """The OCR text inside a placed widget's frame (for screenshots' sake; prefer `widget_labels`)."""
    w = w or widget_at(q, index)
    # The widget's own crop (Vision on the whole screen garbles the right one of a row of widgets, rc-2).
    return [t for t in q.d.texts_in(w.x, w.y, w.w, w.h - 18)]


def widget_labels(q, index=0, w=None):
    """What the widget says, element by element (its own accessibility elements, reached by AXe's hit test)."""
    w = w or widget_at(q, index)
    return [e.label for e in q.widget_elements(w) if e.label]


def widget_sees(q, text, index=0, timeout=10.0, w=None, exact=False, probe=False):
    """The widget shows `text` (any of a list): OCR of its frame first (fast), else its own elements' labels (AXe's
    hit test, ~15 s a pass; `probe=False` skips it for timing checks)."""
    deadline = time.time() + timeout
    wants = text if isinstance(text, (list, tuple)) else [text]

    def digits(l):
        # Vision in a Russian widget reads a zero by a digit or «%» as the Cyrillic «О» (rc-2: «0%» → «О%»).
        l = re.sub(r"(?<=\d)[ОоOo]|[ОоOo](?=[\d%])", "0", l)   # Latin «O%» too (rc-3 full run)
        return re.sub(r"(?<=[\d\-−])З|З(?=[\d°%])", "3", l)     # «-3°c» read as «-З°c»

    def yo(t):
        # Vision drops the diaeresis now and then (iPad, rc-3 full run: «Виджет удалён» read «Виджет удален»).
        return t.lower().replace("ё", "е")

    def match(labels):
        labels = labels + [digits(l) for l in labels]
        return [x for x in wants if any((yo(x) == yo(l.strip())) if exact else (yo(x) in yo(l))
                                        for l in labels)]
    seen = []
    while True:
        cur = w or widget_at(q, index)
        seen = [t.label for t in widget_text(q, w=cur)]
        hit = match(seen + [" ".join(seen)])             # a text OCR read as two lines
        if not hit and probe:
            labels = widget_labels(q, w=cur)
            hit = match(labels)
            seen = seen + ["(ax) " + " | ".join(labels)]
        if hit:
            q.assertions += 1
            q.log("WIDGET-SEE %r in %r" % (hit[0], " | ".join(seen)[:240]))
            return seen
        if time.time() > deadline:
            q.fail("widget #%d does not show %r (it shows %r)" % (index, text, " | ".join(seen)[:300]))
        time.sleep(1.0)


def widget_not_sees(q, text, index=0, w=None):
    w = w or widget_at(q, index)
    labels = widget_labels(q, w=w) + [t.label for t in widget_text(q, w=w)]
    if any(text.lower() in l.lower() for l in labels):
        q.fail("widget #%d shows %r: %r" % (index, text, " | ".join(labels)[:300]))
    q.assertions += 1
    q.log("WIDGET-NOT-SEE %r" % text)


def tap_in_widget(q, fx, fy, why, index=0, w=None):
    """A point inside the widget, as fractions of its frame (its inner buttons have no accessibility element)."""
    w = w or widget_at(q, index)
    q.tap_xy(w.x + w.w * fx, w.y + w.h * fy, why)


def find_widget(q, text):
    """(page, index) of the first Relay widget, on any Home Screen page, whose OCR shows `text` (SpringBoard reflows
    a page when a widget is added, so a new widget can end up on another page)."""
    to_page(q, 1)
    total = page(q)[1] or 1
    for n in range(1, total + 1):
        to_page(q, n, exact=True)
        for i, w in enumerate(widgets(q)):
            if any(text.lower() in t.label.lower() for t in widget_text(q, w=w)) or \
                    text.lower() in " ".join(t.label for t in widget_text(q, w=w)).lower():
                return n, i
    return None, None


def open_widget(q, index=0):
    """Tap the widget. SpringBoard ignores the first tap on a widget right after an edit-mode session or the Edit
    Widget sheet (seen on iPhone and iPad: a second tap opens the link), so a tap that opens nothing is repeated once
    and logged."""
    def opened(seconds):
        # A cold launch of a terminated Relay on a busy simulator can take longer than 3 s (rc-2: tap-targets).
        deadline = time.time() + seconds
        while True:
            time.sleep(1.5)
            if frontmost_is_relay(q):
                return True
            if time.time() > deadline:
                return False

    w = widget_at(q, index)
    q.tap_xy(w.cx, w.y + w.h * 0.45, "the widget (tap anywhere)")
    if not opened(8.0):
        q.log("the first tap opened nothing: once more")
        w = widget_at(q, index)
        q.tap_xy(w.cx, w.y + w.h * 0.45, "the widget, again")
        opened(8.0)


def hub_card_ids(q):
    return [e.id for e in q.find(id="relay-hub-card-*")]


def stamp_now(q):
    """«Обновлено в HH:MM» for a post made now (the simulator's clock; the status bar is pinned to 9:41)."""
    return time.strftime("%H:%M")


PARCEL = {"steps": ["Отправлена", "Сортировка", "В пути", "Доставлена"], "current": 2}


def start(q, cards=(), clear_widgets=True):
    """No home card of the bot for the person and no Relay widget on the Home Screen, then the given cards
    (slug, title, template, fields, visual); Relay pulls them on its relaunch."""
    reset_cards(q)
    for c in cards:
        # A card may end with a dict of the post's extra arguments (e.g. {"stale_after": 3600}).
        if c and isinstance(c[-1], dict):
            post_card(q, *c[:-1], **c[-1])
        else:
            post_card(q, *c)
    if clear_widgets:
        remove_all(q)
    q.launch()
    # A scenario that failed while offline leaves the DEBUG switch on (`home op=offline`), and no widget tap is sent
    # after it (rc-4: location/home-list-nearest, then home-list-repost-keeps-marks with nothing on the server).
    q.setup("nav", do="home", op="offline", on="0")
    for c in cards:
        if not wait_catalog(q, c[0]):
            q.fail("Relay never wrote card %s into the widgets' catalog" % c[0])


def place(q, title, size="m", index=None):
    """On page 2: add a Relay widget of `size` and choose `title` for it (gallery, then Edit Widget). Returns its
    index on the page."""
    to_page(q, 2)
    w = add_widget(q, size)
    idx = [i for i, e in enumerate(widgets(q)) if abs(e.x - w.x) < 5 and abs(e.y - w.y) < 5]
    idx = idx[0] if idx else len(widgets(q)) - 1
    # the new widget is the unconfigured one (SpringBoard may move the others when it inserts it)
    blank = [i for i, e in enumerate(widgets(q))
             if any(k in " ".join(t.label for t in widget_text(q, w=e)).lower()
                    for k in ("удерживайте", "изменить виджет", "hold", "edit widget"))]
    if blank and idx not in blank:
        q.log("the new widget is #%d, not #%d" % (blank[0], idx))
        idx = blank[0]
    configure(q, idx, title)
    pick(q, title)
    to_page(q, 2)
    if not any(title.lower() in " ".join(t.label for t in widget_text(q, w=x)).lower() for x in widgets(q)):
        pg, i = find_widget(q, title)
        if pg is not None:
            q.log("the widget is on page %d, not %s" % (pg, WPAGE[0] or 2))
            WPAGE[0] = pg
            to_page(q, 2)
            return i
    return idx


def open_bot_chat(q):
    q.step("Open the bot's chat")
    time.sleep(1.5)                             # the chat list settles after launch (a tap mid-scroll misses)
    # visible pixels only: on the iPad the tree also lists another chat list hidden behind the detail pane
    if not q.find(bot_name(q), ocr="only", below=140):
        q.step("The bot's chat is further down: search for it")
        q.tap(("Поиск", "Search"), timeout=8)
        q.paste(bot_name(q))
        time.sleep(2.0)
    q.tap_text(bot_name(q), timeout=10, below=140)
    if not q.wait_for(("Отправить медиа", "Attach Media", "Send Media"), type="Button", timeout=6):
        q.tap_text(bot_name(q), timeout=5, below=140)
    q.see(("Отправить медиа", "Attach Media", "Send Media"), type="Button", timeout=8)


def tap_newest_add_button(q, title=None):
    """The «На экран «Домой»» button under the bot's newest announcement (of `title`, when given): the chat opens at
    the first unread message, so scroll to the newest one first, then take the button right under that message
    (older announcements of removed cards keep their buttons)."""
    label = q.L("Add to Home Screen", "На экран «Домой»")
    top, bottom = 110, q.screen_h - 85           # under the navigation bar, above the composer
    for attempt in range(3):
        for _ in range(4 if attempt == 0 else 1):
            q.swipe("up", at=(0.5, 0.55), distance=0.4 if attempt == 0 else 0.15, settle=0.5)
        time.sleep(1.0)
        buttons = [b for b in q.wait_for(label, type="Button", timeout=10) if top < b.cy < bottom]
        if not title:
            if buttons:
                b = max(buttons, key=lambda e: e.cy)
                break
            continue
        allb = q.find(label, type="Button")
        msgs = [m for m in q.find(title) if m.type != "Button" and "виджет" in (m.value + m.label).lower()
                and top < m.cy < bottom
                and any(abs(m.x - b.x) < 60 for b in allb)]   # the chat's bubbles, not the iPad's chat list
        if not msgs:                        # the iPad's chat pane exposes buttons but not the messages' text
            msgs = [m for m in q.find(title, ocr="only") if top < m.cy < bottom
                    and any(m.x >= b.x - 20 for b in buttons)]
        if msgs:
            m = max(msgs, key=lambda e: e.cy)
            under = [x for x in buttons if x.cy > m.cy]
            if under:
                b = min(under, key=lambda e: e.cy)
                break
        q.step("The newest announcement's button is below the composer: scroll a little")
    else:
        # the chat is scrolled to its end by now: the lowest button belongs to the newest announcement
        buttons = [x for x in q.find(label, type="Button") if top < x.cy < bottom]
        if not buttons:
            q.fail("no «На экран «Домой»» button under the bot's newest message")
        q.log("the newest announcement's text is not readable here: the lowest button")
        b = max(buttons, key=lambda e: e.cy)
    q.tap_xy(b.cx, b.cy, "the «На экран «Домой»» button under the newest announcement")
    return b


def png_rows(png, upto):
    """Decoded rows 0..upto of a PNG screenshot (8-bit RGB/RGBA, no interlace), for colour checks (the stamp's
    warning colour) that OCR cannot make. Returns (rows, bytes per pixel)."""
    import struct
    import zlib
    pos, chunks, w, bpp = 8, [], None, 4
    while pos < len(png):
        n = struct.unpack(">I", png[pos:pos + 4])[0]
        kind = png[pos + 4:pos + 8]
        data = png[pos + 8:pos + 8 + n]
        if kind == b"IHDR":
            w, h, depth, ctype = struct.unpack(">IIBB", data[:10])
            bpp = 4 if ctype == 6 else 3
        elif kind == b"IDAT":
            chunks.append(data)
        pos += 12 + n
    raw = zlib.decompress(b"".join(chunks))
    stride = w * bpp
    prev = bytes(stride)
    rows = []
    for row in range(upto + 1):
        off = row * (stride + 1)
        f = raw[off]
        cur = bytearray(raw[off + 1:off + 1 + stride])
        if f == 2:
            cur = bytearray((x + y) & 255 for x, y in zip(cur, prev))
        elif f in (1, 3, 4):
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                if f == 1:
                    cur[i] = (cur[i] + a) & 255
                elif f == 3:
                    cur[i] = (cur[i] + (a + b) // 2) & 255
                else:
                    c = prev[i - bpp] if i >= bpp else 0
                    pp = a + b - c
                    pa, pb, pc = abs(pp - a), abs(pp - b), abs(pp - c)
                    cur[i] = (cur[i] + (a if pa <= pb and pa <= pc else (b if pb <= pc else c))) & 255
        rows.append(bytes(cur))
        prev = cur
    return rows, bpp


def text_colour(q, el):
    """The most saturated pixel colour inside an OCR'd text's box (points → pixels at 3x): orange for a stale stamp,
    grey for a fresh one."""
    rows, bpp = png_rows(q.d.png(), int((el.y + el.h) * 3) + 1)
    best, sat = (0, 0, 0), -1
    for fx in range(2, 19):
        for fy in (0.3, 0.45, 0.6, 0.75):
            x, y = int((el.x + el.w * fx / 20.0) * 3), int((el.y + el.h * fy) * 3)
            px = tuple(rows[y][x * bpp:x * bpp + 3])
            s = max(px) - min(px)
            if s > sat:
                best, sat = px, s
    return best


def score_names(q, w, texts):
    """Find both side labels without counting a duplicate OCR box as another side."""
    names = {}

    def collect(items):
        for t in items:
            side = int(t.cx >= w.cx)
            if t.label.strip() in (("Мы", "Us"), ("Они", "Them"))[side]:
                names.setdefault(side, t)

    collect(texts)
    if len(names) < 2:
        # Vision can read a short label upside down on the whole board ("Мы" as "I9W").
        # Isolate that column and exclude the widget title, using the other name as a guide.
        top = next((t.y - 9 for t in names.values()), w.y + (w.h - 18) * 0.2)
        for side in (0, 1):
            if side not in names:
                collect(q.d.texts_in(w.x + side * w.w / 2, max(w.y, top), w.w / 2, 70))
    return [names[k] for k in sorted(names)]


def scores(q, w=None, els=None):
    """The scoreboard's two scores as the widget shows them: OCR finds the two names (a lone digit is below Vision's
    reach), then AXe's hit test reads the number texts under each name."""
    w = w or widget_at(q, 0)
    if els is None:
        texts = widget_text(q, w=w)
        names = score_names(q, w, texts)
        pts = [(n.cx, n.y + n.h + dy) for n in names[:2] for dy in (8, 16, 24, 32)]
        els = q.widget_probe(w, pts) if len(names) == 2 else q.widget_elements(w)
    nums = (set(), set())
    for e in els:
        if e.type == "StaticText" and e.label.strip().isdigit():
            nums[int(e.cx >= w.cx)].add(int(e.label))
    # Two hits on a shifting digit never count as a complete board.
    return tuple(next(iter(side)) for side in nums if len(side) == 1)


def controls(q, w=None):
    """The widget's buttons (scoreboard ±, ↻) by AXe's hit test at the points where they are drawn, found from the OCR
    of the texts around them (a full probe of the widget takes minutes under load)."""
    w = w or widget_at(q, 0)
    texts = widget_text(q, w=w)
    pts = []
    names = score_names(q, w, texts)
    for n in names:
        for dx in (-38, -30, 30, 38):
            # 58, 66: the iPhone 17 Pro's widget. The iPhone Air's is taller, its buttons 70..100 pt under the name's
            # top: with two rows only, scoreboard never found its «+» there. A hit counts only by the button's id.
            for dy in (58, 66, 76, 86):
                pts.append((n.cx + dx, n.y + dy))
    for t in texts:
        if "бновлено" in t.label or "pdated" in t.label:
            pts += [(w.x + w.w - 34, t.cy), (w.x + w.w - 28, t.cy)]
    els = q.widget_probe(w, pts) if len(names) == 2 else q.widget_elements(w)
    seen, out = set(), []
    for e in els:
        if e.type == "Button" and (e.id, e.label) not in seen:
            seen.add((e.id, e.label))
            out.append(e)
    q.log("CONTROLS %s" % ", ".join("%s @%d,%d" % (e.id or e.label, e.cx, e.cy) for e in out))
    return out


def score_band(q, w):
    """The strip of the widget with the side names and the scores under them (screen points: x, y, w, h)."""
    names = score_names(q, w, widget_text(q, w=w))
    if len(names) < 2:
        q.fail("the scoreboard's side names were not found in the widget")
    top = min(n.y for n in names) - 4
    return (w.x, top, w.w, 70)


def drawn_scores(q, band):
    """The two scores as the Home Screen draws them (OCR of `score_band`'s crop: what a person sees, which is not
    always the widget's accessibility tree, HOME-014): a tuple, or None when unreadable."""
    texts = q.d.texts_in(*band)
    digits = [t for t in texts if t.label.strip().isdigit() and t.h >= 14]
    if len(digits) < 2:
        q.log("DRAWN-SCORES unreadable: %r" % [t.label for t in texts])
        return None
    digits.sort(key=lambda t: t.x)
    return (int(digits[0].label.strip()), int(digits[-1].label.strip()))


def wait_scores(q, want, timeout=8.0, w=None):
    deadline = time.time() + timeout
    got = None
    while True:
        got = scores(q, w)
        if got == tuple(want):
            q.assertions += 1
            q.log("WIDGET-SCORES %s" % (got,))
            return got
        if time.time() > deadline:
            q.fail("the widget shows %s, not %s" % (got, tuple(want)))
        time.sleep(0.8)


def server_scores(q, slug):
    c = server_card(q, slug) or {}
    return tuple(int(s.get("score", 0)) for s in (c.get("fields") or {}).get("sides", []))


def wait_server_scores(q, slug, want, timeout=10.0):
    t0 = time.time()
    got = None
    while True:
        got = server_scores(q, slug)
        if got == tuple(want):
            q.assertions += 1
            q.log("SERVER-SCORES %s after %.1f s" % (got, time.time() - t0))
            return time.time() - t0
        if time.time() - t0 > timeout:
            q.fail("the server's copy is %s, not %s, after %.0f s" % (got, tuple(want), timeout))
        time.sleep(0.4)


def frontmost_is_relay(q):
    app = next((e for e in q.screen() if e.type == "Application"), None)
    return bool(app and "relay" in (app.label or "").lower())


def debug_home(q, op, **kw):
    """The debug remote's home ops (setup only): Relay must be in the foreground to answer."""
    return q.setup("nav", do="home", op=op, **kw)
