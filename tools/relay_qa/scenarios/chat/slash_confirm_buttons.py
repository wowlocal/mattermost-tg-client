"""Bot commands: a tap on /new in the «/» list sends it; Hermes' confirmation gets buttons; Cancel answers it.

QA chat bugs 3 and 4 (~/relay-builds/qa/chat-agent-bugs.md): the confirmation was text-only ("reply `/approve`,
`/always`, or `/cancel`") and a tap on a command only inserted it. Never tap «Always Approve» here: Hermes would write
`approvals.destructive_slash_confirm: false` into the bot's config.yaml.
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
    "bugs": ["CHAT-003", "CHAT-004"],
}


def run(q):
    q.flow_begin("CHAT-CMD-1", "/new from the list, then Cancel")
    open_bot_dm(q)
    focus_composer(q)
    q.type("/")
    q.see("/new", timeout=6)
    q.shot("command-list")
    q.step("Tap the /new row (not the arrow): Telegram sends a bot command at once")
    q.tap("new, /new")
    q.see(("Approve Once", "Одобрить один раз"), timeout=40)
    q.see(("Cancel", "Отмена"), exact=True)
    q.shot("confirm-buttons")
    q.tap(("Cancel", "Отмена"), exact=True)
    q.see(("Sent: Cancel", "Отправлено: Отмена"), timeout=10)
    q.see(("/new cancelled", "/new отмен"), timeout=40)
    q.shot("cancelled")
