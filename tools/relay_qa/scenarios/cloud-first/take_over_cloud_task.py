"""CF-F3: «Взять управление» on a task in the cloud brings the page to the phone in Take over; «Вернуть» sends it
back."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _cf_common import GIVE_BACK, TAKE_OVER, cleanup, command, open_watch, start_in_cloud, task_name  # noqa: E402

META = {"id": "cloud-first/take-over-cloud-task", "title": "Take over a cloud task and give it back",
        "spec": "docs/relay-cloud-first.md", "flows": ["CF-F3"], "tags": ["cloud-first"],
        "surfaces": ["relay-agent-"]}


def run(q):
    task = task_name("cf3")
    q.flow_begin("CF-F3", "take over a cloud task")
    try:
        start_in_cloud(q, task)
        q.step("The person opens the cloud task (the strip) and takes over")
        open_watch(q)
        q.see(TAKE_OVER, ocr="only", timeout=8)
        q.shot("cloud-task-watch")
        q.tap_text(q.L("Take Over", "Взять управление"), exact=True)
        q.see(GIVE_BACK, ocr="only", timeout=45)
        q.shot("taken-over")
        q.step("The bot is refused while the person has the page")
        result, _ = command(q, "snapshot", task, wait=40)
        q.check(result.get("error") == "person_in_control", "the bot waits for the person: %r" % result.get("error"))
        q.tap_text(q.L("Continue", "Продолжить"), exact=True)
        q.see(("continues in the cloud", "продолжает в облаке"), ocr="only", timeout=15)
        time.sleep(3.0)
        result, _ = command(q, "snapshot", task, wait=90)
        q.check(result.get("runs_on") == "cloud", "after «Продолжить» the task runs in the cloud (runs_on %r)" % result.get("runs_on"))
    finally:
        cleanup(q, task)
