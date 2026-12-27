"""Android, OTTER-F1 (always there): after login the otter is in the top-right corner below the action bar on the chat
list, and stays on a chat, Settings and Settings › Chat Settings: one otter, never over the composer or the tabs."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _android_otter import (CHATS_TAB, OTTER, SETTINGS_TAB, chat_list, composer, corner_of, drag_to, ensure_on,  # noqa: E402
                            expect, frame_hits, open_town_square, otter, place_top_right, screen, screen_size, tab,
                            tab_bar)

META = {
    "id": "android/otter-always-there",
    "title": "Android: the floating otter is on every screen, top right, never over the composer or the tabs",
    "spec": "docs/relay-otter.md",
    "flows": ["OTTER-F1", "OTTER-F2"],
    "tags": ["android", "otter", "smoke-android", "regression"],
    "bugs": ["OTTE-001", "OTTE-015"],
    "platforms": ["android"],
}


def check_here(q, what):
    o = otter(q, timeout=6)
    expect(q, o is not None, "no otter on %s" % what)
    q.expect_count(id=OTTER, n=1)
    c = composer(q)
    if c is not None:
        expect(q, not frame_hits(o, c), "the otter covers the composer on %s: %r vs %r" % (what, o, c))
    t = tab_bar(q)
    if t is not None:
        expect(q, o.y + o.h <= t.y + 1, "the otter covers the tabs on %s: %r vs %r" % (what, o, t))
    return o


def run(q):
    chat_list(q)
    ensure_on(q)
    place_top_right(q)
    q.flow_begin("OTTER-F1", "the otter on the chat list, a chat, Settings and Chat Settings")
    o = check_here(q, "the chat list")
    expect(q, corner_of(q, o) == "tr", "the otter is not top right: %r" % o)
    expect(q, o.y >= 56, "the otter is over the action bar: %r" % o)
    q.shot("chat-list")
    open_town_square(q)
    check_here(q, "a chat")
    q.shot("chat")
    q.key("back")
    time.sleep(1.0)
    tab(q, SETTINGS_TAB)
    time.sleep(1.5)
    check_here(q, "Settings")
    q.shot("settings")
    q.tap(("Chat Settings", "Настройки чатов"), exact=True)
    time.sleep(1.5)
    check_here(q, "Chat Settings")
    q.see(("Color Theme", "Цветовая тема"), timeout=4)
    q.shot("chat-settings")
    q.key("back")
    time.sleep(0.8)
    tab(q, CHATS_TAB)
    time.sleep(1.0)
    chat_list(q)
    check_here(q, "the chat list again")
    q.step("Bottom right (rc-3's default corner): above Telegram's «New Message» pencil, never on it")
    w, h = screen_size(q)
    drag_to(q, otter(q), w - 60, h - 220)
    o = otter(q, timeout=4)
    expect(q, o is not None and corner_of(q, o) == "br", "the otter did not go bottom right: %r" % o)
    fab = q.find(("New Message", "Новое сообщение"))
    expect(q, bool(fab), "no «New Message» button on the chat list")
    expect(q, not frame_hits(o, fab[0]), "the otter covers «New Message»: %r vs %r" % (o, fab[0]))
    q.shot("bottom-right-above-pencil")
    q.step("A chat with the otter bottom right: it goes to the top right under the header, clear of the composer (OTTE-015)")
    open_town_square(q)
    time.sleep(1.0)
    o = otter(q, timeout=4)
    c = composer(q)
    expect(q, o is not None and corner_of(q, o) == "tr", "in the chat the bottom-right otter is not top right: %r" % o)
    if c is not None:
        expect(q, not frame_hits(o, c), "the otter covers the composer in the chat: %r vs %r" % (o, c))
    q.shot("chat-top-right")
    q.key("back")
    time.sleep(1.5)
    chat_list(q)
    o = otter(q, timeout=4)
    expect(q, o is not None and corner_of(q, o) == "br", "after the chat the otter is not back bottom right: %r" % o)
    place_top_right(q)
