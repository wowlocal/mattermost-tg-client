"""rc-4.1 (the owner: «из apps виджетов (compact и rich) потести переходы в браузер»): every way out of a bot's app into
the browser, as data. A cell is a surface (a compact tile, a rich tile, the card a tile expands into, the app full
screen) and a link in it; one tap opens the browser on top of everything, with no question, and closing it comes back to
the surface. The place is the lane's: a phone's round Apps button opens the drawer, an iPad's the full Apps tab.

The fixture apps are neutral (example.com). The last one is a copy of the owner's «Горячее у DHH», read from its folder
at run time (never kept here), in both open modes. Files starting with _ are not scenarios."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import CONFIRM, back_to_relay, close_browser, dismiss_open_prompt, frontmost_is_relay  # noqa: E402

OWNER_APP = os.path.expanduser("~/.hermes/relay_apps/dhh-hot")
QUESTIONS = CONFIRM + ("Open link", "Открыть ссылку")
SITE = ("Example Domain", "This domain is for use", "Данный домен")
STYLE = ("<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'><style>body{font:600 16px "
         "sans-serif;margin:10px;color:#fff;background:#234}a,button{display:block;box-sizing:border-box;width:100%;height:36px;"
         "margin-top:7px;border:0;border-radius:9px;background:#2a7;color:#fff;font:600 16px/36px sans-serif;text-align:center;"
         "text-decoration:none}</style>")
# label -> (its markup, how it opens). `app` with no app for example.com falls back to Relay's browser.
LINKS = {
    "Blank target": ("<a target=_blank rel=noopener href='https://example.com/?blank'>%s</a>", "in_app"),
    "Same window": ("<a href='https://example.com/?plain'>%s</a>", "in_app"),
    "Script default": ("<button onclick=\"relay.openLink('https://example.com/?js')\">%s</button>", "in_app"),
    "Script app": ("<button onclick=\"relay.openLink('https://example.com/?app',{open:'app'})\">%s</button>", "in_app"),
    "Script external": ("<button onclick=\"relay.openLink('https://example.com/?ext',{open:'external'})\">%s</button>", "external"),
}


def buttons(names):
    return "".join(LINKS[n][0] % n for n in names)


def widget(id, size, interactive, entry):
    return {"id": id, "name": id, "entry": entry, "sizes": [size], "default": size, "interactive": interactive, "open": "/"}


READY = "<script>window.relay&&relay.widget&&relay.widget.ready()</script>"
APPS = {
    "qa-ways-card": ("Ways Card", {
        "index.html": STYLE + "<div style='margin-top:60px'>Ways inside</div>" + buttons(LINKS),
        "compact.html": STYLE + "<div>Ways tile A</div>" + READY,
        "chip.html": STYLE + "<div>Ways chip</div>" + LINKS["Blank target"][0] % "Chip link" + READY,
        "rich.html": STYLE + "<div>Ways rich</div>" + buttons(LINKS) + READY,
        "relay.json": json.dumps({"open_mode": "expand", "card_height": 420, "widgets": [
            widget("compact", "s", False, "compact.html"), widget("chip", "s", True, "chip.html"),
            widget("rich", "l", True, "rich.html")]})}),
    "qa-ways-full": ("Ways Full", {
        "index.html": STYLE + "<div style='margin-top:120px'>Ways inside</div>" + buttons(LINKS),
        "relay.json": json.dumps({"open_mode": "fullscreen"})}),
}
# A widget opens its app as a card in the drawer whatever `open_mode` says; an icon follows it.
# (surface, the tile or icon that opens it or None for the tile itself, the text that shows the surface, its links)
SURFACES = [
    ("card", "Ways tile A", "Ways inside", list(LINKS)),
    ("full screen", "icon:Ways Full", "Ways inside", list(LINKS)),
    ("rich tile", None, "Ways rich", list(LINKS)),
    ("compact tile", None, "Ways chip", ["Chip link"]),
]
OWNER = [("DHH card", "expand"), ("DHH full screen", "fullscreen")]
OWNER_NAMES = {"expand": "DHH card", "fullscreen": "DHH full"}   # short: the Apps tab cuts an icon's name

MISREAD = {"Профиль в": "иль в"}   # the text recognizer drops or changes the «ф»: «Проиль в», «Прочиль в»


class Lost(Exception):
    pass


def ipad(q):
    q.screen()
    return q.screen_w > 700 and not android(q)


def android(q):
    return getattr(q.d, "platform", "ios") == "android"


def open_apps(q, place):
    """The drawer, or the full tab (phones: the round button held › All Apps). A busy simulator may not be ready for the
    first tap after a launch: the button is pressed again when nothing came."""
    q.launch(settle=5.0)
    menu = place == "tab" and not ipad(q)
    button = {"label": ("Приложения", "Apps"), "type": "Button"} if android(q) else {"id": "relay-tabbar-accessory"}
    for _ in range(3):
        if menu:
            q.step("Hold the round Apps button: its menu")
            q.long_press(**button)
            if q.wait_for(("Все приложения", "All Apps"), timeout=5, ocr="only"):
                q.tap_text(("Все приложения", "All Apps"))
                time.sleep(2.5)
                return
        else:
            if android(q):
                button["below"] = q.screen()[0].h * 0.8
            q.tap(timeout=10, **button)
            time.sleep(2.5)
            if [e for e in q.find(("Приложения", "Apps"), exact=True, ocr="only")]:
                return
    raise Lost("Apps did not open")


def clear(q, text, exact=False):
    """`text` where a finger reaches it, not under the bars; None when it is not on screen."""
    q.screen()
    found = [e for e in q.find(text, exact=exact, ocr="only") if 90 < e.cy < q.screen_h - 60]
    return found[0] if found else None


def link_of(q, marker, label):
    """The surface's own link: the nearest one under its marker (the same links are on the tile behind a card)."""
    m = clear(q, marker)
    links = [e for e in q.find(MISREAD.get(label, label), ocr="only") if 90 < e.cy < q.screen_h - 60 and (not m or e.cy > m.cy)]
    return min(links, key=lambda e: (e.cy - m.cy) + abs(e.cx - m.cx) if m else e.cy) if links else None


