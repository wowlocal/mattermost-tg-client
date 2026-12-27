"""Shared steps for the cloud-first scenarios (docs/relay-cloud-first.md). Files starting with _ are not scenarios.

The bot's side is the dev bot's browser commands through the plugin (`q.seed("agent_command", …)`, SEED: the bot's
turn); the person's side is real input. The site is the Gitea bed (http, its sslip.io name resolves to 127.0.0.1 on
Mojo and on the mini; the cloud may load it only through RELAY_CLOUD_ALLOW_LOOPBACK_HOSTS).
"""
import time
import uuid

SITE_URL = "http://gitea.127.0.0.1.sslip.io:8991/explore/repos"
IN_CLOUD = ("In the cloud", "В облаке")
WATCH_ONLY = ("view only", "только просмотр")
CLOSE = ("Close", "Закрыть")
MOVING = ("Moving to the cloud", "Переносится в облако")
DONE = ("Done", "Готово")
TAKE_OVER = ("Take Over", "Взять управление")
GIVE_BACK = ("Continue", "Продолжить")


def task_name(prefix):
    return "%s-%s" % (prefix, uuid.uuid4().hex[:6])


def command(q, action, task, wait=60.0, **kw):
    """One bot command and its view once it ends."""
    cmd = q.seed("agent_command", action=action, task=task, timeout_ms=int(wait * 1000), **kw)
    view = q.seed("agent_result", id=cmd["id"], wait=wait)
    return view.get("result") or {}, view


def start_in_cloud(q, task, title="Gitea"):
    # Without a cloud service on the dev server a task runs on the phone and its result has no `runs_on` at all. These
    # scenarios failed with «runs_on None» on every build from 21 to 27 December 2026 for that reason (the lab of
    # 19 December was down). Report that separately. It still blocks a clean run.
    st = q.seed("cloud_status")
    if not any(st[k] for k in ("active", "available", "allowed", "enabled", "reachable")):
        q.unavailable("the dev server has no cloud browser available to this account")
    q.check(st["active"], "ENVIRONMENT: the dev server must offer this person a cloud browser, and does not "
            "(available %(available)s, allowed %(allowed)s, enabled %(enabled)s, reachable %(reachable)s)" % st)
    q.step("The bot opens %s for its task" % SITE_URL)
    cmd = q.seed("agent_command", action="open", task=task, url=SITE_URL, title=title, timeout_ms=90000)
    # A bot the person has not allowed yet asks first (the consent alert, on the phone): the person allows it, and the
    # page goes to the cloud right after that command (docs/relay-cloud-first.md, "the first command after consent").
    asked = False
    for _ in range(4):
        time.sleep(1.5)
        r = q.setup("agent-browser", do="allow-always") or {}
        if not r.get("error"):
            asked = True
            break
    view = q.seed("agent_result", id=cmd["id"], wait=90)
    result = view.get("result") or {}
    q.log("open: runs_on %r ok %r error %r (consent asked: %s)" % (result.get("runs_on"), result.get("ok"), result.get("error"), asked))
    if asked and result.get("runs_on") == "phone":
        time.sleep(6)
        result, _ = command(q, "snapshot", task, wait=90)
    q.check(result.get("runs_on") == "cloud", "the task runs in the cloud (runs_on %r)" % result.get("runs_on"))
    return result


def cleanup(q, task):
    if not any(c["op"] == "agent_command" and c.get("task") == task for c in q.seed_calls):
        return
    try:
        q.seed("agent_command", action="close", task=task, timeout_ms=20000)
    except Exception:  # noqa: BLE001
        pass
    time.sleep(1.0)


def open_watch(q):
    """The person taps the agent strip at the top (the island's strip): the cloud task's Watch sheet opens."""
    q.tap_xy(201, 62, "the agent strip under the status bar", settle=2.5)
    q.see(WATCH_ONLY, ocr="only", timeout=15)
