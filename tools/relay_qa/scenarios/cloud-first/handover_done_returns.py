"""CF-F2: the agent needs the person: the page comes to the phone with the request card; «Готово» sends it back to the
cloud at once, the toast says so, and the bot's next command runs in the cloud with the person's note."""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _cf_common import DONE, cleanup, command, start_in_cloud, task_name  # noqa: E402

META = {"id": "cloud-first/handover-done-returns", "title": "Hand-over to the person and back to the cloud on Готово",
        "spec": "docs/relay-cloud-first.md", "flows": ["CF-F2"], "tags": ["cloud-first", "smoke"],
        "surfaces": ["relay-agent-"]}

MESSAGE = "Войдите в Gitea, пожалуйста; я продолжу после."


def run(q):
    task = task_name("cf2")
    q.flow_begin("CF-F2", "hand-over and back")
    try:
        start_in_cloud(q, task)
        q.step("The bot hands the page over")
        result, _ = command(q, "hand_over", task, args={"reason": "sign-in", "message": MESSAGE}, wait=60)
        q.check(result.get("ok") is True and result.get("runs_on") == "cloud", "the hand-over ran in the cloud: %r" % result)
        # The page comes to the phone with the card (Relay is in front: it takes the site back at once).
        q.see(DONE, ocr="only", exact=True, timeout=45)
        q.see(("sign in to Gitea", "Войдите в Gitea"), ocr="only", timeout=10)
        q.shot("request-card")
        q.tap_text(q.L("Done", "Готово"), exact=True, settle=0.2)
        # The strip's toast «… продолжает в облаке» shows for about 1.5 s (no DM note any more for a cloud-first
        # return): looked for, not required; the next command running in the cloud is the check.
        toast = q.wait_for(("continues in the cloud", "продолжает в облаке"), timeout=3.0, ocr="only")
        q.log("toast seen: %s" % bool(toast))
        if toast:
            q.shot("continues-toast")
        time.sleep(3.0)
        q.step("The bot's next command runs in the cloud and says what the person did")
        result, _ = command(q, "snapshot", task, wait=90)
        q.check(result.get("runs_on") == "cloud", "the next command ran in the cloud (runs_on %r)" % result.get("runs_on"))
        q.check("tapped Done" in (result.get("note") or ""), "the result says the person tapped Done: %r" % (result.get("note") or "")[:200])
    finally:
        cleanup(q, task)
