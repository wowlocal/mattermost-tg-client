"""rc-4, the owner: «когда мы зашли в виталика нет смысла показывать floating кнопку». Inside a chat with an agent bot
(its DM, or a thread or topic of it) the chat already shows what the agent does: the otter is hidden there (a fade, no
move to the top corner), and comes back where it was the moment the person leaves. An ordinary chat keeps the visit to
the top corner (OTTE-014).

Flow: the chat list with the otter bottom right → open the agent's chat → no otter → back to the chat list → the otter
is back at the same place → open an ordinary chat (Saved Messages) → the otter in the top right. iPad: the agent's chat
stays in the detail column after «back», so the otter stays hidden until another chat replaces it there.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import BOT, H, OTTER, expect, open_chat, otter, otter_state, reset, to_root  # noqa: E402

META = {"id": "otter/hidden-in-agent-chat", "title": "No otter inside an agent's chat; back on leaving; ordinary chats keep the top-corner visit",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F1", "OTTER-F15"], "tags": ["otter", "chat", "regression", "ipad"],
        "bugs": [], "surfaces": [OTTER]}


def run(q):
    reset(q)
    to_root(q, "chats")
    H(q)
    before = otter(q)
    q.log("chat list: otter at %.0f,%.0f" % (before.x, before.y))
    q.flow_begin("OTTER-F1", "the agent's chat: no otter")
    open_chat(q, BOT)
    time.sleep(1.2)
    q.not_see(id=OTTER, timeout=3)
    st = otter_state(q)
    q.log("in the agent's chat: hidden %r, shown corner %s" % (st.get("hidden"), st.get("shownCorner")))
    expect(q, st.get("hidden") == "agent-chat", "the otter is not hidden for the agent's chat (%r)" % st.get("hidden"))
    expect(q, st.get("shownCorner") == st.get("corner"), "hidden in the agent's chat the otter still moved to %s" % st.get("shownCorner"))
    q.shot("agent-chat-no-otter")
    ipad = q.screen_w > 700
    if not ipad:
        q.flow_begin("OTTER-F1", "leaving the agent's chat: the otter is back where it was")
        to_root(q, "chats")
        time.sleep(1.2)
        back = otter(q)
        q.log("back on the chat list: otter at %.0f,%.0f" % (back.x, back.y))
        expect(q, abs(back.x - before.x) < 4 and abs(back.y - before.y) < 4,
               "the otter came back elsewhere (%.0f,%.0f, was %.0f,%.0f)" % (back.x, back.y, before.x, before.y))
        q.shot("chat-list-otter-back")
    q.flow_begin("OTTER-F1", "an ordinary chat: the otter visits the top corner")
    if not ipad:
        to_root(q, "chats")
    open_chat(q, q.L("Saved Messages", "Избранное"))
    time.sleep(1.5)
    o = otter(q)
    st = otter_state(q)
    q.log("in Saved Messages: otter at %.0f,%.0f, shown corner %s" % (o.x, o.y, st.get("shownCorner")))
    expect(q, st.get("shownCorner") == "tr" and o.y < q.screen_h * 0.4, "in an ordinary chat the otter is not in the top right (%s, y %.0f)" % (st.get("shownCorner"), o.y))
    q.shot("ordinary-chat-otter-top")
    to_root(q, "chats")
    reset(q)
