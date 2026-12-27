"""AM-F3: from the agent sheet's ⋯ «Модель агента», «Для этого чата» is the scope; a pick of GigaChat 4 changes this chat
only: the toast says «Модель в этом чате: …», the page reopened shows it checked with «Как по умолчанию», the bot's next
answer in the DM comes from it, and «По умолчанию» still has the old model checked. «Как по умолчанию» clears it: the
old model is checked again and answers.

Not asserted: a second topic of the same bot staying on the default. The dev bot answers flat (MATTERMOST_REPLY_MODE=off,
docs/relay-agent-control.md), so all of the DM is one Hermes session; the default scope stands for «the other chats»."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _am_common import MODEL, hold  # noqa: E402
from _am_chat_common import (CHAT_SCOPE, CLEAR, DEFAULT_MODEL, GIGA, GPT, ask, bring, checked,  # noqa: E402
                             clear_if_set, leave_sheet, open_model_page_from_sheet)

META = {
    "id": "agent-models/pick-for-chat",
    "title": "«Модель агента» from the agent sheet: a model for this chat only, and back to the default",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F3"],
    "tags": ["agent-models"],
    "surfaces": ["relay-agent-sheet"],
    "run_on": {"person": ["carol", "bob", "dave"]},
}

QUESTION = "какая у тебя сейчас модель? проверь и назови её id"


def run(q):
    q.flow_begin("AM-F3", "the agent sheet › ⋯ › «Модель агента» › «Для этого чата» › GigaChat 4")
    open_model_page_from_sheet(q)
    clear_if_set(q)                       # an earlier run that broke off
    hold(q, True)
    q.shot("sheet-model-page")
    q.check(checked(q, DEFAULT_MODEL), "the chat starts on the default model %s" % DEFAULT_MODEL)
    try:
        bring(q, MODEL)
        q.tap(MODEL, exact=True)
        q.see(("Model in this chat", "Модель в этом чате"), ocr="only", timeout=20)
        q.see(("Undo", "Отменить"), ocr="only", timeout=4)
        q.shot("picked-for-chat")
        leave_sheet(q)
        answer = ask(q, QUESTION)
        q.shot("answered-by-gigachat")
        q.check(bool(GIGA.search(answer)), "the next answer does not come from GigaChat 4: %r" % answer[:160])
        q.back()

        q.step("The page reopened: checked for this chat; the default is untouched")
        leave_sheet(q)
        open_model_page_from_sheet(q)
        q.see(CLEAR, ocr="only", timeout=8)
        q.see(DEFAULT_MODEL.split(" ")[0], ocr="only", timeout=4, above=430)      # the footer names the default
        q.check(checked(q, MODEL), "%s is not checked for this chat after reopening" % MODEL)
        q.shot("reopened")
    finally:
        q.step("«Как по умолчанию» clears the chat's own model")
        leave_sheet(q)
        open_model_page_from_sheet(q)
        q.see(CHAT_SCOPE, ocr="only", timeout=8)
        clear_if_set(q)
    q.not_see(CLEAR, ocr="only", timeout=8)
    q.check(checked(q, DEFAULT_MODEL), "%s is not checked again after «Как по умолчанию»" % DEFAULT_MODEL)
    q.shot("cleared")
    leave_sheet(q)
    answer = ask(q, QUESTION)
    q.check(bool(GPT.search(answer)), "after «Как по умолчанию» the answer does not come from the default: %r" % answer[:160])
    q.back()
