"""A bot's snapshot of an app never changes what the person's app stored, and `app_log … live` tells what the person's
tile shows (docs/relay-agent-browser.md «Debugging an app's data refresh», rc-4).

The test app counts its openings in localStorage and, when it is opened at /#wipe, clears and overwrites everything in
every way a page can (setItem, a property, removeItem, clear). The person opens it (1), the bot takes snapshots of `/`
and `/#wipe`, the person opens it again: 2, with the person's own mark still there. The widget prints the same storage,
and the live view reports that text for the tile on the Apps tab or says a picture is shown."""
import json
import re
import time

META = {
    "id": "apps/snapshot-keeps-storage",
    "title": "A bot's app snapshot leaves the person's stored data alone; the live view tells the tile's text",
    "spec": "docs/relay-agent-browser.md",
    "flows": [],
    "tags": ["hub", "apps"],
    "surfaces": ["relay-tabbar-accessory"],
    "run_on": {"size": ["default", "small", "large"]},
}

SLUG = "qa-snapshot-store"
NAME = "Snapshot Store"
HEAD = ('<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">'
        '<style>body{font:600 24px -apple-system;padding:24px;background:#fff;color:#000}button{font-size:28px;padding:12px 24px}'
        '</style></head><body>')
INDEX = HEAD + """<p id="o"></p><p id="m"></p><button id="b">Mark mine</button><script>
var s = localStorage;
if (location.hash === '#wipe') {
  s.setItem('mark', 'BOT'); s.mark = 'BOT'; s.removeItem('opened'); s.clear(); s.setItem('opened', '900'); s.mark = 'BOT';
}
s.setItem('opened', String((Number(s.getItem('opened')) || 0) + 1));
function show() { o.textContent = 'Opened ' + s.getItem('opened'); m.textContent = 'Mark ' + (s.getItem('mark') || 'none'); }
b.onclick = function () { s.setItem('mark', 'PERSON'); show(); }; show();
</script></body></html>"""
WIDGET = HEAD + """<p id="w"></p><script>
function show() { w.textContent = 'Tile ' + (localStorage.getItem('opened') || '0') + ' ' + (localStorage.getItem('mark') || 'none'); }
relay.widget.onRefresh(show); show(); relay.widget.ready();
</script></body></html>"""
MANIFEST = json.dumps({"widgets": [{"id": "w", "name": "Store", "entry": "widget.html", "sizes": ["s"], "default": "s",
                                    "open": "/"}]})


def open_app(q):
    """The Apps drawer › search › the app's icon; returns the texts of its card."""
    q.launch(settle=5.0)
    q.tap(id="relay-tabbar-accessory")
    q.see(("Apps", "Приложения"), ocr="only")
    q.swipe("up", distance=0.35)
    time.sleep(1.0)
    # The drawer offers search only with many apps (carol's 24); with a few the icon is on screen.
    if not q.find(NAME, ocr="only"):
        q.tap_text(("Search", "Поиск среди"))
        q.type("Snapshot")
        time.sleep(1.5)
    q.tap_text(NAME, below=100)
    q.see("Opened", ocr="only", timeout=10)
    time.sleep(1.0)


def opened(q):
    q.see("Opened", ocr="only", timeout=5)
    found = [re.search(r"Opened (\d+)", t.label) for t in q.d.texts()]
    return next((int(m.group(1)) for m in found if m), None)


def snapshot(q, app, path):
    out = q.seed("ui", action="app_snapshot", args={"app": app, "theme": "light", "path": path}, timeout=60)
    result = out.get("result") or {}
    q.check(out.get("state") == "done" and bool(result) and not out.get("error"),
            "the snapshot of %s did not run on the phone: %s" % (path, json.dumps(out)[:200]))
    text = json.dumps({k: v for k, v in result.items() if "image" not in k and "base64" not in k}, ensure_ascii=False)
    q.log("snapshot %s: %s" % (path, text[:300]))
    return text


def run(q):
    app = q.seed("app_push", slug=SLUG, name=NAME,
                 files={"index.html": INDEX, "widget.html": WIDGET, "relay.json": MANIFEST})["app"]
    q.seed("wait", seconds=3.0)
    open_app(q)
    q.tap_text("Mark mine")
    q.see("Mark PERSON", ocr="only", timeout=4)
    first = opened(q)
    q.shot("person-first")
    q.step("The bot looks at the app: twice as it is, once at a page that wipes and rewrites its storage")
    seen = snapshot(q, app, "/")
    q.check("Opened %d" % (first + 1) in seen and "PERSON" in seen,
            "the snapshot does not read the app's real storage (reads fall through): %s" % seen[:200])
    wiped = snapshot(q, app, "/#wipe")
    q.check("901" in wiped, "the wiping page did not see its own writes: %s" % wiped[:200])
    snapshot(q, app, "/")
    open_app(q)
    q.shot("person-second")
    second = opened(q)
    q.see("Mark PERSON", ocr="only", timeout=3)
    q.check(second == first + 1, "the app counted %s openings, the person made %d: a snapshot wrote into it"
            % (second, first + 1))
