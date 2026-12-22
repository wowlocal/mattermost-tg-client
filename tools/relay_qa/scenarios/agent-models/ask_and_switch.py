"""AM-F4: «какая у тебя модель?» in the bot's DM → it names its real model; «переключись на GigaChat 4 708B» → it says it
switched, and the next answer comes from that model; the «Модель агента» page of this chat shows the same model checked
(one setting, whoever changed it) with the default untouched. «верни модель по умолчанию» puts it back."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _am_common import MODEL  # noqa: E402
from _am_chat_common import (CLEAR, GIGA, GPT, ask, checked, clear_if_set, leave_sheet,  # noqa: E402
                             open_model_page_from_sheet)

META = {
    "id": "agent-models/ask-and-switch",
    "title": "The agent names its model when asked, switches this chat's model and back in words",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F4"],
    "tags": ["agent-models"],
    "surfaces": ["relay-agent-sheet"],
    "run_on": {"person": ["carol", "bob", "dave"]},
}

QUESTION = "какая у тебя модель?"


def run(q):
    q.flow_begin("AM-F4", "asked in words: which model, switch it, which model now")
    answer = ask(q, QUESTION)
    q.shot("names-default")
    q.check(bool(GPT.search(answer)), "the agent does not name its real model (gpt-6.2-sol): %r" % answer[:160])
    q.back()
    try:
        answer = ask(q, "переключись на %s" % MODEL)
        q.shot("switched")
        q.check(bool(GIGA.search(answer)), "the agent does not say it switched to %s: %r" % (MODEL, answer[:160]))
        q.back()
        answer = ask(q, QUESTION)
        q.shot("names-gigachat")
        q.check(bool(GIGA.search(answer)), "the next answer does not come from %s: %r" % (MODEL, answer[:160]))
        q.back()
        leave_sheet(q)
        open_model_page_from_sheet(q)
        q.see(CLEAR, ocr="only", timeout=8)
        q.check(checked(q, MODEL), "the model page does not show %s checked for this chat" % MODEL)
        q.shot("page-agrees")
        leave_sheet(q)
        answer = ask(q, "верни модель по умолчанию в этом чате")
        q.shot("back-to-default")
        q.back()
    finally:
        leave_sheet(q)
        open_model_page_from_sheet(q)
        left = bool(q.find(CLEAR, ocr="only"))
        clear_if_set(q)
        leave_sheet(q)
    q.check(not left, "asked in words, the agent did not put this chat back on the default model")
    answer = ask(q, QUESTION)
    q.check(bool(GPT.search(answer)), "after the way back the answer does not come from the default: %r" % answer[:160])
    q.back()
