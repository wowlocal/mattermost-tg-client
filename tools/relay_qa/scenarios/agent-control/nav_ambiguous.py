"""AC-NAV-F9: `to: thread, query` matching two threads → nothing moves; `ambiguous` with both candidates."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _qa_common import BOT, close_bar_if_any, expect, hold, screen, to_root, ui  # noqa: E402

META = {
    "id": "agent-control/nav-ambiguous",
    "title": "Two threads match: ambiguous, nothing moves",
    "spec": "docs/relay-agent-control.md",
    "flows": ["AC-NAV-F9"],
    "tags": ["agent-control", "navigation"],
}


def run(q):
    a = q.seed("person_post", message="Квазиплан релиза: этапы")["id"]
    b = q.seed("person_post", message="Квазиплан выкладки: чек-лист")["id"]
    hold(q, False)
    to_root(q, "chats")
    close_bar_if_any(q)
    q.tap(BOT)
    time.sleep(1.8)
    dm = screen(q)
    q.shot("dm-before")
    q.flow_begin("AC-NAV-F9", "the agent asks for «квазиплан»: two threads match")
    out = ui(q, "ui_navigate", route={"to": "thread", "query": "квазиплан"})
    ids = [c.get("post") or c.get("id") for c in out.get("candidates") or []]
    q.log("candidates: %s" % [(c.get("title"), c.get("post") or c.get("id")) for c in out.get("candidates") or []])
    expect(q, out.get("error") == "ambiguous" or out.get("outcome") == "ambiguous", "not ambiguous: %s" % out)
    expect(q, a in ids and b in ids, "the two matching threads are not both candidates: %s" % ids)
    time.sleep(1.0)
    now = screen(q)
    expect(q, now.get("channel") == dm.get("channel") and now.get("kind") == dm.get("kind"), "the screen moved: %s" % now)
    q.not_see(id="relay-agent-nav-banner", timeout=2)
    q.shot("nothing-moved")
