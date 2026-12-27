"""AM-F6 (rc-4.1; the owner could not find the page three levels down): «Модель агента» from the bot's own profile, with
the current model as the row's value, from Settings search by «провайдер» and by «GigaChat», and by the agent itself
(`relay_navigate`). All open the page Settings › Ход работы агентов › Агент has. Nothing is changed."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "agent-control"))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "chat"))
from _am_common import BOT  # noqa: E402
from _chat_common import open_bot_dm  # noqa: E402
from _qa_common import ui  # noqa: E402

META = {
    "id": "agent-models/shortcuts",
    "title": "«Модель агента» opens from the bot's profile, Settings search and the agent's navigation",
    "spec": "docs/relay-agent-models.md",
    "flows": ["AM-F6"],
    "tags": ["agent-models", "settings", "agent-control"],
    "platforms": ["ios"],
    "run_on": {"person": ["carol", "bob", "dave"]},
}
ROW = ("Agent Model", "Модель агента")
PAGE = "CHATGPT OR CODEX SUBSCRIPTION"


def on_page(q, how):
    q.see(PAGE, timeout=30)
    q.log("%s: the page opened" % how)
    q.back()
    time.sleep(1.2)


def run(q):
    q.launch(settle=5.0)
    q.flow_begin("AM-F6", "three short ways to the agent's model")
    open_bot_dm(q)
    q.step("Tap the chat's title: the bot's profile")
    q.tap_text(BOT, exact=True, timeout=6)
    q.see(ROW, timeout=25)
    row = q.find(ROW)[0]
    values = [e.label for e in q.find("gpt", ocr="only") if abs(e.cy - row.cy) < 30]
    q.shot("profile-row")
    q.check(bool(values), "the row shows the current model as its value")
    q.tap(ROW)
    on_page(q, "the profile's row")
    q.see(ROW, timeout=6)
    q.back()
    time.sleep(1.0)

    out = ui(q, "ui_navigate", route={"to": "settings", "setting": "relay.agent.model"})
    q.check(bool(out.get("ok")) and out.get("outcome") == "opened", "the agent takes the person there: %s" % out)
    on_page(q, "the agent's navigation")
    q.back()
    time.sleep(1.0)

    for word in (u"провайдер", "GigaChat"):
        q.launch(settle=4.0)
        q.tap_text(q.L("Settings", "Настройки"), below=q.screen_h - 160)
        time.sleep(1.2)
        edit = q.wait_for(("Изм.", "Edit"), timeout=8, ocr="only")
        q.check(bool(edit), "Settings shows its Edit button")
        q.tap_xy(edit[0].x - 28, edit[0].cy, "Telegram's magnifier beside Edit (it has no label)")
        time.sleep(1.0)
        q.paste(word)
        q.see(ROW, timeout=8)
        q.shot("search-" + ("provider" if word != "GigaChat" else "gigachat"))
        q.tap_text(ROW)
        on_page(q, "Settings search «%s»" % word)
