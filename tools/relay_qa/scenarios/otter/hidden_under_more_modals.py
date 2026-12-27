"""OTTER-F12, the rest of the flow (QA, black box): besides the chat row's menu (otter/hidden-under-modals), a message's
long-press menu, the attach menu, the media viewer and an action sheet («Вы точно хотите покинуть …?») each hide the
otter while they are up; it comes back after each. Saved Messages (SETUP open-saved) gets one photo from the attach
menu if it has none, so the viewer has something to open."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, open_chat, otter, reset, to_root  # noqa: E402

META = {"id": "otter/hidden-under-more-modals", "title": "The otter steps away for message menus, the attach menu, the "
        "media viewer and action sheets", "spec": "docs/relay-otter.md", "flows": ["OTTER-F12"], "tags": ["otter"],
        "surfaces": [OTTER], "run_on": {"size": ["large", "small", "default"]}}


def hidden_then_back(q, what):
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=2)
    q.shot("under-%s" % what)


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    q.flow_begin("OTTER-F12", "message menu, attach menu, media viewer, action sheet")
    open_chat(q, "Off-Topic")
    otter(q)
    time.sleep(1.0)
    q.screen()
    # A message's line, not a date header («7 декабря»: a hold on it opens no menu; without OTTE-011's room the middle
    # of the chat can be a header, final run).
    month = ("января", "февраля", "марта", "апреля", "мая", "июня", "июля", "августа", "сентября", "октября", "ноября",
             "декабря", "January", "February", "March", "April", "May", "June", "July", "August", "September", "October",
             "November", "December", "Сегодня", "Вчера", "Today", "Yesterday")
    lines = [t for t in q.d.texts() if q.screen_h * 0.3 < t.cy < q.screen_h * 0.7 and len(t.label) > 8 and t.x < q.screen_w * 0.6
             and not (len(t.label) < 20 and any(m in t.label for m in month))]
    expect(q, bool(lines), "no message text in the middle of the chat")
    msg = lines[-1]
    q.log("long-pressing the message line %r" % msg.label)
    q.d.op("tap", x=msg.cx, y=msg.cy, hold=1.0)
    q.real_inputs += 1
    hidden_then_back(q, "message-menu")
    q.tap_xy(q.screen_w * 0.85, 120, "outside the message menu")
    time.sleep(1.2)
    otter(q)
    to_root(q, "chats")
    q.setup("open-saved")
    time.sleep(2.0)
    o = otter(q)
    photos = q.find(q.L("Your photo", "Ваша фотография"))
    q.tap(q.L("Send Media", "Отправить медиа"))
    hidden_then_back(q, "attach-menu")
    if not photos:
        tiles = [e for e in q.find(type="Image") if (e.label or "").startswith("Photo")]
        expect(q, bool(tiles), "no photo in the attach menu's gallery")
        t = tiles[0]
        q.tap_xy(t.x + t.w - 14, t.y + 14, "the first photo's selection circle")
        time.sleep(1.0)
        q.tap(q.L("Send", "Отправить"), type="RadioButton")
        time.sleep(4.0)
    else:
        q.swipe("down", at=(0.5, 0.55), distance=0.4)
        time.sleep(1.2)
    otter(q)
    photo = q.see(q.L("Your photo", "Ваша фотография"), timeout=8)
    q.tap_xy(photo.x + 40, photo.cy, "the photo (left of the otter)")
    hidden_then_back(q, "media-viewer")
    q.swipe("down", distance=0.4)
    time.sleep(1.5)
    otter(q)
    to_root(q, "chats")
    time.sleep(1.0)
    # Where it rests on the chat list (in a chat a bottom-corner otter sits at the top: OTTE-014).
    o = otter(q)
    row = q.see("Off-Topic", ocr="only", timeout=6)
    q.long_press("Off-Topic", hold=1.0, ocr="only")
    time.sleep(1.0)
    q.tap_text(q.L("Delete", "Удалить"), exact=True)
    hidden_then_back(q, "action-sheet")
    q.tap_text(q.L("Cancel", "Отмена"), exact=True)
    time.sleep(1.5)
    back = otter(q)
    expect(q, abs(back.y - o.y) <= 120, "the otter came back elsewhere")
    q.see("Off-Topic", ocr="only", timeout=4)
    q.log("row %r still there" % row.label)
