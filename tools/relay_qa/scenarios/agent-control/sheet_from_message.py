"""AC-ANY-F7: long-press a message in Town Square → «Спросить …» → the agent's sheet opens with that message as
context → send → the post's context has the message's post id and a text excerpt."""
import json
import os
import sys
import time
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import (close_bar_if_any, close_sheet, expect, mine_since, now_ms, screen, scroll_to_text,  # noqa: E402
                        send_text, to_root)

META = {
    "id": "agent-control/sheet-from-message",
    "title": "Ask the agent about a message from its context menu",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-ANY-F7"],
    "tags": ["agent-control", "sheet", "ipad"],
    "surfaces": ["relay-agent-sheet"],
}


def run(q):
    tag = str(uuid.uuid4().int % 9000 + 1000)
    text = "Бюджет квартала %s согласован" % tag
    post = q.seed("person_post", message=text)
    to_root(q, "chats")
    close_bar_if_any(q)
    town = q.seed("channel_id", team="engineering", channel_name="town-square")["id"]
    # The engineering team's Town Square row: the one whose preview is the post just written (rows only, not the
    # folder filters; at AX-XL the list may have scrolled the row half under the header: tap its lower part). Each
    # tap is checked by the channel it opens.
    def town_rows():
        cells = [e for e in q.find("Town Square") if e.type == "GenericElement" and e.h >= 50
                 and not (q.screen_w >= 700 and e.x >= 300)]   # iPad: the list's column (a hidden folder page lies right)
        return sorted([e for e in cells if text in (e.value or "")], key=lambda e: e.cy) + \
            sorted([e for e in cells if text not in (e.value or "") and e.cy > 110], key=lambda e: e.cy)

    def settled_row():
        # The list may still be moving after the launch (AX-XL: the header grew and the rows slid down 116 pt between
        # two reads): the row once its place holds for a moment.
        last = None
        for _ in range(8):
            rows = town_rows()
            row = rows[0] if rows else None
            if row is not None and last is not None and abs(row.y - last.y) < 2:
                return row
            last = row
            time.sleep(0.7)
        return last

    for attempt in range(2):
        row = settled_row()
        expect(q, row is not None, "no Town Square row on the chat list")
        q.tap_xy(row.cx, max(row.cy, row.y + row.h * 0.75), "the Town Square row with the newest post")
        time.sleep(2.0)
        if screen(q).get("channel") == town:
            break
        q.log("not engineering's Town Square (attempt %d): %s" % (attempt + 1, screen(q)))
        if screen(q).get("kind") != "chats":
            q.back()
            time.sleep(1.0)
    expect(q, screen(q).get("channel") == town, "not in engineering's Town Square")
    q.flow_begin("AC-ANY-F7", "long-press the message, «Спросить …»")
    msg = scroll_to_text(q, text)
    q.d.op("tap", x=msg.cx, y=msg.cy, hold=1.0)
    q.real_inputs += 1
    q.log("LONG-PRESS %r" % msg)
    time.sleep(1.2)
    q.shot("context-menu")
    # The spec's identifier relay-agent-entry-message is not on the item (Telegram's context menu): its label.
    q.tap(q.L("Ask Agent Browser", "Спросить Agent Browser"), exact=True, type="Button")
    # The context toast lives ~5 s: one screen read holds both its title and the quoted message.
    ctx, deadline = [], time.time() + 8
    while time.time() < deadline:
        texts = [t.label for t in q.d.texts()]
        if any(q.L("Context", "Контекст") in t for t in texts):
            ctx = texts
            q.shot("sheet-with-message")
            break
        time.sleep(0.3)
    q.log("context toast: %s" % [t for t in ctx if q.L("Context", "Контекст") in t or "Бюджет" in t or "Сообщение" in t])
    expect(q, any("Бюджет квартала" in t for t in ctx), "the sheet does not show the message as its context")
    q.see(id="relay-agent-sheet", timeout=6)
    t0 = now_ms()
    ask = "что тут решили?"
    send_text(q, ask)
    posts = [p for p in mine_since(q, t0 - 3000) if ask in (p.get("message") or "")]
    expect(q, bool(posts), "the question did not reach the server")
    props = posts[0].get("props") or {}
    rc = props.get("relay_context") or {}
    if isinstance(rc, str):
        rc = json.loads(rc)
    blob = json.dumps({"relay_context": rc, "relay_screen": props.get("relay_screen"),
                       "relay_quote": props.get("relay_quote")}, ensure_ascii=False)
    q.log("context props: %s" % blob[:500])
    close_sheet(q)
    expect(q, post["id"] in blob, "the post's context lacks the message's post id")
    expect(q, "Бюджет квартала" in blob, "the post's context lacks a text excerpt of the message")
