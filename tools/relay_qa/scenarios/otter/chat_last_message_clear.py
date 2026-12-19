"""OTTE-011 (rc-3 full QA): in a chat the otter at its bottom-right default lay over the newest outgoing message — its
«1 ответ», time and checks. While the otter sits in a bottom corner over a chat's column the chat's history ends above
it (the newest message rests above the otter, as above the composer); tucked, the room goes again. The person's post
is typed in Saved Messages (an empty chat: the message sits right above the composer, where QA saw it) by real input;
the chat is emptied first on the server (SEED)."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import H, OTTER, expect, open_chat, otter, otter_state, place, reset, to_root  # noqa: E402

META = {"id": "otter/chat-last-message-clear", "title": "The newest message in a chat rests above the otter",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1"], "tags": ["otter", "chat", "regression"],
        "bugs": ["OTTE-011"], "surfaces": [OTTER]}


def overlap(a, b):
    w = min(a.x + a.w, b.x + b.w) - max(a.x, b.x)
    h = min(a.y + a.h, b.y + b.h) - max(a.y, b.y)
    return max(0.0, w) * max(0.0, h)


def newest(q, token):
    mine = [e for e in q.find(q.L("Your message", "Ваше сообщение")) if token in (e.value or "")]
    return mine[-1] if mine else None


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    token = "otter%d" % (time.time() % 100000)
    q.seed("saved_clear")
    time.sleep(2.0)
    q.flow_begin("OTTER-F1", "a chat with the otter bottom-right: the newest message above it")
    open_chat(q, q.L("Saved Messages", "Избранное"))   # its row on the chat list (emptied above, it sorts low)
    time.sleep(1.5)
    q.tap_text(("Message", "Сообщение"), exact=True)
    # A few lines long, as a message with its «1 ответ» footer is: its right end reaches up past the otter's top.
    # Pasted (AXe's long typing left the simulator's automation session timing out on the next read, rc2).
    q.paste(token + " the otter must not cover the newest message, its time, its checks or its replies button at all, wherever it sits, on a phone or on an iPad, light or dark, Russian or English")
    time.sleep(1.5)
    st = otter_state(q)
    q.log("typed: the window's room in chats %s, %s relayouts so far" % (st.get("chatInsets"), st.get("insetUpdates")))
    q.tap(("Send", "Отправить"), exact=True)
    q.see(token, timeout=10)
    time.sleep(2.0)
    o = otter(q)
    m = newest(q, token)
    expect(q, m is not None, "the newest message is not on screen")
    shared = overlap(o, m)
    q.log("otter %.0f,%.0f %.0fx%.0f, newest message %.0f,%.0f %.0fx%.0f: %.0f pt² shared" % (o.x, o.y, o.w, o.h, m.x, m.y, m.w, m.h, shared))
    q.shot("newest-above-otter")
    expect(q, shared == 0.0, "the otter covers the newest message (%.0f pt²; its bottom %.0f, the otter's top %.0f)" % (shared, m.y + m.h, o.y))
    q.flow_begin("OTTER-F1", "tucked: the room goes")
    place(q, "br", tucked=True)
    time.sleep(1.2)
    lower = newest(q, token)
    expect(q, lower is not None and lower.y > m.y + 40, "the history did not come back down with the otter tucked (%s → %s)"
           % (m.y, lower.y if lower else None))
    q.shot("tucked-history-down")
    reset(q)
    time.sleep(1.2)
    again = newest(q, token)
    expect(q, again is not None and abs(again.y - m.y) <= 4, "untucked, the newest message is not above the otter again (%s, was %s)"
           % (again.y if again else None, m.y))
    q.seed("saved_clear")
    to_root(q, "chats")
