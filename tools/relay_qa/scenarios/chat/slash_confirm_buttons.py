"""Bot commands: a tap on /new in the «/» list sends it; Hermes' confirmation gets buttons; Cancel answers it.

QA chat bugs 3 and 4 (~/relay-builds/qa/chat-agent-bugs.md): the confirmation was text-only ("reply `/approve`,
`/always`, or `/cancel`") and a tap on a command only inserted it. Never tap «Always Approve» here: Hermes would write
`approvals.destructive_slash_confirm: false` into the bot's config.yaml.

The real dev bot (Hermes profile relaybrowser) answers only the people on its allow-list (carol, bob, dave): on a lane
whose person is not one of them /new goes unanswered and the run proved nothing (rc-2/rc-3: red on every such lane,
quarantined as «lane limit»). It runs only where the device's person is on the list (run_on person).
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _chat_common import focus_composer, open_bot_dm  # noqa: E402

META = {
    "id": "chat/slash-confirm-buttons",
    "title": "/new from the command list → Approve Once / Always Approve / Cancel → Cancel",
    "spec": "docs/relay-post-actions.md",
    "flows": ["CHAT-CMD-1"],
    "tags": ["chat", "regression", "real-bot"],
    "bugs": ["CHAT-005", "CHAT-006"],
    "run_on": {"person": ["carol", "bob", "dave"]},   # the dev bot's Hermes allow-list
}


def run(q):
    q.flow_begin("CHAT-CMD-1", "/new from the list, then Cancel")
    open_bot_dm(q)
    focus_composer(q)
    q.type("/")
    q.see("/new", timeout=6)
    q.shot("command-list")
    q.step("Tap the /new row (not the arrow): Telegram sends a bot command at once")
    rows = q.find(id="relay-command-new") or q.find("new, /new")
    q.check(bool(rows), "the /new row is in the list")
    q.tap_xy(rows[0].cx - 60, rows[0].cy, "the /new row (left of its insert arrow)")
    q.tapped_ids.add("relay-command-new")
    q.see(("Approve Once", "Одобрить один раз"), timeout=40)
    q.see(("Cancel", "Отмена"), exact=True)
    q.shot("confirm-buttons")
    # The newest prompt's Cancel (an earlier, unanswered /new in the history has its own, now «No longer pending»)
    cancels = q.find(("Cancel", "Отмена"), exact=True)
    q.check(bool(cancels), "the new prompt has Cancel")
    q.tap_xy(cancels[-1].cx, cancels[-1].cy, "the newest prompt's Cancel (the label repeats on older prompts)")
    q.see(("Sent: Cancel", "Отправлено: Отмена"), timeout=10)
    q.see(("/new cancelled", "/new отмен"), timeout=40)
    q.shot("cancelled")
