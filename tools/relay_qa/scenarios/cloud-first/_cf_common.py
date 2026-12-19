"""Shared steps for the cloud-first scenarios (docs/relay-cloud-first.md). Files starting with _ are not scenarios.

The bot's side is the dev bot's browser commands through the plugin (`q.seed("agent_command", …)`, SEED: the bot's
turn); the person's side is real input. The site is the Gitea bed (http, its sslip.io name resolves to 127.0.0.1 on
Mojo and on the mini; the cloud may load it only through RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS).
"""
import time
import uuid

SITE_URL = "http://gitea.127.0.0.1.sslip.io:8991/explore/repos"
IN_CLOUD = ("In the cloud", "В облаке")
MOVING = ("Moving to the cloud", "Переносится в облако")
DONE = ("Done", "Готово")
TAKE_OVER = ("Take Over", "Взять управление")
GIVE_BACK = ("Give back", "Вернуть")


def task_name(prefix):
    return "%s-%s" % (prefix, uuid.uuid4().hex[:6])


def command(q, action, task, wait=60.0, **kw):
    """One bot command and its view once it ends."""
    cmd = q.seed("agent_command", action=action, task=task, timeout_ms=int(wait * 1000), **kw)
    view = q.seed("agent_result", id=cmd["id"], wait=wait)
    return view.get("result") or {}, view


def start_in_cloud(q, task, title="Gitea"):
    q.step("The bot opens %s for its task" % SITE_URL)
    result, view = command(q, "open", task, url=SITE_URL, title=title, wait=90)
    q.log("open: runs_on %r ok %r error %r" % (result.get("runs_on"), result.get("ok"), result.get("error")))
    q.check(result.get("runs_on") == "cloud", "the task started in the cloud (runs_on %r)" % result.get("runs_on"))
    return result


def cleanup(q, task):
    try:
        q.seed("agent_command", action="close", task=task, timeout_ms=20000)
    except Exception:  # noqa: BLE001
        pass
    time.sleep(1.0)
