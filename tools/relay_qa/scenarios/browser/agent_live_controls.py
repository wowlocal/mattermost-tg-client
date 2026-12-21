"""The live agent's controls on the start page and on its page's dock, tapped as a person does (rc-3 gate coverage:
they were seen by other scenarios but never tapped). docs/relay-browser-v2.md 1.6 (D4), 1.7, 2.2; the overview from
«Все · N» (3.1).

The bot's side is the dev bot's browser commands through the plugin (SEED: the bot's turns); the person's side is real
input: Telegram's permission alert («Разрешить всегда», so the dock's hold menu has its «Остановить и забыть
разрешение» row), the start page's task cards and «Все · 2», the overview's agent card, and on the dock the step line, its top strip,
a touch and hold, ✋ (Взять управление) and «Продолжить».

Flow: two live tasks → a tap on a card's body opens nothing (only its «Смотреть» does) → «Все · 2» lists both tasks in
the overview → «Готово» changes nothing → «Все · 2» → the agent card opens that task's page → a tap on the step line or the dock's strip does not pause the
agent → hold on the dock: Telegram's menu → ✋: «Страница у вас», the bot's commands are refused → «Продолжить»: the
agent drives again → still true: the bot's next command runs.
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_browser  # noqa: E402
from _consent_common import ALWAYS, TITLE, ask, expect_outcome, reset  # noqa: E402

META = {
    "id": "browser/agent-live-controls",
    "title": "Live agent: task cards, «Все · 2», the dock's step line, strip and hold, Take over and Продолжить",
    "spec": "docs/relay-browser-v2.md",
    "flows": [],
    "tags": ["browser", "agent"],
    "surfaces": ["relay-agent-browser-", "relay-start-task-", "relay-start-live-all"],
    "run_on": {"size": ["large", "small", "default"]},   # phones: the dock and the start page's strip as laid out there
}

ONE, TWO = "qa-otter-bars", "qa-sheet-drag"     # the task names other browser scenarios use (the same cards)
BAR = "relay-agent-browser-bar"
STEP = "relay-agent-browser-step"
TAKE = "relay-agent-browser-take-over"
STOP = "relay-agent-browser-stop"
GIVE = "relay-agent-browser-give-back"


def card(q, task, open_button=False):
    want = ("relay-start-task-open-" if open_button else "relay-start-task-")
    found = [e for e in q.screen() if (e.id or "").startswith(want) and e.id.endswith("/" + task)
             and (open_button or "-open-" not in e.id)]
    q.check(bool(found), "the start page has the %s of task %s" % ("«Смотреть»" if open_button else "card", task))
    return found[0]


def bot(q, want, direction="down"):
    out = q.seed("agent_command", action="scroll", args={"direction": direction}, task=ONE, title="QA", timeout_ms=30000)
    return expect_outcome(q, out["id"], want, wait=20)


def driving(q, why):
    q.see(id=TAKE, timeout=6)
    q.see(id=STOP, timeout=2)
    q.not_see(id=GIVE, timeout=1)
    step = q.see(id=STEP, timeout=2)
    q.check("Страница у вас" not in (step.label or "") and "Page is yours" not in (step.label or ""),
            "%s: the dock still says the agent drives (%r)" % (why, step.label))


def run(q):
    q.setup("otter", do="reset")
    reset(q)                              # the bot is not allowed yet and has no task (SETUP)
    open_browser(q)
    ask(q, timeout_ms=240000, action="open", task=ONE, title="QA")
    q.see(TITLE, ocr="only", timeout=30)
    time.sleep(0.8)
    q.tap_text(ALWAYS, exact=True)
    q.wait_for(id="relay-start-task-open-*", timeout=20)
    ask(q, url="http://localhost:8895/dhl.html", timeout_ms=240000, action="open", task=TWO, title="QA 2")
    time.sleep(3.0)

    q.step("Two live tasks on the start page; a tap on a card's body")
    live_all = q.see(id="relay-start-live-all", timeout=10)
    q.check("2" in (live_all.label or ""), "the section's «Все» counts both tasks (%r)" % live_all.label)
    for task in (ONE, TWO):
        c = card(q, task)
        q.tap_xy(c.cx, c.y + 28, "the body of task %s's card (its name, above «Смотреть»)" % task)
        q.tapped_ids.add(c.id)
        time.sleep(1.2)
        q.not_see(id=BAR, timeout=1)
        q.see(id="relay-browser-start-page", timeout=4)
        card(q, ONE, open_button=True)
        card(q, TWO, open_button=True)
    q.shot("two-tasks")

    q.step("«Все · 2» lists both tasks in the overview; «Готово» changes nothing")
    q.tap(id="relay-start-live-all")
    q.see(id="relay-tab-overview", timeout=8)
    q.expect_count(id="relay-tab-card-agent", n=2, timeout=6)
    q.tap(id="relay-tab-overview-done")
    q.see(id="relay-browser-start-page", timeout=8)
    card(q, ONE)
    card(q, TWO)

    q.step("«Все · 2» again; the agent card of task %s (on 127.0.0.1) opens its page" % ONE)
    q.tap(id="relay-start-live-all")
    q.see(id="relay-tab-overview", timeout=8)
    cards = [e for e in q.find(id="relay-tab-card-agent-open") if (e.label or "").startswith("127.0.0.1")]
    q.check(len(cards) == 1, "one agent card for the page on 127.0.0.1 (%s)" % [e.label for e in q.find(id="relay-tab-card-agent-open")])
    q.tap_xy(cards[0].cx, cards[0].cy, "the agent card of task %s" % ONE)
    q.tapped_ids.add("relay-tab-card-agent-open")
    q.see(id=BAR, timeout=15)
    q.see("Статья", ocr="only", timeout=8)      # long.html: task ONE's page, not DHL
    q.step("The bot scrolls (its turn)")
    bot(q, "ok")
    time.sleep(1.0)
    driving(q, "watching")

    q.step("A tap on the dock's step line, then on its top strip: the agent is not paused")
    q.tap(id=STEP)
    time.sleep(1.0)
    driving(q, "after a tap on the step line")
    bot(q, "ok")
    b = q.see(id=BAR, timeout=4)
    q.tap_xy(b.cx, b.y + 8, "the dock's top strip (its grabber)")
    q.tapped_ids.add(BAR)
    time.sleep(1.0)
    driving(q, "after a tap on the dock's strip")
    bot(q, "ok")

    q.step("Touch and hold the dock: Telegram's menu with «Остановить и забыть разрешение»; a tap outside closes it")
    b = q.see(id=BAR, timeout=4)
    q.d.op("tap", x=b.x + 30, y=b.cy, hold=1.4)
    q.real_inputs += 1
    q.log("LONG-PRESS the dock (its avatar)")
    q.tapped_ids.add(BAR)
    time.sleep(0.6)
    q.see(("Остановить и забыть", "Stop and Forget"), ocr="only", timeout=5)
    q.shot("dock-menu")
    q.tap_xy(q.screen_w * 0.5, q.screen_h * 0.12, "outside the menu")
    time.sleep(1.0)
    q.not_see(("Остановить и забыть", "Stop and Forget"), ocr="only", timeout=3)
    driving(q, "after the menu closed")
    bot(q, "ok", "up")

    q.step("✋ Take over: the page is the person's, the bot's commands are refused")
    q.tap(id=TAKE)
    time.sleep(1.2)
    give = q.see(id=GIVE, timeout=6)
    q.log("give back: %r" % give.label)
    step = q.see(id=STEP, timeout=2)
    q.check("Страница у вас" in (step.label or "") or "Page is yours" in (step.label or ""),
            "after ✋ the dock says the page is the person's (%r)" % step.label)
    q.not_see(id=TAKE, timeout=1)
    q.shot("taken-over")
    bot(q, "person_in_control")

    q.step("«Продолжить»: the agent drives again")
    q.tap(id=GIVE)
    time.sleep(1.2)
    driving(q, "after «Продолжить»")
    bot(q, "ok")
    q.shot("given-back")
    reset(q)
