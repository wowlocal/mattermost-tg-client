"""Regression BROW-067: in «Все» beside «Из ваших чатов» a row's subtitle never leaves the age's unit alone on a line
(«…«Town Square» · 4» / «мин»): the number and its unit stay together.

The person posts one message with links to sites of every length from 1 to 24 letters more, so some row's subtitle
reaches the end of its line right at the age, whatever the row's width; a minute later the ages read «1 мин».
Post-conditions: every age is read whole («1 мин»), no line is a unit alone."""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser  # noqa: E402

META = {
    "id": "browser/chat-links-age-one-line",
    "title": "«Из ваших чатов» › «Все»: the age's number and unit stay on one line",
    "spec": "docs/relay-qa-checklist.md",
    "flows": ["START-ALL"],
    "tags": ["browser", "regression"],
    "bugs": ["BROW-067"],
    "surfaces": ["relay-start-chats-all", "relay-start-chats-list"],
}

UNITS = ("мин", "ч", "дн", "нед", "min", "h", "d", "wk")
AGE = re.compile(r"\d+\s?(мин|min)\b")


def run(q):
    q.step("The person sends a message with links to sites of many lengths in Town Square (server side)")
    links = ["https://%s.example.org/" % ("q" * n) for n in range(1, 25)]
    posted = q.seed("person_post", message="QA BROW-067 " + " ".join(links))
    try:
        q.seed("wait", seconds=70.0)   # «сейчас» under a minute; the age then reads «1 мин»
        q.flow_begin("START-ALL", "start page → «Все»")
        open_browser(q)
        q.see(id="relay-start-chats-all", timeout=10)
        q.tap(id="relay-start-chats-all")
        q.see(id="relay-start-chats-list", timeout=6)
        time.sleep(1.0)
        ages, alone = 0, []
        for page in range(6):
            texts = [t for t in q.d.texts() if t.cy > 100]
            for t in texts:
                label = re.sub(r"\s+", " ", t.label.replace(" ", " ")).strip()
                if label.lower() in UNITS or label.lower().rstrip(".") in UNITS:
                    alone.append(label)
                if AGE.search(label):
                    ages += 1
            if page == 0:
                q.shot("chat-links-all")
            if alone:
                q.shot("unit-alone")
                break
            q.swipe("up", distance=0.5, settle=1.2)
        q.log("rows with a whole age read: %d; a unit alone on a line: %s" % (ages, alone or "none"))
        q.check(not alone, "no subtitle line is a unit alone (%s)" % ", ".join(alone))
        q.check(ages >= 3, "the ages read whole («1 мин»): %d rows" % ages)
        # «Готово» is not in the tree; at the largest text sizes OCR misses it over the rows scrolled under the
        # header: then the button at the right end of the sheet's title row.
        if q.wait_for(("Done", "Готово"), ocr="only", exact=True, timeout=3):
            q.tap_text(("Done", "Готово"), exact=True)
        else:
            heading = [e for e in q.find(type="Heading") if e.cy < 200]
            q.check(bool(heading), "the sheet's title is on screen")
            q.tap_xy(q.screen_w - 50, heading[0].cy, "«Готово» at the right of the sheet's title (not in the tree, "
                     "OCR missed it over the scrolled rows)")
        q.not_see(id="relay-start-chats-list", timeout=4)
    finally:
        try:
            q.seed("person_delete", post_id=posted["id"])
        except Exception:  # noqa: BLE001 - the original failure is what matters
            pass
