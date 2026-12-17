"""OTTER-F10: an agent task works → `thinking` (violet rim, faster sips, the brain glows) → it needs the person →
`needsYou` (orange rim, «!», bounce) → it finishes → `done` (jump, ✓) → `idle`. The task is the debug remote's demo
task (SETUP), the same model the status strip reads; the person looks."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _otter_common import tab, OTTER, expect, otter, reset, to_root, wait_mood  # noqa: E402

META = {"id": "otter/moods-task", "title": "The otter follows the agent's task: thinking, needs you, done, idle",
        "spec": "docs/relay-otter.md", "flows": ["OTTER-F10"], "tags": ["otter"], "surfaces": [OTTER]}


def demo(q, state):
    q.setup("agent-browser", do="island-demo", state=state)
    time.sleep(0.6)


def run(q):
    reset(q)
    demo(q, "off")
    to_root(q, "chats")
    # The person looks at the chat list (a real tap on its tab: they are there, nothing else is touched).
    tab(q, "Chats", "Чаты")
    expect(q, wait_mood(q, "idle"), "the otter is not idle with no agent work")
    q.flow_begin("OTTER-F10", "working → needs you → done → idle")
    demo(q, "working")
    expect(q, wait_mood(q, "thinking"), "the otter is not thinking while the agent works")
    q.shot("thinking")
    demo(q, "needs")
    expect(q, wait_mood(q, "needsYou"), "the otter does not say it needs the person")
    expect(q, "badge" in (otter(q).value or ""), "no «!» badge while the agent needs the person")
    q.shot("needs-you")
    demo(q, "done")
    expect(q, wait_mood(q, "done", timeout=4), "no happy «done» when the task finished")
    q.shot("done")
    expect(q, wait_mood(q, "idle", timeout=8), "the otter did not settle back to idle")
    otter(q)
    demo(q, "off")