def scroll_to(q, text):
    for _ in range(12):
        e = clear(q, text)
        if e:
            time.sleep(1.0)
            return clear(q, text) or e
        # a slow drag: a swipe here is a fling that passes a tile unseen
        q.drag(q.screen_w * 0.5, q.screen_h * 0.8, q.screen_w * 0.5, q.screen_h * 0.45, "the list of apps, up", duration=0.9, settle=0.8)
    raise Lost("no «%s» in Apps" % text)


def show(q, place, tile, marker):
    open_apps(q, place)
    if tile:
        e = scroll_to(q, tile)
        q.tap_xy(e.cx, e.cy, "the tile «%s»: it opens its app" % tile)
        time.sleep(3.5)
        if not clear(q, marker):
            raise Lost("one tap on «%s» did not open its app" % tile)
    else:
        scroll_to(q, marker)


def follow(q, label, how, marker):
    """One tap on `label`; the problem, or None."""
    e = link_of(q, marker, label)
    if not e:
        for _ in range(3):  # the tile's lower buttons
            q.swipe("up", distance=0.15)
            e = link_of(q, marker, label)
            if e:
                break
    if not e:
        raise Lost("no «%s»" % label)
    q.tap_xy(e.cx, e.cy, "«%s»" % label)
    time.sleep(3.0)
    if q.find(QUESTIONS, ocr="only"):
        return "asked first"
    if how == "external":
        time.sleep(3.0)
        away = not (q.find(id="relay-otter") or clear(q, marker)) if android(q) else not frontmost_is_relay(q)
        if not away:
            return "the system browser did not open"
        q.launch(settle=3.0) if android(q) else back_to_relay(q)
        return None if android(q) or clear(q, marker) else "Relay came back without the surface"
    for _ in range(3):
        if not clear(q, marker) and (q.find(SITE, ocr="only") if how == "in_app" else True):
            break
        time.sleep(2.0)
    else:
        return "the browser is not in front" + (" (it opened behind)" if q.find(id="relay-browser-address") else "")
    q.back() if android(q) else close_browser(q)
    time.sleep(2.0)
    return None if clear(q, marker) else "closing the browser did not come back"


