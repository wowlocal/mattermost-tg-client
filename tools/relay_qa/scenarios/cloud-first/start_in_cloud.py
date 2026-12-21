"""CF-F1: a new agent task starts in the cloud; the phone shows it with the cloud glyph and holds no page of it."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _cf_common import CLOSE, cleanup, open_watch, start_in_cloud, task_name  # noqa: E402

META = {"id": "cloud-first/start-in-cloud", "title": "A new agent task opens in the cloud, not on the phone",
        "spec": "docs/relay-cloud-first.md", "flows": ["CF-F1"], "tags": ["cloud-first", "smoke"],
        "surfaces": ["relay-agent-"]}


def run(q):
    task = task_name("cf1")
    q.flow_begin("CF-F1", "a new task starts in the cloud")
    try:
        start_in_cloud(q, task)
        # The person taps the strip: the task's Watch says it is in the cloud, view only, with «Взять управление».
        open_watch(q)
        q.see(("Take Over", "Взять управление"), ocr="only", timeout=5)
        q.shot("task-in-cloud-watch")
        q.tap_text(q.L("Close", "Закрыть"), exact=True)
        state = q.setup("agent-browser", do="state")
        keys = ((state.get("extra") or {}).get("taskKeys") or [])
        q.check(not any(k.endswith("/" + task) for k in keys), "the phone holds no page of the cloud task (%s)" % keys)
    finally:
        cleanup(q, task)
