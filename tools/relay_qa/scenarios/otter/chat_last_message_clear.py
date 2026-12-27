"""OTTE-011 → OTTE-014 (rc-3): in a chat, the otter at its bottom-right default lay over the newest outgoing message
(OTTE-011); OTTE-011's fix, room under the newest message, left a ~230 pt band that read as a chat not scrolled to the
bottom (OTTE-014). The coordinator's rule: in a chat a bottom-corner otter moves to the same side's top corner, under the
navigation bar and header panels, like Telegram's PiP; the history keeps Telegram's layout (the newest message rests on
the composer, no band); leaving the chat brings the otter back; a drag in the chat wins. The person's post is typed in
Saved Messages (an empty chat: the message sits right above the composer) by real input; the chat is emptied first on
the server (SEED)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, drag_to, expect, open_chat, otter, otter_state, place, reset, to_root  # noqa: E402

META = {"id": "otter/chat-last-message-clear", "title": "In a chat the otter moves to the top; the newest message rests on the composer",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "chat", "regression", "ipad"],
        "bugs": ["OTTE-011", "OTTE-014"], "surfaces": [OTTER]}


def overlap(a, b):
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def newest(q, token):
    mine = [e for e in q.find(q.L("Your message", "Ваше сообщение")) if token in (e.value or "")]
    return mine[-1] if mine else None


def composer_top(q):
    fields = [e for e in q.find(("Message", "Сообщение")) if e.type in ("TextView", "TextField")]
    return min(e.y for e in fields) if fields else None


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    o0 = otter(q)
    q.log("chat list: otter at %.0f,%.0f (bottom right)" % (o0.x, o0.y))
    token = "otter%d" % (time.time() % 100000)
    q.seed("saved_clear")
    time.sleep(2.0)
    q.flow_begin("OTTER-F1", "a chat with the otter bottom-right: it moves to the top right")
    open_chat(q, q.L("Saved Messages", "Избранное"))   # its row on the chat list (emptied above, it sorts low)
    time.sleep(1.5)
    q.tap_text(("Message", "Сообщение"), exact=True)
    # A few lines long, as a message with its «1 ответ» footer is (pasted: AXe's long typing timed out, rc2).
    q.paste(token + " the otter must not cover the newest message, its time, its checks or its replies button at all, wherever it sits, on a phone or on an iPad, light or dark, Russian or English")
    time.sleep(1.0)
    q.tap(("Send", "Отправить"), exact=True)
    q.see(token, timeout=10)
    time.sleep(2.0)
    st = otter_state(q)
    q.log("in the chat: saved %s, shown %s, visit %s, chat top %s, insets %s" % (st.get("corner"), st.get("shownCorner"), st.get("visit"), st.get("chatTop"), st.get("chatInsets")))
    o = otter(q)
    m = newest(q, token)
    expect(q, m is not None, "the newest message is not on screen")
    chat_top = float(st.get("chatTop") or 0.0)
    q.log("otter %.0f,%.0f %.0fx%.0f; chat history top %.0f; newest message %.0f..%.0f" % (o.x, o.y, o.w, o.h, chat_top, m.y, m.y + m.h))
    # Check the person's view first. The broken build predates shownCorner, so checking the
    # debug field first stopped the replay before it measured the actual obstruction (OTTE-011).
    area = overlap(o, m)
    expect(q, area == 0.0, "the otter covers the newest message (%.0f pt²)" % area)
    expect(q, st.get("corner") == "br", "the saved corner changed in the chat (%s)" % st.get("corner"))
    expect(q, st.get("shownCorner") == "tr", "in the chat the otter is not in the top right (%s)" % st.get("shownCorner"))
    expect(q, not st.get("chatInsets"), "the chat still gets room under its newest message (%s)" % st.get("chatInsets"))
    q.shot("otter-top-in-chat")
    expect(q, o.y < q.screen_h * 0.4, "the otter is not at the top of the chat (y %.0f)" % o.y)
    expect(q, chat_top <= 0.0 or o.y >= chat_top - 1.0, "the otter covers the chat's header (its top %.0f, the history's %.0f)" % (o.y, chat_top))
    top = composer_top(q)
    if top is not None:
        gap = top - (m.y + m.h)
        q.log("newest message bottom %.0f, composer top %.0f: %.0f pt between" % (m.y + m.h, top, gap))
        expect(q, gap < 60.0, "a band under the newest message: %.0f pt to the composer (OTTE-014)" % gap)
    q.flow_begin("OTTER-F1", "leaving the chat: back to the bottom right")
    to_root(q, "chats")
    time.sleep(1.2)
    back = otter(q)
    st = otter_state(q)
    if q.screen_w > 700 and float(st.get("chatTop") or -1.0) >= 0.0:
        # iPad: the chat list's column comes back but the chat stays open beside it, under the otter: still a visit.
        q.log("iPad: the chat stays in the detail column (chat top %s), the otter stays at its top (%s)" % (st.get("chatTop"), st.get("shownCorner")))
        expect(q, st.get("shownCorner") == "tr", "iPad: with the chat still beside the list the otter left its top corner (%s)" % st.get("shownCorner"))
    else:
        expect(q, st.get("shownCorner") == "br" and back.y > q.screen_h * 0.5, "after the chat the otter is not back bottom right (%s, y %.0f)" % (st.get("shownCorner"), back.y))
    q.flow_begin("OTTER-F1", "a drag in the chat wins for the visit")
    open_chat(q, q.L("Saved Messages", "Избранное"))
    time.sleep(1.5)
    moved = drag_to(q, q.screen_w * 0.15, q.screen_h * 0.72, "drag the otter to the lower left in the chat")
    time.sleep(1.0)
    st = otter_state(q)
    q.log("after the drag: saved %s, shown %s, otter y %.0f" % (st.get("corner"), st.get("shownCorner"), moved.y))
    expect(q, st.get("shownCorner") == "bl" and st.get("visit") is False, "the person's drag did not win in the chat (%s)" % st.get("shownCorner"))
    q.flow_begin("OTTER-F1", "tucked: it stays tucked in a chat")
    place(q, "br", tucked=True)
    time.sleep(1.2)
    st = otter_state(q)
    expect(q, st.get("tucked") is True and st.get("visit") is False, "a tucked otter moved in the chat (%s)" % st)
    q.shot("tucked-in-chat")
    reset(q)
    q.seed("saved_clear")
    to_root(q, "chats")