def owner_files(mode):
    files = {}
    for name in sorted(os.listdir(OWNER_APP)):
        with open(os.path.join(OWNER_APP, name), encoding="utf-8") as f:
            files[name] = f.read()
    manifest = json.loads(files["relay.json"])
    manifest["open_mode"] = mode
    for w in manifest["widgets"]:
        w["name"] = OWNER_NAMES[mode]
    files["relay.json"] = json.dumps(manifest, ensure_ascii=False)
    return files


def run_matrix(q, owner):
    try:
        cells_of(q, owner)
    finally:
        # Their tiles would push other scenarios' tiles down the drawer.
        for slug in ["qa-owner-" + mode for _, mode in OWNER] if owner else APPS:
            q.seed("app_push", slug=slug, name=slug, files={"index.html": "<!doctype html>", "relay.json": "{}"})


def cells_of(q, owner):
    """Phones: the drawer with every link, then the full Apps tab (the round button held › All Apps) with the plain
    ones. The iPad has only the tab."""
    cells = []

    def cell(surface, label, problem):
        cells.append((surface, label, problem))
        q.log("CELL %s | %s | %s" % (surface, label, problem or "ok"))
        if problem:
            q.shot("bad-%s-%s" % (surface.replace(": ", "-").replace(" ", "-"), label.replace(" ", "-").lower()))

    if owner:
        if not os.path.isdir(OWNER_APP):
            q.fail("the owner's app is not on this machine: %s" % OWNER_APP)
        surfaces = []
        for surface, mode in OWNER:
            q.seed("app_push", slug="qa-owner-" + mode, name=OWNER_NAMES[mode], files=owner_files(mode))
            surfaces.append((surface, "icon:" + OWNER_NAMES[mode], "До 5 постов", ["Профиль в"]))
    else:
        # widgets/tile-link-tap's app asks for links by itself: before rc-4.1 its questions covered this scenario.
        q.seed("app_push", slug="qa-tile-links", name="Tile Links", files={"index.html": "<!doctype html>", "relay.json": "{}"})
        for slug, (name, files) in APPS.items():
            q.seed("app_push", slug=slug, name=name, files=files)
        surfaces = SURFACES
    q.seed("wait", seconds=4.0)
    if not android(q):
        dismiss_open_prompt(q)
    for place in ["tab"] if not android(q) and ipad(q) else ["drawer", "tab"]:
        for kind, tile, marker, labels in surfaces:
            surface = "%s: %s" % (place, kind)
            if os.environ.get("RELAY_QA_ONLY_SURFACE") and os.environ["RELAY_QA_ONLY_SURFACE"] not in surface:
                continue  # exploring one surface by hand; the regression run sets nothing
            if place == "tab" and not (not android(q) and ipad(q)):
                labels = [n for n in labels if n not in ("Script app", "Script external")]
            shown = False
            for label in labels:
                try:
                    if not shown:
                        show(q, place, tile[5:] if tile and tile.startswith("icon:") else tile, marker)
                        q.shot(surface.replace(": ", "-").replace(" ", "-"), settle=0.2)
                        if tile:
                            cell(surface, "tile opens the app", None)
                    how = LINKS[label][1] if label in LINKS else "site" if owner else "in_app"
                    problem = follow(q, label, how, marker)
                except Lost as e:
                    problem = str(e)
                cell(surface, label, problem)
                shown = problem is None and not (android(q) and label == "Script external")
    bad = [c for c in cells if c[2]]
    q.check(not bad, "every way to the browser works: %d of %d%s" % (
        len(cells) - len(bad), len(cells), "".join("; %s, %s: %s" % c for c in bad)))
