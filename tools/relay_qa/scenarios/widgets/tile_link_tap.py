"""rc-4.1 (the owner: «Open link?» on his «Печати» tile): a link in a bot's web tile opens on one tap, with no question;
a tile that opens links by itself on load opens nothing and asks nothing, and the app's log tells the bot why. A link
after a short fetch opens, one after the tap's 2 s does not. The phone's Apps drawer and the iPad's Apps tab are both
opened by the same round button."""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _links_common import CONFIRM, PAGE, close_browser, dismiss_open_prompt, last_link  # noqa: E402

META = {
    "id": "widgets/tile-link-tap",
    "title": "A web tile's link opens on one tap with no dialog; without a tap nothing opens",
    "spec": "docs/relay-inline-widgets.md",
    "flows": ["LINK-F4", "LINK-F5"],
    "tags": ["widgets", "hub", "apps", "regression", "ipad"],
    "run_on": {"size": ["default", "small", "large", "ipad"]},
}

SLUG = "qa-tile-links"
WIDGET = """<!doctype html><meta name=viewport content='width=device-width,initial-scale=1'>
<style>body{font:15px -apple-system;margin:10px;color:#fff;background:#222}a,button{display:block;box-sizing:border-box;
width:100%;height:34px;line-height:34px;margin-top:6px;border:0;border-radius:9px;background:#2a7;color:#fff;font:600 15px/34px
-apple-system;text-align:center;text-decoration:none}</style><div id=s>auto 0</div>
<a href='https://example.com/?tap'>Plain link</a><button id=f>Fetch first</button><button id=l>Much later</button><script>
var n = 0; function tried() { n++; s.textContent = 'auto ' + n + ' tried'; }
setTimeout(function () { location.href = 'https://example.com/?auto1'; tried(); }, 400);
setTimeout(function () { relay.openLink('https://example.com/?auto2'); tried(); }, 900);
setTimeout(function () { window.open('https://example.com/?auto3'); tried(); }, 1400);
setTimeout(function () { relay.openLink('https://example.com/?timer'); tried(); }, 9000);
f.onclick = function () { setTimeout(function () { relay.openLink('https://example.com/?fetched'); }, 800); };
l.onclick = function () { s.textContent = 'later'; setTimeout(function () { relay.openLink('https://example.com/?late');
  s.textContent = 'late tried'; }, 3000); };
relay.widget.ready();
</script>"""
MANIFEST = json.dumps({"widgets": [{"id": "links", "name": "Tile links", "entry": "widget.html", "sizes": ["m"],
                                    "default": "m", "interactive": True}]})


def nothing_opened(q, before, why):
    q.check(not q.find(CONFIRM + ("Open link", "Открыть ссылку"), ocr="only"), "%s: no question" % why)
    q.check(not q.find(id="relay-browser-address") and last_link(q) == before, "%s: nothing opened" % why)


def show_tile(q):
    q.tap(id="relay-tabbar-accessory")
    for _ in range(6):
        if [e for e in q.find("Much later", ocr="only") if e.cy < q.screen_h - 90]:
            break
        q.swipe("up", distance=0.3)
        time.sleep(1.0)
    q.see("Much later", ocr="only", timeout=20)


def tap_opens(q, label, url):
    q.tap_text(label, exact=True, timeout=10)
    q.check(not q.find(CONFIRM + ("Open link", "Открыть ссылку"), ocr="only"), "«%s»: no question" % label)
    q.see(id="relay-browser-address", timeout=8)
    q.see(PAGE, ocr="only", timeout=20)
    link = last_link(q)
    q.check(link.get("url") == url and link.get("opened") == "in_app", "one tap opened %s: %s" % (url, link))


def run(q):
    app = q.seed("app_push", slug=SLUG, name="Tile Links",
                 files={"index.html": "<!doctype html><h1>Tile Links</h1>", "relay.json": MANIFEST,
                        "widget.html": WIDGET})["app"]
    q.seed("wait", seconds=3.0)
    dismiss_open_prompt(q)
    q.launch(settle=5.0)
    q.flow_begin("LINK-F4", "one tap on the tile's link: Relay's browser, no question")
    show_tile(q)
    tap_opens(q, "Plain link", "https://example.com/?tap")
    q.shot("tile-link-opened")
    close_browser(q)
    q.launch(settle=5.0)
    show_tile(q)
    tap_opens(q, "Fetch first", "https://example.com/?fetched")
    close_browser(q)

    q.launch(settle=5.0)
    before = last_link(q)
    q.flow_begin("LINK-F5", "a tile that opens links on load, with no tap: nothing opens")
    show_tile(q)
    q.see("auto 4 tried", ocr="only", timeout=25)
    time.sleep(1.5)
    nothing_opened(q, before, "on load")
    q.shot("tile-on-load")
    q.step("«Much later» calls openLink 3 s after the tap")
    q.tap_text("Much later", exact=True)
    q.see("late tried", ocr="only", timeout=10)
    time.sleep(1.0)
    nothing_opened(q, before, "3 s after the tap")
    out = q.seed("ui", action="app_log", args={"app": app, "last": 20}, timeout=60)
    codes = [e.get("code") for e in (out.get("result") or {}).get("entries", []) if e.get("kind") == "link"]
    q.seed("app_push", slug=SLUG, name="Tile Links", files={"index.html": "<!doctype html>", "relay.json": "{}"})   # the tile goes
    q.check("no_tap" in codes and "late_tap" in codes, "the app's log tells the bot why: %s" % codes)
